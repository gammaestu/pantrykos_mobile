import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/app_theme.dart';
import '../../services/recipe_matcher.dart';
import '../../services/tflite_detector_service.dart';
import '../providers/pantry_provider.dart';
import '../providers/repository_providers.dart';
import 'bookmark_screen.dart';
import 'recipe_detail_screen.dart';

/// Real-time camera ingredient scanner powered by local TFLite (`best.tflite` &
/// `labels.txt`) with 500ms inference throttling, automatic Mock Mode fallback,
/// and live recipe recommendations in a bottom sheet.
class ScannerUiScreen extends ConsumerStatefulWidget {
  const ScannerUiScreen({super.key});

  @override
  ConsumerState<ScannerUiScreen> createState() => _ScannerUiScreenState();
}

class _ScannerUiScreenState extends ConsumerState<ScannerUiScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const Color _viewfinderBackdrop = Color(0xFF0A1F14);
  static const Duration _inferenceInterval = Duration(milliseconds: 500);

  /// Realistic 4-category mock presets for UI testing before `best.tflite` is ready.
  static const List<List<DetectedClass>> _mockCyclePresets = [
    [
      DetectedClass(label: 'sarden_kaleng', confidence: 0.94),
      DetectedClass(label: 'bawang_merah', confidence: 0.89),
      DetectedClass(label: 'bawang_putih', confidence: 0.87),
      DetectedClass(label: 'cabai', confidence: 0.84),
      DetectedClass(label: 'tomat', confidence: 0.81),
    ],
    [
      DetectedClass(label: 'mie_instan', confidence: 0.96),
      DetectedClass(label: 'sawi', confidence: 0.91),
      DetectedClass(label: 'telur', confidence: 0.88),
      DetectedClass(label: 'kecap_manis', confidence: 0.83),
    ],
    [
      DetectedClass(label: 'kangkung', confidence: 0.93),
      DetectedClass(label: 'bawang_putih', confidence: 0.90),
      DetectedClass(label: 'saus_tiram', confidence: 0.86),
      DetectedClass(label: 'cabai', confidence: 0.82),
    ],
    [
      DetectedClass(label: 'wortel', confidence: 0.92),
      DetectedClass(label: 'kubis', confidence: 0.89),
      DetectedClass(label: 'sosis', confidence: 0.91),
      DetectedClass(label: 'saus_tiram', confidence: 0.85),
    ],
  ];

  late final AnimationController _laserController;
  CameraController? _cameraController;

  bool _isCameraReady = false;
  bool _isInitializingCamera = true;
  bool _isPaused = false;
  bool _flashOn = false;
  bool _isProcessingFrame = false;
  bool _isMockAutoCycling = false;
  bool _accumulateMode = false;
  int _sensorOrientation = 90;
  String? _cameraErrorMessage;
  Offset? _focusIndicatorPos;

  DateTime _lastInferenceAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _mockTimer;
  Timer? _focusTimer;
  int _mockPresetIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _laserController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat(reverse: true);
    Future.microtask(_initializeScanner);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _mockTimer?.cancel();
    _focusTimer?.cancel();
    _laserController.dispose();
    _disposeCamera();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;

    if (state == AppLifecycleState.inactive) {
      _disposeCamera();
    } else if (state == AppLifecycleState.resumed) {
      _setupCamera();
    }
  }

  Future<void> _initializeScanner() async {
    final detector = ref.read(tfliteDetectorServiceProvider);
    await detector.initialize();
    await _setupCamera();

    if (!mounted) return;
    if (detector.isMockMode) {
      // Seed initial mock detections so recommendations are immediately visible.
      ref
          .read(pantryProvider.notifier)
          .updateLiveDetections(_mockCyclePresets.first);
    }
  }

  Future<void> _setupCamera() async {
    if (mounted) {
      setState(() {
        _isInitializingCamera = true;
        _cameraErrorMessage = null;
      });
    }

    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        if (!mounted) return;
        setState(() {
          _isInitializingCamera = false;
          _isCameraReady = false;
          _cameraErrorMessage = 'Kamera tidak ditemukan pada perangkat.';
        });
        return;
      }

      final backCamera = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );
      _sensorOrientation = backCamera.sensorOrientation;

      final imageFormat = defaultTargetPlatform == TargetPlatform.iOS
          ? ImageFormatGroup.bgra8888
          : ImageFormatGroup.yuv420;

      final controller = CameraController(
        backCamera,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: imageFormat,
      );

      await controller.initialize();
      try {
        await controller.setFocusMode(FocusMode.auto);
      } catch (_) {}
      try {
        await controller.setExposureMode(ExposureMode.auto);
      } catch (_) {}
      await controller.startImageStream(_onCameraImage);

      if (!mounted) {
        await controller.dispose();
        return;
      }

      _cameraController = controller;
      setState(() {
        _isInitializingCamera = false;
        _isCameraReady = true;
        _cameraErrorMessage = null;
      });
    } on CameraException catch (e) {
      if (!mounted) return;
      setState(() {
        _isInitializingCamera = false;
        _isCameraReady = false;
        _cameraErrorMessage =
            'Kamera tidak aktif (${e.description ?? e.code}). Gunakan Mode Mock untuk uji UI.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isInitializingCamera = false;
        _isCameraReady = false;
        _cameraErrorMessage = 'Kamera tidak tersedia: $e';
      });
    }
  }

  Future<void> _disposeCamera() async {
    final controller = _cameraController;
    _cameraController = null;
    if (controller == null) return;
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }
    } catch (_) {}
    try {
      await controller.dispose();
    } catch (_) {}
  }

  void _onCameraImage(CameraImage image) {
    if (!mounted || _isPaused || _isProcessingFrame) return;

    final detector = ref.read(tfliteDetectorServiceProvider);
    if (!detector.isInitialized || detector.isMockMode) return;

    final now = DateTime.now();
    if (now.difference(_lastInferenceAt) < _inferenceInterval) {
      return;
    }

    _lastInferenceAt = now;
    _isProcessingFrame = true;
    _runInferenceOnFrame(detector, image);
  }

  Future<void> _runInferenceOnFrame(
    TfliteDetectorService detector,
    CameraImage image,
  ) async {
    try {
      final results = await detector.detectFromCameraImageAsync(
        image,
        sensorOrientation: _sensorOrientation,
      );
      if (!mounted) return;

      final notifier = ref.read(pantryProvider.notifier);
      if (_accumulateMode) {
        if (results.isEmpty) return;
        final merged = <String, DetectedClass>{
          for (final existing in ref.read(pantryProvider).liveDetections)
            existing.label: existing,
        };
        for (final det in results) {
          final prev = merged[det.label];
          if (prev == null || det.confidence > prev.confidence) {
            merged[det.label] = det;
          } else {
            // Update box position for items currently visible
            merged[det.label] = DetectedClass(
              label: prev.label,
              confidence: prev.confidence,
              normalizedBox: det.normalizedBox ?? prev.normalizedBox,
            );
          }
        }
        final sorted = merged.values.toList()
          ..sort((a, b) => b.confidence.compareTo(a.confidence));
        notifier.updateLiveDetections(sorted);
      } else {
        notifier.updateLiveDetections(results);
      }
    } catch (e) {
      debugPrint('TFLite frame inference error: $e');
    } finally {
      _isProcessingFrame = false;
    }
  }

  Future<void> _onTapToFocus(TapDownDetails details) async {
    final controller = _cameraController;
    if (!_isCameraReady ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }

    final size = MediaQuery.of(context).size;
    if (size.width <= 0 || size.height <= 0) return;

    final nx = (details.globalPosition.dx / size.width).clamp(0.0, 1.0);
    final ny = (details.globalPosition.dy / size.height).clamp(0.0, 1.0);

    HapticFeedback.selectionClick();
    setState(() => _focusIndicatorPos = details.globalPosition);
    _focusTimer?.cancel();
    _focusTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) {
        setState(() => _focusIndicatorPos = null);
      }
    });

    try {
      await controller.setFocusPoint(Offset(nx, ny));
      await controller.setFocusMode(FocusMode.auto);
    } catch (_) {}
    try {
      await controller.setExposurePoint(Offset(nx, ny));
    } catch (_) {}
  }

  Future<void> _toggleFlash() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;
    HapticFeedback.lightImpact();

    final nextFlash = !_flashOn;
    try {
      await controller.setFlashMode(
        nextFlash ? FlashMode.torch : FlashMode.off,
      );
      if (mounted) {
        setState(() => _flashOn = nextFlash);
      }
    } catch (_) {}
  }

  void _togglePause() {
    HapticFeedback.selectionClick();
    final nextPaused = !_isPaused;
    if (nextPaused) {
      ref.read(tfliteDetectorServiceProvider).resetTemporalHistory();
    }
    setState(() => _isPaused = nextPaused);
  }

  void _toggleAccumulateMode() {
    HapticFeedback.selectionClick();
    setState(() => _accumulateMode = !_accumulateMode);
  }

  void _resetAllDetections() {
    HapticFeedback.selectionClick();
    ref.read(tfliteDetectorServiceProvider).resetTemporalHistory();
    ref.read(pantryProvider.notifier).clearDetections();
  }

  void _toggleMockAutoCycle() {
    HapticFeedback.selectionClick();
    if (_isMockAutoCycling) {
      _mockTimer?.cancel();
      _mockTimer = null;
      setState(() => _isMockAutoCycling = false);
      return;
    }

    setState(() => _isMockAutoCycling = true);
    _mockTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      if (!mounted || _isPaused) return;
      _mockPresetIndex = (_mockPresetIndex + 1) % _mockCyclePresets.length;
      ref
          .read(pantryProvider.notifier)
          .updateLiveDetections(_mockCyclePresets[_mockPresetIndex]);
    });
  }

  void _openBookmarks() {
    HapticFeedback.selectionClick();
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const BookmarkScreen()),
    );
  }

  void _openRecipeDetail(RecipeTemplate recipe, PantryState pantryState) {
    HapticFeedback.selectionClick();
    final notifier = ref.read(pantryProvider.notifier);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RecipeDetailScreen(
          recipe: recipe,
          detectedIngredients: pantryState.detectedLabels,
          initialBookmarked: pantryState.bookmarkedIds.contains(recipe.id),
          onBookmarkToggle: () => notifier.toggleBookmark(recipe.id),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pantryState = ref.watch(pantryProvider);
    final notifier = ref.read(pantryProvider.notifier);
    final detector = ref.watch(tfliteDetectorServiceProvider);
    final detections = pantryState.liveDetections;
    final isMockMode = !detector.isInitialized || detector.isMockMode;

    return Scaffold(
      backgroundColor: _viewfinderBackdrop,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Live Camera Feed (with Tap-to-Focus + Bounding Boxes) or Fallback Backdrop
          if (_isCameraReady && _cameraController != null)
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: _onTapToFocus,
                child: FittedBox(
                  fit: BoxFit.cover,
                  child: SizedBox(
                    width: _cameraController!.value.previewSize?.height ?? 720,
                    height: _cameraController!.value.previewSize?.width ?? 1280,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        CameraPreview(_cameraController!),
                        if (!isMockMode && detections.isNotEmpty)
                          CustomPaint(
                            painter: _DetectionBoxesPainter(
                              detections: detections,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          else
            CustomPaint(
              painter: _ViewfinderBackdropPainter(flashActive: _flashOn),
            ),

          if (_focusIndicatorPos != null)
            Positioned(
              left: _focusIndicatorPos!.dx - 28,
              top: _focusIndicatorPos!.dy - 28,
              child: IgnorePointer(
                child: Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: AppTheme.brightMint,
                      width: 2.2,
                    ),
                    color: AppTheme.brightMint.withValues(alpha: 0.14),
                  ),
                ),
              ),
            ),

          // Subtle gradient scrim for legibility
          IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withValues(alpha: 0.42),
                    Colors.black.withValues(alpha: 0.08),
                    Colors.black.withValues(alpha: 0.48),
                  ],
                ),
              ),
            ),
          ),

          // 2. Viewfinder Brackets, Laser Sweep & Floating Detected Labels
          SafeArea(
            bottom: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                20,
                74,
                20,
                MediaQuery.of(context).size.height * 0.44,
              ),
              child: AnimatedBuilder(
                animation: _laserController,
                builder: (context, _) {
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      CustomPaint(
                        painter: _ScannerBracketAndLaserPainter(
                          laserProgress: _laserController.value,
                          isPaused: _isPaused,
                        ),
                      ),

                      if (_isInitializingCamera)
                        const Center(
                          child: CircularProgressIndicator(
                            color: AppTheme.brightMint,
                          ),
                        ),

                      if (!_isInitializingCamera && _cameraErrorMessage != null)
                        Align(
                          alignment: Alignment.topCenter,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: _GlassStatusBadge(
                              icon: Icons.videocam_off_rounded,
                              label: _cameraErrorMessage!,
                            ),
                          ),
                        ),

                      // Floating Detected Ingredient Badges
                      if (detections.isNotEmpty)
                        Positioned(
                          left: 10,
                          right: 10,
                          bottom: 12,
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            alignment: WrapAlignment.center,
                            children: detections.map((det) {
                              final pct = (det.confidence * 100).round();
                              return Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.92),
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: AppTheme.mintLeaf,
                                    width: 1.2,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      det.displayName,
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w800,
                                        color: AppTheme.textForestCharcoal,
                                      ),
                                    ),
                                    const SizedBox(width: 5),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1.5,
                                      ),
                                      decoration: BoxDecoration(
                                        color: AppTheme.sageMint,
                                        borderRadius:
                                            BorderRadius.circular(999),
                                      ),
                                      child: Text(
                                        '$pct%',
                                        style: const TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w800,
                                          color: AppTheme.forestEmerald,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            }).toList(growable: false),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),

          // 3. Top Translucent Bar
          SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                    child: Container(
                      height: 54,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.92),
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: AppTheme.borderMint),
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: isMockMode
                                  ? const Color(0xFFFEF3C7)
                                  : AppTheme.sageMint,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: isMockMode
                                    ? const Color(0xFFFCD34D)
                                    : AppTheme.mintLeaf,
                              ),
                            ),
                            child: Text(
                              isMockMode ? 'MOCK' : 'TFLite',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                color: isMockMode
                                    ? const Color(0xFFB45309)
                                    : AppTheme.forestEmerald,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text(
                              'PantryKos Live Scan',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w800,
                                color: AppTheme.textForestCharcoal,
                              ),
                            ),
                          ),
                          IconButton(
                            onPressed: _togglePause,
                            tooltip: _isPaused ? 'Lanjut Scan' : 'Jeda Scan',
                            icon: Icon(
                              _isPaused
                                  ? Icons.play_arrow_rounded
                                  : Icons.pause_rounded,
                              color: AppTheme.forestEmerald,
                            ),
                          ),
                          if (_isCameraReady)
                            IconButton(
                              onPressed: _toggleFlash,
                              tooltip: 'Flash',
                              icon: Icon(
                                _flashOn
                                    ? Icons.flash_on_rounded
                                    : Icons.flash_off_rounded,
                                color: _flashOn
                                    ? const Color(0xFFD97706)
                                    : AppTheme.textSageGrey,
                              ),
                            ),
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              IconButton(
                                onPressed: _openBookmarks,
                                tooltip: 'Resep Tersimpan',
                                icon: const Icon(
                                  Icons.bookmark_rounded,
                                  color: AppTheme.forestEmerald,
                                ),
                              ),
                              if (pantryState.bookmarkedIds.isNotEmpty)
                                Positioned(
                                  top: 7,
                                  right: 7,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4.5,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: AppTheme.forestEmerald,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      '${pantryState.bookmarkedIds.length}',
                                      style: const TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w800,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

          // 4. Live Recipe Recommendation Bottom Sheet
          DraggableScrollableSheet(
            initialChildSize: 0.44,
            minChildSize: 0.34,
            maxChildSize: 0.86,
            builder: (context, scrollController) {
              return ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(26),
                ),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                  child: Container(
                    decoration: BoxDecoration(
                      color: AppTheme.pureWhite.withValues(alpha: 0.95),
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(26),
                      ),
                      border: const Border(
                        top: BorderSide(
                          color: AppTheme.borderMint,
                          width: 1.4,
                        ),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.16),
                          blurRadius: 24,
                          offset: const Offset(0, -6),
                        ),
                      ],
                    ),
                    child: CustomScrollView(
                      controller: scrollController,
                      physics: const BouncingScrollPhysics(),
                      slivers: [
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(18, 10, 18, 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Center(
                                  child: Container(
                                    width: 40,
                                    height: 4,
                                    decoration: BoxDecoration(
                                      color: AppTheme.borderSlateLight,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Container(
                                      width: 8,
                                      height: 8,
                                      decoration: const BoxDecoration(
                                        color: AppTheme.mintLeaf,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        'Bahan Terdeteksi (${detections.length})',
                                        style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w800,
                                          color: AppTheme.textForestCharcoal,
                                        ),
                                      ),
                                    ),
                                    if (!isMockMode)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          right: 6,
                                        ),
                                        child: _MiniPillButton(
                                          icon: _accumulateMode
                                              ? Icons.layers_rounded
                                              : Icons.layers_outlined,
                                          label: _accumulateMode
                                              ? 'Kumpulkan: ON'
                                              : 'Kumpulkan',
                                          active: _accumulateMode,
                                          onTap: _toggleAccumulateMode,
                                        ),
                                      ),
                                    if (isMockMode)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          right: 6,
                                        ),
                                        child: _MiniPillButton(
                                          icon: _isMockAutoCycling
                                              ? Icons.stop_rounded
                                              : Icons.autorenew_rounded,
                                          label: _isMockAutoCycling
                                              ? 'Stop Auto'
                                              : 'Simulasi Auto',
                                          onTap: _toggleMockAutoCycle,
                                        ),
                                      ),
                                    if (detections.isNotEmpty)
                                      _MiniPillButton(
                                        icon: Icons.refresh_rounded,
                                        label: 'Reset',
                                        onTap: _resetAllDetections,
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 8),

                                // Live detected chips OR waiting hint
                                if (detections.isEmpty)
                                  Text(
                                    isMockMode
                                        ? 'Mode Mock aktif (best.tflite belum tersedia). Pilih bahan uji di bawah untuk tes rekomendasi resep:'
                                        : 'Arahkan kamera ke bahan makanan, bumbu, atau makanan kaleng...',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: AppTheme.textSageGrey,
                                    ),
                                  )
                                else
                                  SizedBox(
                                    height: 34,
                                    child: ListView.separated(
                                      scrollDirection: Axis.horizontal,
                                      itemCount: detections.length,
                                      separatorBuilder: (_, _) =>
                                          const SizedBox(width: 6),
                                      itemBuilder: (context, index) {
                                        final det = detections[index];
                                        return Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 6,
                                          ),
                                          decoration: BoxDecoration(
                                            color: AppTheme.sageMint,
                                            borderRadius: BorderRadius.circular(
                                              999,
                                            ),
                                            border: Border.all(
                                              color: AppTheme.mintLeaf,
                                            ),
                                          ),
                                          child: Text(
                                            '${det.displayName} ${(det.confidence * 100).round()}%',
                                            style: const TextStyle(
                                              fontSize: 11.5,
                                              fontWeight: FontWeight.w700,
                                              color: AppTheme.forestEmerald,
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),

                                // Mock quick-toggle bar when `best.tflite` is absent
                                if (isMockMode && detector.labels.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  const Text(
                                    'Simulasi Bahan (Tap untuk toggle):',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: AppTheme.textSageGrey,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  SizedBox(
                                    height: 32,
                                    child: ListView.separated(
                                      scrollDirection: Axis.horizontal,
                                      itemCount: detector.labels.length,
                                      separatorBuilder: (_, _) =>
                                          const SizedBox(width: 6),
                                      itemBuilder: (context, index) {
                                        final label = detector.labels[index];
                                        final active = pantryState
                                            .detectedLabels
                                            .contains(label);
                                        return GestureDetector(
                                          onTap: () {
                                            HapticFeedback.selectionClick();
                                            notifier.toggleMockIngredient(label);
                                          },
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                              vertical: 5,
                                            ),
                                            decoration: BoxDecoration(
                                              color: active
                                                  ? AppTheme.forestEmerald
                                                  : AppTheme.scaffoldMintWhite,
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                              border: Border.all(
                                                color: active
                                                    ? AppTheme.forestEmerald
                                                    : AppTheme.borderSlateLight,
                                              ),
                                            ),
                                            child: Text(
                                              RecipeMatcher.formatDisplayName(
                                                label,
                                              ),
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.w700,
                                                color: active
                                                    ? Colors.white
                                                    : AppTheme
                                                          .textForestCharcoal,
                                              ),
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                ],

                                const SizedBox(height: 12),
                                const Divider(
                                  height: 1,
                                  color: AppTheme.borderNeutral,
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  'Rekomendasi Resep (${pantryState.matchedRecipes.length})',
                                  style: const TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w800,
                                    color: AppTheme.textForestCharcoal,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),

                        if (pantryState.isLoading)
                          const SliverToBoxAdapter(
                            child: Padding(
                              padding: EdgeInsets.all(24),
                              child: Center(
                                child: CircularProgressIndicator(
                                  color: AppTheme.forestEmerald,
                                ),
                              ),
                            ),
                          )
                        else if (pantryState.errorMessage != null)
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: const EdgeInsets.all(18),
                              child: Text(
                                pantryState.errorMessage!,
                                style: const TextStyle(
                                  color: Color(0xFFB91C1C),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          )
                        else
                          SliverPadding(
                            padding: const EdgeInsets.fromLTRB(18, 4, 18, 28),
                            sliver: SliverList.separated(
                              itemCount: pantryState.matchedRecipes.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 10),
                              itemBuilder: (context, index) {
                                final match = pantryState.matchedRecipes[index];
                                final isBookmarked = pantryState.bookmarkedIds
                                    .contains(match.recipe.id);
                                return _LiveRecipeCard(
                                  match: match,
                                  isBookmarked: isBookmarked,
                                  onBookmarkToggle: () =>
                                      notifier.toggleBookmark(match.recipe.id),
                                  onTap: () => _openRecipeDetail(
                                    match.recipe,
                                    pantryState,
                                  ),
                                );
                              },
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _LiveRecipeCard extends StatelessWidget {
  const _LiveRecipeCard({
    required this.match,
    required this.isBookmarked,
    required this.onBookmarkToggle,
    required this.onTap,
  });

  final RecipeMatch match;
  final bool isBookmarked;
  final VoidCallback onBookmarkToggle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final pct = match.matchPercentage;
    final hasMatch = match.matchedIngredients.isNotEmpty;
    final badgeBg = match.isReadyToCook
        ? AppTheme.readyPill
        : (hasMatch ? AppTheme.almostPill : AppTheme.scaffoldMintWhite);
    final badgeFg = match.isReadyToCook
        ? AppTheme.readyText
        : (hasMatch ? AppTheme.almostText : AppTheme.textSageGrey);
    final badgeBorder = match.isReadyToCook
        ? AppTheme.readyBorder
        : (hasMatch ? AppTheme.almostBorder : AppTheme.borderSlateLight);

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppTheme.pureWhite,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: match.isReadyToCook
                ? AppTheme.mintLeaf
                : AppTheme.borderNeutral,
          ),
          boxShadow: AppTheme.softShadow(context),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: badgeBorder),
                  ),
                  child: Text(
                    match.isReadyToCook ? 'Siap Masak 100%' : '$pct% Cocok',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: badgeFg,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${match.matchedIngredients.length}/${match.recipe.ingredients.length} bahan',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.textSageGrey,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () {
                    HapticFeedback.lightImpact();
                    onBookmarkToggle();
                  },
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    isBookmarked
                        ? Icons.bookmark_rounded
                        : Icons.bookmark_border_rounded,
                    size: 20,
                    color: isBookmarked
                        ? AppTheme.forestEmerald
                        : AppTheme.textSageGrey,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              match.recipe.name,
              style: const TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w800,
                color: AppTheme.textForestCharcoal,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                ...match.matchedIngredients.map(
                  (ing) => _IngredientTag(
                    label: RecipeMatcher.formatDisplayName(ing),
                    matched: true,
                  ),
                ),
                ...match.missingIngredients.map(
                  (ing) => _IngredientTag(
                    label: RecipeMatcher.formatDisplayName(ing),
                    matched: false,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _IngredientTag extends StatelessWidget {
  const _IngredientTag({
    required this.label,
    required this.matched,
  });

  final String label;
  final bool matched;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: matched ? AppTheme.sageMint : AppTheme.scaffoldMintWhite,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: matched ? AppTheme.mintLeaf : AppTheme.borderSlateLight,
        ),
      ),
      child: Text(
        matched ? '✓ $label' : label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: matched ? AppTheme.forestEmerald : AppTheme.textSageGrey,
        ),
      ),
    );
  }
}

class _MiniPillButton extends StatelessWidget {
  const _MiniPillButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final bg = active ? AppTheme.forestEmerald : AppTheme.sageMint;
    final fg = active ? Colors.white : AppTheme.forestEmerald;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(999),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: active ? AppTheme.forestEmerald : AppTheme.borderMint,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _GlassStatusBadge extends StatelessWidget {
  const _GlassStatusBadge({
    required this.icon,
    required this.label,
  });

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.90),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppTheme.borderMint),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: AppTheme.forestEmerald),
          const SizedBox(width: 7),
          Flexible(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: AppTheme.textForestCharcoal,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ScannerBracketAndLaserPainter extends CustomPainter {
  const _ScannerBracketAndLaserPainter({
    required this.laserProgress,
    required this.isPaused,
  });

  final double laserProgress;
  final bool isPaused;

  static const Color _brightMint = Color(0xFF4ADE80);
  static const Color _laserGreenEnd = Color(0xFF16A34A);

  @override
  void paint(Canvas canvas, Size size) {
    if (!isPaused) {
      final laserY = (size.height * laserProgress).clamp(
        12.0,
        size.height - 12.0,
      );
      final lineRect = Rect.fromLTWH(10, laserY - 1.5, size.width - 20, 3.0);
      final laserPaint = Paint()
        ..shader = const LinearGradient(
          colors: [_laserGreenEnd, _brightMint, _laserGreenEnd],
        ).createShader(lineRect)
        ..strokeWidth = 2.8
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(12, laserY),
        Offset(size.width - 12, laserY),
        laserPaint,
      );
    }

    final bracketPaint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [_brightMint, _laserGreenEnd],
      ).createShader(Offset.zero & size)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.5
      ..strokeCap = StrokeCap.round;

    const len = 32.0;
    const r = 16.0;

    final corners = <Path>[
      Path()
        ..moveTo(0, len)
        ..lineTo(0, r)
        ..quadraticBezierTo(0, 0, r, 0)
        ..lineTo(len, 0),
      Path()
        ..moveTo(size.width - len, 0)
        ..lineTo(size.width - r, 0)
        ..quadraticBezierTo(size.width, 0, size.width, r)
        ..lineTo(size.width, len),
      Path()
        ..moveTo(0, size.height - len)
        ..lineTo(0, size.height - r)
        ..quadraticBezierTo(0, size.height, r, size.height)
        ..lineTo(len, size.height),
      Path()
        ..moveTo(size.width - len, size.height)
        ..lineTo(size.width - r, size.height)
        ..quadraticBezierTo(
          size.width,
          size.height,
          size.width,
          size.height - r,
        )
        ..lineTo(size.width, size.height - len),
    ];

    for (final path in corners) {
      canvas.drawPath(path, bracketPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _ScannerBracketAndLaserPainter oldDelegate) {
    return oldDelegate.laserProgress != laserProgress ||
        oldDelegate.isPaused != isPaused;
  }
}

class _ViewfinderBackdropPainter extends CustomPainter {
  const _ViewfinderBackdropPainter({required this.flashActive});

  final bool flashActive;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final paint = Paint()
      ..shader = RadialGradient(
        center: const Alignment(0.0, -0.2),
        radius: 1.1,
        colors: [
          flashActive ? const Color(0xFF1C452C) : const Color(0xFF0F291E),
          const Color(0xFF07160E),
        ],
      ).createShader(rect);
    canvas.drawRect(rect, paint);
  }

  @override
  bool shouldRepaint(covariant _ViewfinderBackdropPainter oldDelegate) {
    return oldDelegate.flashActive != flashActive;
  }
}

/// Draws real-time YOLO bounding boxes & confidence labels aligned with the
/// camera preview coordinate frame.
class _DetectionBoxesPainter extends CustomPainter {
  const _DetectionBoxesPainter({required this.detections});

  final List<DetectedClass> detections;

  @override
  void paint(Canvas canvas, Size size) {
    final strokePaint = Paint()
      ..color = AppTheme.brightMint
      ..style = PaintingStyle.stroke
      ..strokeWidth = math.max(2.0, size.width * 0.005);

    final fillPaint = Paint()
      ..color = AppTheme.forestEmerald.withValues(alpha: 0.85)
      ..style = PaintingStyle.fill;

    final fontSize = math.max(11.0, size.width * 0.032);

    for (final det in detections) {
      final box = det.normalizedBox;
      if (box == null || box.width <= 0 || box.height <= 0) continue;

      final rect = Rect.fromLTRB(
        box.left * size.width,
        box.top * size.height,
        box.right * size.width,
        box.bottom * size.height,
      );

      final rrect = RRect.fromRectAndRadius(
        rect,
        Radius.circular(math.max(6.0, size.width * 0.015)),
      );
      canvas.drawRRect(rrect, strokePaint);

      final pct = (det.confidence * 100).round();
      final tp = TextPainter(
        text: TextSpan(
          text: '${det.displayName} $pct%',
          style: TextStyle(
            color: Colors.white,
            fontSize: fontSize,
            fontWeight: FontWeight.w700,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      final padH = fontSize * 0.45;
      final padV = fontSize * 0.22;
      final double labelTop = (rect.top - tp.height - padV * 2)
          .clamp(0.0, math.max(0.0, size.height - tp.height - padV * 2))
          .toDouble();
      final double labelLeft = rect.left
          .clamp(0.0, math.max(0.0, size.width - tp.width - padH * 2))
          .toDouble();
      final labelRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          labelLeft,
          labelTop,
          tp.width + padH * 2,
          tp.height + padV * 2,
        ),
        const Radius.circular(6),
      );

      canvas.drawRRect(labelRect, fillPaint);
      tp.paint(canvas, Offset(labelRect.left + padH, labelRect.top + padV));
    }
  }

  @override
  bool shouldRepaint(covariant _DetectionBoxesPainter oldDelegate) {
    return !listEquals(oldDelegate.detections, detections);
  }
}
