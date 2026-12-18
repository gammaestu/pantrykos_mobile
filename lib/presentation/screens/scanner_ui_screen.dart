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
/// `labels.txt`) with 150ms inference throttling, automatic low-light boost,
/// hardware exposure/focus controls, optional diagnostics HUD, and live recipe
/// recommendations in a bottom sheet.
class ScannerUiScreen extends ConsumerStatefulWidget {
  const ScannerUiScreen({super.key});

  @override
  ConsumerState<ScannerUiScreen> createState() => _ScannerUiScreenState();
}

class _ScannerUiScreenState extends ConsumerState<ScannerUiScreen>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const Color _viewfinderBackdrop = Color(0xFF0A1F14);
  static const Duration _inferenceInterval = Duration(milliseconds: 150);
  static const Duration _exposureAdjustCooldown = Duration(milliseconds: 900);

  /// Realistic mock presets aligned with `assets/ml/labels.txt` and `recipes.json`.
  static const List<List<DetectedClass>> _mockCyclePresets = [
    [
      DetectedClass(label: 'terong', confidence: 0.93, classIndex: 33),
      DetectedClass(label: 'bawang_merah', confidence: 0.89, classIndex: 1),
      DetectedClass(label: 'bawang_putih', confidence: 0.87, classIndex: 2),
      DetectedClass(label: 'cabai', confidence: 0.84, classIndex: 4),
      DetectedClass(label: 'tomat', confidence: 0.81, classIndex: 35),
    ],
    [
      DetectedClass(label: 'mie_instan', confidence: 0.95, classIndex: 25),
      DetectedClass(label: 'telur', confidence: 0.88, classIndex: 31),
      DetectedClass(label: 'kubis', confidence: 0.86, classIndex: 19),
      DetectedClass(label: 'bawang_putih', confidence: 0.83, classIndex: 2),
      DetectedClass(label: 'cabai', confidence: 0.80, classIndex: 4),
    ],
    [
      DetectedClass(label: 'kentang', confidence: 0.92, classIndex: 16),
      DetectedClass(label: 'wortel', confidence: 0.90, classIndex: 36),
      DetectedClass(label: 'kubis', confidence: 0.87, classIndex: 19),
      DetectedClass(label: 'tomat', confidence: 0.84, classIndex: 35),
    ],
    [
      DetectedClass(label: 'kornet_kaleng', confidence: 0.91, classIndex: 18),
      DetectedClass(label: 'telur', confidence: 0.89, classIndex: 31),
      DetectedClass(label: 'bawang_merah', confidence: 0.85, classIndex: 1),
      DetectedClass(label: 'kubis', confidence: 0.82, classIndex: 19),
    ],
  ];

  late final AnimationController _laserController;
  late final AnimationController _focusAnimController;
  CameraController? _cameraController;

  bool _isCameraReady = false;
  bool _isInitializingCamera = true;
  bool _isPaused = false;
  bool _flashOn = false;
  bool _isProcessingFrame = false;
  bool _isMockAutoCycling = false;
  bool _accumulateMode = false;
  bool _debugMode = false;
  bool _showExposureSlider = false;
  bool _manualExposureOverride = false;
  bool _isSettingExposure = false;

  int _sensorOrientation = 90;
  double _minExposureOffset = 0.0;
  double _maxExposureOffset = 0.0;
  double _currentExposureOffset = 0.0;

  String? _cameraErrorMessage;
  Offset? _focusIndicatorPos;
  FrameDiagnostics? _latestDiagnostics;
  List<DetectedClass> _overlayDetections = const <DetectedClass>[];

  DateTime _lastInferenceAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastExposureAdjustAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _mockTimer;
  Timer? _focusTimer;
  int _mockPresetIndex = 0;

  late final DraggableScrollableController _sheetController;
  late final TextEditingController _searchController;
  late final FocusNode _searchFocusNode;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _laserController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    )..repeat(reverse: true);
    _focusAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 360),
    );
    _sheetController = DraggableScrollableController();
    _searchController = TextEditingController();
    _searchFocusNode = FocusNode()..addListener(_onSearchFocusChanged);
    Future.microtask(_initializeScanner);
  }

  void _onSearchFocusChanged() {
    if (_searchFocusNode.hasFocus &&
        _sheetController.isAttached &&
        _sheetController.size < 0.78) {
      _sheetController.animateTo(
        0.86,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _clearAllFilters(PantryNotifier notifier) {
    HapticFeedback.selectionClick();
    _searchController.clear();
    notifier.clearFilters();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _mockTimer?.cancel();
    _focusTimer?.cancel();
    _searchFocusNode.removeListener(_onSearchFocusChanged);
    _searchFocusNode.dispose();
    _searchController.dispose();
    _sheetController.dispose();
    _laserController.dispose();
    _focusAnimController.dispose();
    _disposeCamera();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _disposeCamera();
    } else if (state == AppLifecycleState.resumed) {
      if (_cameraController == null && !_isInitializingCamera) {
        _setupCamera();
      }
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
        ResolutionPreset.high,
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

      double minExp = 0.0;
      double maxExp = 0.0;
      try {
        minExp = await controller.getMinExposureOffset();
        maxExp = await controller.getMaxExposureOffset();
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
        _flashOn = false;
        _minExposureOffset = minExp;
        _maxExposureOffset = maxExp;
        _currentExposureOffset = 0.0.clamp(minExp, maxExp);
        _manualExposureOverride = false;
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
    if (mounted) {
      setState(() {
        _isCameraReady = false;
        _flashOn = false;
      });
    }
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
      final result = await detector.detectFrameWithDiagnosticsAsync(
        image,
        sensorOrientation: _sensorOrientation,
      );
      if (!mounted) return;

      setState(() {
        _latestDiagnostics = result.diagnostics;
        _overlayDetections = result.overlayDetections;
      });

      unawaited(_maybeAutoAdjustExposure(result.diagnostics));

      final results = result.stabilizedDetections;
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
            merged[det.label] = prev.copyWith(
              normalizedBox: det.normalizedBox ?? prev.normalizedBox,
              classIndex:
                  det.classIndex >= 0 ? det.classIndex : prev.classIndex,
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

  Future<void> _maybeAutoAdjustExposure(FrameDiagnostics diagnostics) async {
    final controller = _cameraController;
    if (_manualExposureOverride ||
        _isSettingExposure ||
        controller == null ||
        !controller.value.isInitialized ||
        _maxExposureOffset <= _minExposureOffset) {
      return;
    }

    final now = DateTime.now();
    if (now.difference(_lastExposureAdjustAt) < _exposureAdjustCooldown) {
      return;
    }

    final safeUpper = math.min(_maxExposureOffset, 1.8);
    double? targetOffset;
    if (diagnostics.meanLuma < 80.0 && _currentExposureOffset < safeUpper - 0.05) {
      targetOffset = (_currentExposureOffset + 0.25)
          .clamp(_minExposureOffset, safeUpper);
    } else if (diagnostics.meanLuma > 135.0 && _currentExposureOffset > 0.05) {
      targetOffset = (_currentExposureOffset - 0.25)
          .clamp(0.0, _maxExposureOffset);
    }

    if (targetOffset == null ||
        (targetOffset - _currentExposureOffset).abs() < 0.05) {
      return;
    }

    _lastExposureAdjustAt = now;
    _isSettingExposure = true;
    try {
      final applied = await controller.setExposureOffset(targetOffset);
      if (mounted) {
        setState(() => _currentExposureOffset = applied);
      }
    } catch (_) {
    } finally {
      _isSettingExposure = false;
    }
  }

  Future<void> _setManualExposure(double value) async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;

    final clamped = value.clamp(_minExposureOffset, _maxExposureOffset);
    setState(() {
      _manualExposureOverride = true;
      _currentExposureOffset = clamped;
    });

    if (_isSettingExposure) return;
    _isSettingExposure = true;
    try {
      final applied = await controller.setExposureOffset(clamped);
      if (mounted) {
        setState(() => _currentExposureOffset = applied);
      }
    } catch (_) {
    } finally {
      _isSettingExposure = false;
    }
  }

  Future<void> _resetAutoExposure() async {
    final controller = _cameraController;
    setState(() => _manualExposureOverride = false);
    if (controller == null || !controller.value.isInitialized) return;
    final zeroPoint = 0.0.clamp(_minExposureOffset, _maxExposureOffset);
    try {
      await controller.setExposureMode(ExposureMode.auto);
      final applied = await controller.setExposureOffset(zeroPoint);
      if (mounted) {
        setState(() => _currentExposureOffset = applied);
      }
    } catch (_) {}
  }

  Future<void> _onTapToFocus(
    TapDownDetails details,
    BoxConstraints constraints,
  ) async {
    final controller = _cameraController;
    if (!_isCameraReady ||
        controller == null ||
        !controller.value.isInitialized) {
      return;
    }

    final width = constraints.maxWidth;
    final height = constraints.maxHeight;
    if (width <= 0 || height <= 0) return;

    final nx = (details.localPosition.dx / width).clamp(0.0, 1.0);
    final ny = (details.localPosition.dy / height).clamp(0.0, 1.0);

    HapticFeedback.selectionClick();
    setState(() => _focusIndicatorPos = details.localPosition);
    _focusAnimController
      ..reset()
      ..forward();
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
      await controller.setExposureMode(ExposureMode.auto);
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

  void _toggleDebugMode() {
    HapticFeedback.selectionClick();
    setState(() => _debugMode = !_debugMode);
  }

  void _toggleExposureControls() {
    HapticFeedback.selectionClick();
    setState(() => _showExposureSlider = !_showExposureSlider);
  }

  void _togglePause() {
    HapticFeedback.selectionClick();
    final nextPaused = !_isPaused;
    if (nextPaused) {
      ref.read(tfliteDetectorServiceProvider).resetTemporalHistory();
      _overlayDetections = const <DetectedClass>[];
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
    setState(() => _overlayDetections = const <DetectedClass>[]);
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
    final diagnostics = _latestDiagnostics;
    final isLowLight = diagnostics?.lowLightEnhanced ?? false;
    final hasExposureRange =
        _isCameraReady && _maxExposureOffset > _minExposureOffset;
    final showExposurePanel =
        hasExposureRange && (isLowLight || _showExposureSlider);

    final rawPreview = _cameraController?.value.previewSize;
    final bool swapPreviewDims = rawPreview != null &&
        rawPreview.width > rawPreview.height &&
        (_sensorOrientation == 90 || _sensorOrientation == 270);
    final previewW = rawPreview == null
        ? 720.0
        : (swapPreviewDims ? rawPreview.height : rawPreview.width);
    final previewH = rawPreview == null
        ? 1280.0
        : (swapPreviewDims ? rawPreview.width : rawPreview.height);

    return Scaffold(
      backgroundColor: _viewfinderBackdrop,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Live Camera Feed (with Animated Tap-to-Focus + Debug Bounding Boxes)
          if (_isCameraReady && _cameraController != null)
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (details) =>
                        _onTapToFocus(details, constraints),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        FittedBox(
                          fit: BoxFit.cover,
                          child: SizedBox(
                            width: previewW,
                            height: previewH,
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                CameraPreview(_cameraController!),
                                if (_debugMode &&
                                    !isMockMode &&
                                    _overlayDetections.isNotEmpty)
                                  CustomPaint(
                                    painter: _DetectionBoxesPainter(
                                      detections: _overlayDetections,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        if (_focusIndicatorPos != null)
                          Positioned(
                            left: _focusIndicatorPos!.dx - 32,
                            top: _focusIndicatorPos!.dy - 32,
                            child: IgnorePointer(
                              child: AnimatedBuilder(
                                animation: _focusAnimController,
                                builder: (context, _) {
                                  final t = Curves.easeOutBack
                                      .transform(_focusAnimController.value);
                                  final scale = 1.35 - 0.35 * t;
                                  return Transform.scale(
                                    scale: scale,
                                    child: CustomPaint(
                                      size: const Size(64, 64),
                                      painter: const _FocusReticlePainter(),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            )
          else
            CustomPaint(
              painter: _ViewfinderBackdropPainter(flashActive: _flashOn),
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

          // 3. Top Translucent Bar + Auto Low-Light / Exposure Controls + Debug HUD
          SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ClipRRect(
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
                                  'PantryKos Scan',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14.5,
                                    fontWeight: FontWeight.w800,
                                    color: AppTheme.textForestCharcoal,
                                  ),
                                ),
                              ),
                              IconButton(
                                onPressed: _toggleDebugMode,
                                tooltip: 'Mode Diagnostik',
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints.tightFor(
                                  width: 34,
                                  height: 34,
                                ),
                                icon: Icon(
                                  _debugMode
                                      ? Icons.bug_report_rounded
                                      : Icons.bug_report_outlined,
                                  size: 20,
                                  color: _debugMode
                                      ? AppTheme.forestEmerald
                                      : AppTheme.textSageGrey,
                                ),
                              ),
                              if (hasExposureRange)
                                IconButton(
                                  onPressed: _toggleExposureControls,
                                  tooltip: 'Kontrol Exposure',
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints.tightFor(
                                    width: 34,
                                    height: 34,
                                  ),
                                  icon: Icon(
                                    Icons.exposure_rounded,
                                    size: 20,
                                    color: showExposurePanel
                                        ? const Color(0xFFD97706)
                                        : AppTheme.textSageGrey,
                                  ),
                                ),
                              IconButton(
                                onPressed: _togglePause,
                                tooltip:
                                    _isPaused ? 'Lanjut Scan' : 'Jeda Scan',
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints.tightFor(
                                  width: 34,
                                  height: 34,
                                ),
                                icon: Icon(
                                  _isPaused
                                      ? Icons.play_arrow_rounded
                                      : Icons.pause_rounded,
                                  size: 22,
                                  color: AppTheme.forestEmerald,
                                ),
                              ),
                              if (_isCameraReady)
                                IconButton(
                                  onPressed: _toggleFlash,
                                  tooltip: _flashOn ? 'Matikan Flash' : 'Flash',
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints.tightFor(
                                    width: 34,
                                    height: 34,
                                  ),
                                  icon: Icon(
                                    _flashOn
                                        ? Icons.flash_on_rounded
                                        : Icons.flash_off_rounded,
                                    size: 20,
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
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints.tightFor(
                                      width: 34,
                                      height: 34,
                                    ),
                                    icon: const Icon(
                                      Icons.bookmark_rounded,
                                      size: 21,
                                      color: AppTheme.forestEmerald,
                                    ),
                                  ),
                                  if (pantryState.bookmarkedIds.isNotEmpty)
                                    Positioned(
                                      top: 2,
                                      right: 2,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: AppTheme.forestEmerald,
                                          borderRadius:
                                              BorderRadius.circular(999),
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
                    if (isLowLight || showExposurePanel) ...[
                      const SizedBox(height: 8),
                      _LowLightExposurePanel(
                        isLowLight: isLowLight,
                        meanLuma: diagnostics?.meanLuma ?? 128.0,
                        showSlider: showExposurePanel,
                        minExposure: _minExposureOffset,
                        maxExposure: _maxExposureOffset,
                        currentExposure: _currentExposureOffset,
                        isManualOverride: _manualExposureOverride,
                        onExposureChanged: _setManualExposure,
                        onResetAuto: _resetAutoExposure,
                      ),
                    ],
                    if (_debugMode) ...[
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.topLeft,
                        child: _DebugDiagnosticsHud(
                          diagnostics: diagnostics,
                          isMockMode: isMockMode,
                          exposureOffset: _currentExposureOffset,
                          manualExposure: _manualExposureOverride,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),

          // 4. Live Recipe Recommendation Bottom Sheet
          DraggableScrollableSheet(
            controller: _sheetController,
            initialChildSize: 0.44,
            minChildSize: 0.34,
            maxChildSize: 0.86,
            builder: (context, scrollController) {
              final shownCount = pantryState.matchedRecipes.length;
              final totalCount = pantryState.totalMatchedCount;
              final hasBodyPlaceholder =
                  pantryState.isLoading ||
                  pantryState.errorMessage != null ||
                  pantryState.matchedRecipes.isEmpty;
              final itemCount = hasBodyPlaceholder ? 2 : 1 + shownCount;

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
                    child: ListView.builder(
                      controller: scrollController,
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      physics: const BouncingScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(18, 10, 18, 28),
                      itemCount: itemCount,
                      itemBuilder: (context, index) {
                        if (index == 0) {
                          return _buildBottomSheetHeader(
                            pantryState: pantryState,
                            notifier: notifier,
                            detector: detector,
                            detections: detections,
                            isMockMode: isMockMode,
                            shownCount: shownCount,
                            totalCount: totalCount,
                          );
                        }

                        if (pantryState.isLoading) {
                          return const Padding(
                            padding: EdgeInsets.all(24),
                            child: Center(
                              child: CircularProgressIndicator(
                                color: AppTheme.forestEmerald,
                              ),
                            ),
                          );
                        }

                        if (pantryState.errorMessage != null) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            child: Text(
                              pantryState.errorMessage!,
                              style: const TextStyle(
                                color: Color(0xFFB91C1C),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          );
                        }

                        if (pantryState.matchedRecipes.isEmpty) {
                          return _EmptyRecipeFilterState(
                            hasFilters: pantryState.hasActiveFilters,
                            hasDetections: detections.isNotEmpty,
                            onResetFilters: () => _clearAllFilters(notifier),
                          );
                        }

                        final match = pantryState.matchedRecipes[index - 1];
                        final isBookmarked = pantryState.bookmarkedIds
                            .contains(match.recipe.id);
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: _LiveRecipeCard(
                            match: match,
                            isBookmarked: isBookmarked,
                            onBookmarkToggle: () =>
                                notifier.toggleBookmark(match.recipe.id),
                            onTap: () => _openRecipeDetail(
                              match.recipe,
                              pantryState,
                            ),
                          ),
                        );
                      },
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

  Widget _buildBottomSheetHeader({
    required PantryState pantryState,
    required PantryNotifier notifier,
    required TfliteDetectorService detector,
    required List<DetectedClass> detections,
    required bool isMockMode,
    required int shownCount,
    required int totalCount,
  }) {
    final showReadyChip = detections.isNotEmpty || pantryState.readyToCookOnly;
    final categories = pantryState.availableCategories;
    final filterChipCount = 1 + (showReadyChip ? 1 : 0) + categories.length;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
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
                  padding: const EdgeInsets.only(right: 6),
                  child: _MiniPillButton(
                    icon: _accumulateMode
                        ? Icons.layers_rounded
                        : Icons.layers_outlined,
                    label: _accumulateMode ? 'Kumpulkan: ON' : 'Kumpulkan',
                    active: _accumulateMode,
                    onTap: _toggleAccumulateMode,
                  ),
                ),
              if (isMockMode)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: _MiniPillButton(
                    icon: _isMockAutoCycling
                        ? Icons.stop_rounded
                        : Icons.autorenew_rounded,
                    label: _isMockAutoCycling ? 'Stop Auto' : 'Simulasi Auto',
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
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (context, index) {
                  final det = detections[index];
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.sageMint,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: AppTheme.mintLeaf),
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
                separatorBuilder: (_, _) => const SizedBox(width: 6),
                itemBuilder: (context, index) {
                  final label = detector.labels[index];
                  final active = pantryState.detectedLabels.contains(label);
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
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: active
                              ? AppTheme.forestEmerald
                              : AppTheme.borderSlateLight,
                        ),
                      ),
                      child: Text(
                        RecipeMatcher.formatDisplayName(label),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: active
                              ? Colors.white
                              : AppTheme.textForestCharcoal,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],

          const SizedBox(height: 12),
          const Divider(height: 1, color: AppTheme.borderNeutral),
          const SizedBox(height: 10),

          // Quick Search Bar inside bottom sheet
          TextField(
            controller: _searchController,
            focusNode: _searchFocusNode,
            onChanged: notifier.setSearchQuery,
            textInputAction: TextInputAction.search,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppTheme.textForestCharcoal,
            ),
            decoration: InputDecoration(
              hintText: 'Cari nama resep atau bahan...',
              hintStyle: const TextStyle(
                fontSize: 12.5,
                color: AppTheme.textSageGrey,
              ),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 9,
              ),
              filled: true,
              fillColor: AppTheme.scaffoldMintWhite,
              prefixIcon: const Icon(
                Icons.search_rounded,
                size: 18,
                color: AppTheme.forestEmerald,
              ),
              prefixIconConstraints: const BoxConstraints(
                minWidth: 36,
                minHeight: 36,
              ),
              suffixIcon: pantryState.searchQuery.isNotEmpty
                  ? IconButton(
                      tooltip: 'Hapus pencarian',
                      onPressed: () {
                        _searchController.clear();
                        notifier.setSearchQuery('');
                      },
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(
                        Icons.close_rounded,
                        size: 17,
                        color: AppTheme.textSageGrey,
                      ),
                    )
                  : null,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: AppTheme.borderMint),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(color: AppTheme.borderMint),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: const BorderSide(
                  color: AppTheme.mintLeaf,
                  width: 1.4,
                ),
              ),
            ),
          ),

          const SizedBox(height: 8),

          // Horizontal Quick-Filter & Category Chips
          SizedBox(
            height: 32,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemCount: filterChipCount,
              itemBuilder: (context, chipIdx) {
                if (chipIdx == 0) {
                  final isAllActive =
                      !pantryState.readyToCookOnly &&
                      pantryState.selectedCategory == null;
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: _QuickFilterChip(
                      label: 'Semua',
                      active: isAllActive,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        notifier.setCategoryFilter(null);
                        if (pantryState.readyToCookOnly) {
                          notifier.toggleReadyToCookOnly();
                        }
                      },
                    ),
                  );
                }

                if (showReadyChip && chipIdx == 1) {
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: _QuickFilterChip(
                      label: 'Siap Masak',
                      icon: Icons.verified_rounded,
                      active: pantryState.readyToCookOnly,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        notifier.toggleReadyToCookOnly();
                      },
                    ),
                  );
                }

                final catIndex = chipIdx - 1 - (showReadyChip ? 1 : 0);
                final category = categories[catIndex];
                final isSelected = pantryState.selectedCategory == category;
                return Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: _QuickFilterChip(
                    label: RecipeMatcher.formatDisplayName(category),
                    active: isSelected,
                    onTap: () {
                      HapticFeedback.selectionClick();
                      notifier.setCategoryFilter(isSelected ? null : category);
                    },
                  ),
                );
              },
            ),
          ),

          const SizedBox(height: 10),

          Row(
            children: [
              Expanded(
                child: Text(
                  totalCount > shownCount
                      ? 'Rekomendasi Resep ($shownCount dari $totalCount)'
                      : 'Rekomendasi Resep ($shownCount)',
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                    color: AppTheme.textForestCharcoal,
                  ),
                ),
              ),
              if (pantryState.hasActiveFilters)
                GestureDetector(
                  onTap: () => _clearAllFilters(notifier),
                  child: const Text(
                    'Reset Filter',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.forestEmerald,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _QuickFilterChip extends StatelessWidget {
  const _QuickFilterChip({
    required this.label,
    required this.active,
    required this.onTap,
    this.icon,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: active ? AppTheme.forestEmerald : AppTheme.scaffoldMintWhite,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: active ? AppTheme.forestEmerald : AppTheme.borderSlateLight,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 13,
                color: active ? Colors.white : AppTheme.forestEmerald,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: active ? Colors.white : AppTheme.textForestCharcoal,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyRecipeFilterState extends StatelessWidget {
  const _EmptyRecipeFilterState({
    required this.hasFilters,
    required this.hasDetections,
    required this.onResetFilters,
  });

  final bool hasFilters;
  final bool hasDetections;
  final VoidCallback onResetFilters;

  @override
  Widget build(BuildContext context) {
    final title = hasFilters
        ? 'Tidak ada resep sesuai filter'
        : (hasDetections
            ? 'Belum ada resep yang cocok'
            : 'Belum ada resep tersedia');
    final subtitle = hasFilters
        ? 'Coba ubah kata kunci atau reset filter kategori.'
        : 'Arahkan kamera ke bahan lain untuk melihat rekomendasi resep.';

    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppTheme.scaffoldMintWhite,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppTheme.borderMint),
      ),
      child: Column(
        children: [
          const Icon(
            Icons.restaurant_menu_rounded,
            size: 28,
            color: AppTheme.forestEmerald,
          ),
          const SizedBox(height: 8),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: AppTheme.textForestCharcoal,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 12,
              color: AppTheme.textSageGrey,
            ),
          ),
          if (hasFilters) ...[
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: onResetFilters,
              icon: const Icon(Icons.refresh_rounded, size: 16),
              label: const Text('Reset Filter'),
            ),
          ],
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

  static const int _maxMissingChipsPreview = 4;

  @override
  Widget build(BuildContext context) {
    final recipe = match.recipe;
    final pct = match.matchPercentage;
    final hasMatch = match.matchedCount > 0;
    final highMatch = pct >= 70;

    final badgeBg = match.isReadyToCook || highMatch
        ? AppTheme.readyPill
        : (hasMatch ? AppTheme.almostPill : AppTheme.scaffoldMintWhite);
    final badgeFg = match.isReadyToCook || highMatch
        ? AppTheme.readyText
        : (hasMatch ? AppTheme.almostText : AppTheme.textSageGrey);
    final badgeBorder = match.isReadyToCook || highMatch
        ? AppTheme.readyBorder
        : (hasMatch ? AppTheme.almostBorder : AppTheme.borderSlateLight);

    final badgeText = match.isReadyToCook
        ? 'Siap Masak • ${match.matchedCount}/${match.totalLabelCount}'
        : (hasMatch
            ? '${match.matchSummaryBadge} ($pct%)'
            : 'Populer • ${match.totalLabelCount} bahan');

    final missingList = match.missingIngredients;
    final previewMissing = missingList.take(_maxMissingChipsPreview);
    final hiddenMissingCount =
        (missingList.length - _maxMissingChipsPreview).clamp(0, 999);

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
                Flexible(
                  child: Container(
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
                      badgeText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: badgeFg,
                      ),
                    ),
                  ),
                ),
                if (recipe.category.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3.5,
                    ),
                    decoration: BoxDecoration(
                      color: AppTheme.scaffoldMintWhite,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: AppTheme.borderMint),
                    ),
                    child: Text(
                      RecipeMatcher.formatDisplayName(recipe.category),
                      style: const TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.textSageGrey,
                      ),
                    ),
                  ),
                ],
                if (recipe.loves > 0) ...[
                  const SizedBox(width: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.favorite_rounded,
                        size: 12.5,
                        color: Color(0xFFE11D48),
                      ),
                      const SizedBox(width: 2.5),
                      Text(
                        '${recipe.loves}',
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: AppTheme.textSageGrey,
                        ),
                      ),
                    ],
                  ),
                ],
                const Spacer(),
                IconButton(
                  onPressed: () {
                    HapticFeedback.lightImpact();
                    onBookmarkToggle();
                  },
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints.tightFor(
                    width: 30,
                    height: 30,
                  ),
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
              recipe.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w800,
                color: AppTheme.textForestCharcoal,
              ),
            ),
            const SizedBox(height: 8),
            if (match.matchedIngredients.isNotEmpty) ...[
              const Text(
                'Bahan Tersedia',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.forestEmerald,
                ),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 5,
                children: match.matchedIngredients
                    .map(
                      (ing) => _IngredientTag(
                        label: RecipeMatcher.formatDisplayName(ing),
                        matched: true,
                      ),
                    )
                    .toList(growable: false),
              ),
            ],
            if (missingList.isNotEmpty) ...[
              if (match.matchedIngredients.isNotEmpty)
                const SizedBox(height: 7),
              const Text(
                'Bahan Tambahan Lain',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textSageGrey,
                ),
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 6,
                runSpacing: 5,
                children: [
                  ...previewMissing.map(
                    (ing) => _IngredientTag(
                      label: RecipeMatcher.formatDisplayName(ing),
                      matched: false,
                    ),
                  ),
                  if (hiddenMissingCount > 0)
                    _IngredientTag(
                      label: '+$hiddenMissingCount lainnya',
                      matched: false,
                      isOverflowBadge: true,
                    ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            Text(
              '${recipe.displayIngredients.length} bahan • ${recipe.steps.length} langkah',
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: AppTheme.textSageGrey,
              ),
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
    this.isOverflowBadge = false,
  });

  final String label;
  final bool matched;
  final bool isOverflowBadge;

  @override
  Widget build(BuildContext context) {
    final prefix = matched ? '✓ ' : (isOverflowBadge ? '' : '+ ');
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
        '$prefix$label',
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

class _LowLightExposurePanel extends StatelessWidget {
  const _LowLightExposurePanel({
    required this.isLowLight,
    required this.meanLuma,
    required this.showSlider,
    required this.minExposure,
    required this.maxExposure,
    required this.currentExposure,
    required this.isManualOverride,
    required this.onExposureChanged,
    required this.onResetAuto,
  });

  final bool isLowLight;
  final double meanLuma;
  final bool showSlider;
  final double minExposure;
  final double maxExposure;
  final double currentExposure;
  final bool isManualOverride;
  final ValueChanged<double> onExposureChanged;
  final VoidCallback onResetAuto;

  @override
  Widget build(BuildContext context) {
    final safeVal = currentExposure.clamp(minExposure, maxExposure);
    final sign = safeVal >= 0 ? '+' : '';

    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xFF0F291E).withValues(alpha: 0.78),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: isLowLight
                  ? const Color(0xFFFBBF24).withValues(alpha: 0.65)
                  : Colors.white.withValues(alpha: 0.22),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isLowLight)
                Row(
                  children: [
                    const Icon(
                      Icons.nightlight_round,
                      size: 14,
                      color: Color(0xFFFBBF24),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Mode Cahaya Rendah (Luma ${meanLuma.round()})',
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFFEF3C7),
                        ),
                      ),
                    ),
                    Text(
                      '$sign${safeVal.toStringAsFixed(1)} EV',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.brightMint,
                      ),
                    ),
                  ],
                ),
              if (showSlider && maxExposure > minExposure) ...[
                if (isLowLight) const SizedBox(height: 2),
                Row(
                  children: [
                    const Icon(
                      Icons.wb_sunny_outlined,
                      size: 14,
                      color: Colors.white70,
                    ),
                    const SizedBox(width: 4),
                    if (!isLowLight)
                      Text(
                        '$sign${safeVal.toStringAsFixed(1)} EV',
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2.5,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 6.5,
                          ),
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 12,
                          ),
                        ),
                        child: Slider(
                          value: safeVal,
                          min: minExposure,
                          max: maxExposure,
                          activeColor: AppTheme.brightMint,
                          inactiveColor: Colors.white24,
                          onChanged: onExposureChanged,
                        ),
                      ),
                    ),
                    if (isManualOverride)
                      GestureDetector(
                        onTap: onResetAuto,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: AppTheme.brightMint.withValues(alpha: 0.2),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: AppTheme.brightMint.withValues(alpha: 0.6),
                            ),
                          ),
                          child: const Text(
                            'Auto',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              color: AppTheme.brightMint,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _DebugDiagnosticsHud extends StatelessWidget {
  const _DebugDiagnosticsHud({
    required this.diagnostics,
    required this.isMockMode,
    required this.exposureOffset,
    required this.manualExposure,
  });

  final FrameDiagnostics? diagnostics;
  final bool isMockMode;
  final double exposureOffset;
  final bool manualExposure;

  @override
  Widget build(BuildContext context) {
    final d = diagnostics;
    final fpsText = d == null ? '--' : d.inferenceFps.toStringAsFixed(1);
    final totalText = d == null ? '--' : d.totalMs.toStringAsFixed(1);
    final prepText = d == null ? '--' : d.preprocessMs.toStringAsFixed(1);
    final infText = d == null ? '--' : d.inferenceMs.toStringAsFixed(1);
    final lumaText = d == null ? '--' : d.meanLuma.toStringAsFixed(1);
    final enhanceText = d == null
        ? '--'
        : (d.lowLightEnhanced
            ? 'ON (γ=${d.appliedGamma.toStringAsFixed(2)})'
            : 'OFF');
    final evSign = exposureOffset >= 0 ? '+' : '';
    final evMode = manualExposure ? 'Manual' : 'Auto';

    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: AppTheme.brightMint.withValues(alpha: 0.45),
          ),
        ),
        child: DefaultTextStyle(
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 10.5,
            height: 1.35,
            color: Colors.white,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                isMockMode
                    ? 'HUD: MOCK MODE (best.tflite tidak aktif)'
                    : 'FPS: $fpsText | $totalText ms (Prep ${prepText}ms • Inf ${infText}ms)',
                style: const TextStyle(
                  color: AppTheme.brightMint,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text('Luma: $lumaText / 255 | Low-Light LUT: $enhanceText'),
              Text(
                'EV: $evSign${exposureOffset.toStringAsFixed(2)} ($evMode) | '
                'Boxes: ${d?.rawDetectionCount ?? 0} raw / ${d?.stabilizedCount ?? 0} valid',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FocusReticlePainter extends CustomPainter {
  const _FocusReticlePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = AppTheme.brightMint
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;

    final rect = Rect.fromLTWH(2, 2, size.width - 4, size.height - 4);
    const corner = 12.0;

    // Corner brackets
    final paths = <Path>[
      Path()
        ..moveTo(rect.left, rect.top + corner)
        ..lineTo(rect.left, rect.top)
        ..lineTo(rect.left + corner, rect.top),
      Path()
        ..moveTo(rect.right - corner, rect.top)
        ..lineTo(rect.right, rect.top)
        ..lineTo(rect.right, rect.top + corner),
      Path()
        ..moveTo(rect.left, rect.bottom - corner)
        ..lineTo(rect.left, rect.bottom)
        ..lineTo(rect.left + corner, rect.bottom),
      Path()
        ..moveTo(rect.right - corner, rect.bottom)
        ..lineTo(rect.right, rect.bottom)
        ..lineTo(rect.right, rect.bottom - corner),
    ];
    for (final p in paths) {
      canvas.drawPath(p, paint);
    }

    // Center crosshair dot
    canvas.drawCircle(
      rect.center,
      2.5,
      Paint()
        ..color = AppTheme.brightMint
        ..style = PaintingStyle.fill,
    );
  }

  @override
  bool shouldRepaint(covariant _FocusReticlePainter oldDelegate) => false;
}

/// Draws real-time YOLO bounding boxes with distinct per-class colors and
/// confidence scores (e.g. `bawang_putih 0.78`) in Debug & Diagnostics mode.
class _DetectionBoxesPainter extends CustomPainter {
  const _DetectionBoxesPainter({required this.detections});

  final List<DetectedClass> detections;

  static const List<Color> _classPalette = <Color>[
    Color(0xFF4ADE80), // Mint Green
    Color(0xFF38BDF8), // Sky Blue
    Color(0xFFFBBF24), // Amber Gold
    Color(0xFFF472B6), // Pink
    Color(0xFFA78BFA), // Violet
    Color(0xFFFB7185), // Rose Red
    Color(0xFF2DD4BF), // Teal
    Color(0xFFFB923C), // Orange
    Color(0xFFA3E635), // Lime
    Color(0xFF60A5FA), // Blue
    Color(0xFFE879F9), // Fuchsia
    Color(0xFFFACC15), // Yellow
  ];

  static Color _colorFor(DetectedClass det) {
    final idx = det.classIndex >= 0 ? det.classIndex : det.label.hashCode.abs();
    return _classPalette[idx % _classPalette.length];
  }

  @override
  void paint(Canvas canvas, Size size) {
    final fontSize = math.max(11.0, size.width * 0.030);

    for (final det in detections) {
      final box = det.normalizedBox;
      if (box == null || box.width <= 0 || box.height <= 0) continue;

      final color = _colorFor(det);
      final baseStroke = math.max(2.0, size.width * 0.0048);
      final strokePaint = Paint()
        ..color = det.isConfirmed ? color : color.withValues(alpha: 0.50)
        ..style = PaintingStyle.stroke
        ..strokeWidth = det.isConfirmed ? baseStroke : baseStroke * 0.65;

      final fillPaint = Paint()
        ..color = det.isConfirmed
            ? color.withValues(alpha: 0.88)
            : Colors.black.withValues(alpha: 0.65)
        ..style = PaintingStyle.fill;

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

      final caption = '${det.label} ${det.confidence.toStringAsFixed(2)}';
      final tp = TextPainter(
        text: TextSpan(
          text: caption,
          style: TextStyle(
            color: det.isConfirmed ? const Color(0xFF07160E) : color,
            fontSize: fontSize,
            fontWeight: FontWeight.w800,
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
