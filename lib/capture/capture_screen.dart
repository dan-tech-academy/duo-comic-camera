import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../editor/editor_screen.dart';
import '../editor/stickers/sticker_art.dart';
import '../editor/stickers/sticker_model.dart';
import '../theme/comic_theme.dart';

/// Màn chụp Duo đúng chất dual-camera: **2 camera mở đồng thời** — preview
/// camera sau full-bleed + camera trước làm PiP comic nhỏ chèn lên, kéo được.
/// SNAP! chụp cả 2 trong một nhịp -> mở editor.
///
/// Nếu thiết bị không hỗ trợ concurrent camera (init camera trước lỗi trong
/// lúc camera sau đang mở), fallback về flow chụp nối tiếp shot 1 -> shot 2
/// với snackbar báo rõ.
class CaptureScreen extends StatefulWidget {
  const CaptureScreen({super.key});

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen> with WidgetsBindingObserver {
  List<CameraDescription> _cameras = [];

  /// Dual mode: 2 controller mở cùng lúc.
  CameraController? _rearController;
  CameraController? _frontController;

  /// Sequential fallback: 1 controller + lens hiện tại.
  CameraController? _controller;
  CameraLensDirection? _currentLens;

  bool _dualMode = false;
  FlashMode _flashMode = FlashMode.auto;

  bool _initializing = true;
  bool _permissionDenied = false;
  bool _capturing = false;
  bool _showBurst = false;
  String? _error;

  /// Chống chạy 2 lần _setup song song: dialog xin quyền gửi app
  /// inactive -> resumed trong lúc setup đầu còn đang await, resume handler
  /// nếu gọi _setup lần nữa sẽ mở camera kép (leak controller, front init
  /// fail -> fallback giả).
  Future<void>? _setupFuture;

  /// Teardown đang chạy khi app inactive. Setup sau resume PHẢI chờ xong —
  /// dispose camera là async, reopen trong lúc HAL còn đóng dở sẽ làm
  /// preview mở lại bị chết im lặng (đen).
  Future<void>? _teardown;

  /// App đang background. Setup bị cooldown chen giữa phải bỏ qua khi cờ
  /// này bật — không được mở camera lúc app không hiển thị.
  bool _inBackground = false;

  XFile? _rearShot;
  XFile? _frontShot;

  /// Vị trí PiP cam trước trong khung preview, normalized 0..1 (top-left).
  Offset _pipPos = const Offset(0.62, 0.06);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _ensureSetup());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller?.dispose();
    _rearController?.dispose();
    _frontController?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) {
      _inBackground = true;
      final single = _controller;
      final rear = _rearController;
      final front = _frontController;
      _controller = null;
      _rearController = null;
      _frontController = null;
      // Chỉ tạo teardown khi thật sự có camera để đóng — inactive lặp lại
      // (inactive -> paused) không được ghi đè teardown đang chạy bằng
      // future rỗng, kẻo setup sau resume nhảy cooldown quá sớm.
      if (single != null || rear != null || front != null) {
        _teardown = () async {
          // Đóng nối tiếp front -> rear: HAL emulator/máy cũ dễ kẹt khi đóng
          // song song 2 session.
          if (front != null) await front.dispose();
          if (rear != null) await rear.dispose();
          if (single != null) await single.dispose();
        }();
      }
    } else if (state == AppLifecycleState.resumed) {
      _inBackground = false;
      _ensureSetup();
    }
  }

  void _ensureSetup() {
    if (_setupFuture != null) return;
    final teardown = _teardown;
    _teardown = null;
    _setupFuture = (teardown ?? Future<void>.value())
        // Cho HAL chốt hẳn session cũ trước khi reopen — reopen ngay sau
        // dispose khiến preview cam sau chết im lặng trên emulator.
        // Cold launch không có teardown thì không chờ.
        .then((_) => teardown == null
            ? Future<void>.value()
            : Future<void>.delayed(const Duration(milliseconds: 400)))
        .then((_) => _setup())
        .whenComplete(() => _setupFuture = null);
  }

  Future<void> _setup() async {
    final status = await Permission.camera.request();
    if (!status.isGranted) {
      setState(() {
        _permissionDenied = true;
        _initializing = false;
      });
      return;
    }
    // User vừa cấp quyền từ system Settings quay lại: phải clear flag,
    // không thì panel vẫn che preview dù camera mở thành công.
    if (_permissionDenied && mounted) {
      setState(() => _permissionDenied = false);
    }
    try {
      _cameras = await availableCameras();
    } catch (e) {
      setState(() {
        _error = '$e';
        _initializing = false;
      });
      return;
    }
    if (_cameras.isEmpty) {
      setState(() {
        _error = 'Không tìm thấy camera nào!';
        _initializing = false;
      });
      return;
    }
    final rearDesc = _cameraFor(CameraLensDirection.back);
    final frontDesc = _cameraFor(CameraLensDirection.front);
    if (rearDesc == null) {
      setState(() {
        _error = 'Không tìm thấy camera sau!';
        _initializing = false;
      });
      return;
    }
    // User rời app trong lúc cooldown/setup -> tuyệt đối không mở camera
    // khi đang background. Resume sau sẽ chạy setup mới.
    if (!mounted || _inBackground) return;
    await _initDual(rearDesc, frontDesc);
  }

  /// Mở camera sau trước, rồi thử mở camera trước ĐỒNG THỜI. Nếu HAL từ
  /// chối concurrent session -> dispose front, chuyển sequential fallback.
  Future<void> _initDual(CameraDescription rearDesc, CameraDescription? frontDesc) async {
    setState(() {
      _initializing = true;
      _error = null;
    });
    final rear = CameraController(
      rearDesc,
      ResolutionPreset.veryHigh,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.jpeg,
    );
    try {
      await rear.initialize();
      await rear.setFlashMode(_flashMode);
    } catch (e) {
      setState(() {
        _error = '$e';
        _initializing = false;
      });
      return;
    }
    if (!mounted || _inBackground) {
      rear.dispose();
      return;
    }

    CameraController? front;
    if (frontDesc != null) {
      front = CameraController(
        frontDesc,
        ResolutionPreset.veryHigh,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.jpeg,
      );
      try {
        await front.initialize();
      } catch (_) {
        // Thiết bị không hỗ trợ concurrent camera -> sequential fallback.
        await front.dispose();
        front = null;
      }
    }

    if (!mounted || _inBackground) {
      rear.dispose();
      front?.dispose();
      return;
    }

    setState(() {
      _dualMode = front != null;
      if (_dualMode) {
        _rearController = rear;
        _frontController = front;
        _controller = null;
        _currentLens = null;
      } else {
        // Fallback sequential: rear là controller chính.
        _rearController = null;
        _frontController = null;
        _controller = rear;
        _currentLens = CameraLensDirection.back;
      }
      _initializing = false;
    });
    if (!_dualMode && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Máy không hỗ trợ mở 2 camera cùng lúc — app sẽ chụp nối tiếp sau → trước!',
          ),
        ),
      );
    }
  }

  /// Tìm camera theo lens direction. Trả null nếu thiếu — TUYỆT ĐỐI không
  /// thay thế bằng camera khác (một số device/emulator enumerate thiếu camera
  /// thoáng qua, thay thế sai lens sẽ làm slot shot không bao giờ đầy).
  CameraDescription? _cameraFor(CameraLensDirection lens) {
    for (final c in _cameras) {
      if (c.lensDirection == lens) return c;
    }
    return null;
  }

  /// Re-enumerate cameras (một số device trả list thiếu thoáng qua).
  Future<void> _refreshCameras() async {
    try {
      _cameras = await availableCameras();
    } catch (_) {}
  }

  void _showMissingCameraSnack(CameraLensDirection lens) {
    if (!mounted) return;
    final name = lens == CameraLensDirection.front ? 'trước' : 'sau';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Không tìm thấy camera $name! Thử lại nhé.')),
    );
  }

  Future<void> _flip() async {
    if (_dualMode || _currentLens == null) return;
    final target = _currentLens == CameraLensDirection.back
        ? CameraLensDirection.front
        : CameraLensDirection.back;
    var desc = _cameraFor(target);
    if (desc == null) {
      await _refreshCameras();
      desc = _cameraFor(target);
    }
    if (desc == null) {
      _showMissingCameraSnack(target);
      return;
    }
    await _initSingle(desc);
  }

  /// Init 1 controller cho sequential fallback.
  Future<void> _initSingle(CameraDescription desc) async {
    final old = _controller;
    setState(() {
      _controller = null;
      _initializing = true;
    });
    await old?.dispose();
    final controller = CameraController(
      desc,
      ResolutionPreset.veryHigh,
      enableAudio: false,
      imageFormatGroup: ImageFormatGroup.jpeg,
    );
    try {
      await controller.initialize();
      await controller.setFlashMode(_flashMode);
    } catch (e) {
      setState(() {
        _error = '$e';
        _initializing = false;
      });
      return;
    }
    if (!mounted) {
      controller.dispose();
      return;
    }
    setState(() {
      _controller = controller;
      _currentLens = desc.lensDirection;
      _initializing = false;
    });
  }

  Future<void> _snap() async {
    if (_capturing) return;
    setState(() => _capturing = true);
    try {
      if (_dualMode) {
        // Cả 2 preview vẫn live; capture sau -> trước tức thì trong một nhịp.
        // (takePicture song song làm HAL nhiều máy/emulator treo stream, nên
        // serialize: mắt người không phân biệt được ~vài trăm ms.)
        final rear = _rearController;
        final front = _frontController;
        if (rear == null || front == null) return;
        _rearShot = await rear.takePicture();
        _frontShot = await front.takePicture();
        await _openEditor();
      } else {
        final controller = _controller;
        if (controller == null) return;
        final shot = await controller.takePicture();
        if (_currentLens == CameraLensDirection.front) {
          _frontShot = shot;
        } else {
          _rearShot = shot;
        }
        if (_rearShot != null && _frontShot != null) {
          await _openEditor();
        } else {
          // Tự lật sang camera còn thiếu cho shot tiếp theo.
          final missing = _rearShot == null
              ? CameraLensDirection.back
              : CameraLensDirection.front;
          setState(() => _showBurst = true);
          unawaited(
            Future.delayed(const Duration(milliseconds: 1100), () {
              if (mounted) setState(() => _showBurst = false);
            }),
          );
          var desc = _cameraFor(missing);
          if (desc == null) {
            await _refreshCameras();
            desc = _cameraFor(missing);
          }
          if (desc == null) {
            _showMissingCameraSnack(missing);
            return;
          }
          await _initSingle(desc);
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Chụp lỗi: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _capturing = false);
    }
  }

  Future<void> _openEditor() async {
    final rearBytes = await _rearShot!.readAsBytes();
    final frontBytes = await _frontShot!.readAsBytes();
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => EditorScreen(rearBytes: rearBytes, frontBytes: frontBytes),
      ),
    );
    // Quay lại từ editor -> bắt đầu phiên chụp mới.
    setState(() {
      _rearShot = null;
      _frontShot = null;
    });
  }

  Future<void> _retake(bool rear) async {
    setState(() {
      if (rear) {
        _rearShot = null;
      } else {
        _frontShot = null;
      }
    });
    final needed = rear ? CameraLensDirection.back : CameraLensDirection.front;
    if (_currentLens != needed) {
      var desc = _cameraFor(needed);
      if (desc == null) {
        await _refreshCameras();
        desc = _cameraFor(needed);
      }
      if (desc == null) {
        _showMissingCameraSnack(needed);
        return;
      }
      await _initSingle(desc);
    }
  }

  Future<void> _toggleFlash() async {
    final controller = _dualMode ? _rearController : _controller;
    if (controller == null) return;
    final next = switch (_flashMode) {
      FlashMode.auto => FlashMode.always,
      FlashMode.always => FlashMode.off,
      _ => FlashMode.auto,
    };
    await controller.setFlashMode(next);
    setState(() => _flashMode = next);
  }

  @override
  Widget build(BuildContext context) {
    final snapEnabled = _dualMode
        ? (_rearController != null && _frontController != null && !_initializing)
        : (_controller != null && !_initializing);
    return Scaffold(
      backgroundColor: ComicColors.paper,
      body: HalftoneBackground(
        child: SafeArea(
          child: Column(
            children: [
              _TopBar(
                flashMode: _flashMode,
                onToggleFlash: snapEnabled ? _toggleFlash : null,
                onFlip: _dualMode ? null : (snapEnabled ? _flip : null),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Container(
                    width: double.infinity,
                    decoration: ComicTheme.panel(
                      color: ComicColors.ink,
                      borderWidth: 4,
                      radius: 14,
                      shadowOffset: const Offset(5, 5),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(9),
                      child: _buildPreviewBody(),
                    ),
                  ),
                ),
              ),
              if (!_dualMode && _controller != null)
                _DuoProgress(
                  rearShot: _rearShot,
                  frontShot: _frontShot,
                  onRetake: _retake,
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
                child: Column(
                  children: [
                    Text(
                      _initializing
                          ? 'Đang mở camera…'
                          : _dualMode
                              ? 'Cả 2 camera đang chạy — kéo PiP cam trước tuỳ ý!'
                              : 'Chụp 2 shot: camera sau + camera trước!',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontFamily: ComicTheme.bodyFont,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    _SnapButton(
                      busy: _capturing,
                      enabled: snapEnabled,
                      onTap: _snap,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPreviewBody() {
    if (_permissionDenied) {
      return _PermissionPanel(
        onRetry: () {
          setState(() {
            _permissionDenied = false;
            _initializing = true;
          });
          _setup();
        },
      );
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            'Oops! $_error',
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontFamily: ComicTheme.bodyFont,
              fontWeight: FontWeight.w700,
              color: ComicColors.white,
            ),
          ),
        ),
      );
    }
    if (_initializing) {
      return const Center(
        child: CircularProgressIndicator(color: ComicColors.yellow),
      );
    }
    if (_dualMode) {
      return _DualPreview(
        rear: _rearController!,
        front: _frontController!,
        pipPos: _pipPos,
        // Tích luỹ delta trực tiếp vào state field: đọc prop `pipPos` của
        // widget (snapshot lúc build) sẽ mất delta khi nhiều pan event đến
        // trong cùng một frame chưa kịp rebuild.
        onPipMove: (delta) => setState(() => _pipPos = Offset(
          (_pipPos.dx + delta.dx).clamp(0.0, 1.0),
          (_pipPos.dy + delta.dy).clamp(0.0, 1.0),
        )),
      );
    }
    final controller = _controller;
    if (controller == null) {
      return const Center(
        child: CircularProgressIndicator(color: ComicColors.yellow),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        // Cover-crop preview vào khung comic: CameraPreview tự xử lý rotation,
        // ta chỉ cần size child đủ lớn để phủ khung rồi crop phần thừa.
        final boxAspect = constraints.maxWidth / constraints.maxHeight;
        final previewAspect = 1 / controller.value.aspectRatio; // portrait w/h
        late final double w, h;
        if (previewAspect <= boxAspect) {
          w = constraints.maxWidth;
          h = w / previewAspect;
        } else {
          h = constraints.maxHeight;
          w = h * previewAspect;
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            ClipRect(
              child: OverflowBox(
                alignment: Alignment.center,
                minWidth: 0,
                minHeight: 0,
                maxWidth: double.infinity,
                maxHeight: double.infinity,
                child: SizedBox(
                  width: w,
                  height: h,
                  child: CameraPreview(controller),
                ),
              ),
            ),
            if (_showBurst)
              Center(
                child: Transform.scale(
                  scale: 1.4,
                  child: const StickerArt(
                    spec: StickerSpec(
                      kind: StickerKind.burst,
                      text: 'TIẾP!',
                      color: 0xFFFFC312,
                      accent: 0xFFFF4757,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Preview đồng thời: cam sau full-bleed cover + cam trước PiP comic kéo được.
class _DualPreview extends StatelessWidget {
  const _DualPreview({
    required this.rear,
    required this.front,
    required this.pipPos,
    required this.onPipMove,
  });

  final CameraController rear;
  final CameraController front;
  final Offset pipPos;
  final ValueChanged<Offset> onPipMove;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final boxW = constraints.maxWidth;
        final boxH = constraints.maxHeight;
        final boxAspect = boxW / boxH;
        final rearAspect = 1 / rear.value.aspectRatio; // portrait w/h
        late final double w, h;
        if (rearAspect <= boxAspect) {
          w = boxW;
          h = w / rearAspect;
        } else {
          h = boxH;
          w = h * rearAspect;
        }
        // PiP: rộng 30% khung, tỉ lệ theo cam trước.
        final pipW = boxW * 0.30;
        final frontAspect = 1 / front.value.aspectRatio;
        final pipH = pipW / frontAspect;
        final maxX = boxW - pipW;
        final maxY = boxH - pipH;
        // Cửa sổ quá thấp/hẹp (split-screen) có thể làm maxX/maxY âm ->
        // clamp(0, âm) throw. Kẹp về 0: PiP tràn khung vẫn render được nhờ
        // ClipRRect cha.
        final safeMaxX = maxX > 0 ? maxX : 0.0;
        final safeMaxY = maxY > 0 ? maxY : 0.0;
        return Stack(
          fit: StackFit.expand,
          children: [
            ClipRect(
              child: OverflowBox(
                alignment: Alignment.center,
                minWidth: 0,
                minHeight: 0,
                maxWidth: double.infinity,
                maxHeight: double.infinity,
                child: SizedBox(
                  width: w,
                  height: h,
                  child: CameraPreview(rear),
                ),
              ),
            ),
            Positioned(
              left: pipPos.dx * safeMaxX,
              top: pipPos.dy * safeMaxY,
              child: GestureDetector(
                onPanUpdate: (d) => onPipMove(Offset(
                  safeMaxX > 0 ? d.delta.dx / safeMaxX : 0.0,
                  safeMaxY > 0 ? d.delta.dy / safeMaxY : 0.0,
                )),
                child: Container(
                  width: pipW,
                  height: pipH,
                  decoration: ComicTheme.panel(
                    color: ComicColors.white,
                    borderWidth: 3,
                    radius: 8,
                    shadowOffset: const Offset(3, 3),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: OverflowBox(
                      alignment: Alignment.center,
                      minWidth: 0,
                      minHeight: 0,
                      maxWidth: double.infinity,
                      maxHeight: double.infinity,
                      child: SizedBox(
                        width: pipW,
                        height: pipH,
                        child: CameraPreview(front),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.flashMode,
    required this.onToggleFlash,
    required this.onFlip,
  });

  final FlashMode flashMode;
  final VoidCallback? onToggleFlash;
  final VoidCallback? onFlip;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(
        children: [
          Text('DUO CAM!', style: ComicTheme.actionWord(size: 32)),
          const Spacer(),
          _RoundIconButton(
            icon: switch (flashMode) {
              FlashMode.always => Icons.flash_on,
              FlashMode.auto => Icons.flash_auto,
              _ => Icons.flash_off,
            },
            onTap: onToggleFlash,
          ),
          const SizedBox(width: 10),
          _RoundIconButton(icon: Icons.flip_camera_android, onTap: onFlip),
        ],
      ),
    );
  }
}

class _RoundIconButton extends StatelessWidget {
  const _RoundIconButton({required this.icon, required this.onTap});

  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 42,
        height: 42,
        decoration: BoxDecoration(
          color: onTap == null ? ComicColors.white.withValues(alpha: 0.4) : ComicColors.white,
          shape: BoxShape.circle,
          border: Border.all(color: ComicColors.ink, width: 2.5),
          boxShadow: const [
            BoxShadow(color: ComicColors.ink, offset: Offset(2, 2), blurRadius: 0),
          ],
        ),
        child: Icon(icon, size: 20, color: ComicColors.ink),
      ),
    );
  }
}

/// Hai slot thumbnail cho shot sau/trước; chạm slot đã chụp để chụp lại.
/// Chỉ hiện trong sequential fallback.
class _DuoProgress extends StatelessWidget {
  const _DuoProgress({
    required this.rearShot,
    required this.frontShot,
    required this.onRetake,
  });

  final XFile? rearShot;
  final XFile? frontShot;
  final Future<void> Function(bool rear) onRetake;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _Slot(
            label: 'CAM SAU',
            number: '1',
            shot: rearShot,
            onRetake: () => onRetake(true),
          ),
          const SizedBox(width: 16),
          Text('+', style: ComicTheme.actionWord(size: 34, color: ComicColors.red)),
          const SizedBox(width: 16),
          _Slot(
            label: 'CAM TRƯỚC',
            number: '2',
            shot: frontShot,
            onRetake: () => onRetake(false),
          ),
        ],
      ),
    );
  }
}

class _Slot extends StatelessWidget {
  const _Slot({
    required this.label,
    required this.number,
    required this.shot,
    required this.onRetake,
  });

  final String label;
  final String number;
  final XFile? shot;
  final VoidCallback onRetake;

  @override
  Widget build(BuildContext context) {
    final filled = shot != null;
    return GestureDetector(
      onTap: filled ? onRetake : null,
      child: Container(
        width: 96,
        padding: const EdgeInsets.all(5),
        decoration: ComicTheme.panel(
          color: filled ? ComicColors.white : ComicColors.paper,
          borderWidth: 2.5,
          radius: 10,
          shadowOffset: const Offset(3, 3),
        ),
        child: Column(
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: filled
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          Image.file(
                            File(shot!.path),
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) => const Icon(Icons.broken_image),
                          ),
                          const Positioned(
                            right: 2,
                            bottom: 2,
                            child: Icon(Icons.refresh, size: 16, color: ComicColors.white),
                          ),
                        ],
                      ),
                    )
                  : Center(
                      child: Text(
                        number,
                        style: ComicTheme.actionWord(
                          size: 30,
                          color: ComicColors.ink.withValues(alpha: 0.25),
                        ),
                      ),
                    ),
            ),
            const SizedBox(height: 3),
            Text(
              filled ? '$label • chụp lại' : label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: ComicTheme.bodyFont,
                fontWeight: FontWeight.w700,
                fontSize: 9,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SnapButton extends StatefulWidget {
  const _SnapButton({required this.busy, required this.enabled, required this.onTap});

  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_SnapButton> createState() => _SnapButtonState();
}

class _SnapButtonState extends State<_SnapButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled && !widget.busy;
    return GestureDetector(
      onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
      onTapUp: enabled
          ? (_) {
              setState(() => _pressed = false);
              widget.onTap();
            }
          : null,
      onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
      child: AnimatedScale(
        scale: _pressed ? 0.9 : 1,
        duration: const Duration(milliseconds: 90),
        child: Container(
          width: 86,
          height: 86,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: enabled ? ComicColors.red : ComicColors.red.withValues(alpha: 0.35),
            border: Border.all(color: ComicColors.ink, width: 5),
            boxShadow: const [
              BoxShadow(color: ComicColors.ink, offset: Offset(0, 5), blurRadius: 0),
            ],
          ),
          child: Center(
            child: widget.busy
                ? const SizedBox(
                    width: 30,
                    height: 30,
                    child: CircularProgressIndicator(
                      color: ComicColors.white,
                      strokeWidth: 3,
                    ),
                  )
                : Text(
                    'SNAP!',
                    style: ComicTheme.actionWord(size: 22, color: ComicColors.white),
                  ),
          ),
        ),
      ),
    );
  }
}

class _PermissionPanel extends StatelessWidget {
  const _PermissionPanel({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'CẦN CAMERA!',
              style: ComicTheme.actionWord(size: 30, color: ComicColors.yellow),
            ),
            const SizedBox(height: 8),
            const Text(
              'App cần quyền camera để chụp duo.',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: ComicTheme.bodyFont,
                fontWeight: FontWeight.w700,
                color: ComicColors.white,
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 10,
              runSpacing: 10,
              children: [
                ComicButton(
                  label: 'Thử lại!',
                  fontSize: 16,
                  color: ComicColors.yellow,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  onPressed: onRetry,
                ),
                // Từ chối vĩnh viễn: Android không hiện dialog nữa, Retry vô
                // ích — cần đưa user ra system Settings cấp lại quyền.
                ComicButton(
                  label: 'Mở Settings!',
                  fontSize: 16,
                  color: ComicColors.cyan,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  onPressed: openAppSettings,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
