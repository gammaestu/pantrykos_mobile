import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:tflite_flutter/tflite_flutter.dart';

import 'detection_stabilizer.dart';
import 'low_light_engine.dart';
import 'recipe_matcher.dart';

export 'detection_stabilizer.dart' show DetectedClass, DetectionStabilizer;
export 'low_light_engine.dart' show LowLightEngine, LowLightLut, LumaStats;

/// Real-time telemetry emitted by [TfliteDetectorService] per processed frame.
class FrameDiagnostics {
  const FrameDiagnostics({
    required this.meanLuma,
    required this.lowLightEnhanced,
    required this.appliedGamma,
    required this.preprocessMs,
    required this.inferenceMs,
    required this.totalMs,
    required this.inferenceFps,
    required this.rawDetectionCount,
    required this.stabilizedCount,
  });

  final double meanLuma;
  final bool lowLightEnhanced;
  final double appliedGamma;
  final double preprocessMs;
  final double inferenceMs;
  final double totalMs;
  final double inferenceFps;
  final int rawDetectionCount;
  final int stabilizedCount;
}

/// Complete per-frame result separating stabilized ingredients from HUD overlay boxes.
class DetectionFrameResult {
  const DetectionFrameResult({
    required this.stabilizedDetections,
    required this.overlayDetections,
    required this.diagnostics,
  });

  /// Confirmed ingredients (3/5 frame voting + 1.5s cooldown) for chips & RecipeMatcher.
  final List<DetectedClass> stabilizedDetections;

  /// All post-NMS bounding boxes for HUD debugging (tagged with [DetectedClass.isConfirmed]).
  final List<DetectedClass> overlayDetections;

  /// Per-frame timing, brightness, and enhancement telemetry.
  final FrameDiagnostics diagnostics;
}

/// Letterbox geometry transforming upright portrait frames into square YOLO inputs.
class LetterboxGeometry {
  const LetterboxGeometry({
    required this.newW,
    required this.newH,
    required this.padX,
    required this.padY,
    required this.dstW,
    required this.dstH,
  });

  final int newW;
  final int newH;
  final int padX;
  final int padY;
  final int dstW;
  final int dstH;

  static LetterboxGeometry compute({
    required int srcW,
    required int srcH,
    required int sensorOrientation,
    required int dstW,
    required int dstH,
  }) {
    final orientation = ((sensorOrientation % 360) + 360) % 360;
    final rotated = orientation == 90 || orientation == 270;
    final rotW = rotated ? srcH : srcW;
    final rotH = rotated ? srcW : srcH;

    final scale = math.min(dstW / rotW, dstH / rotH);
    final newW = math.max(1, (rotW * scale).round());
    final newH = math.max(1, (rotH * scale).round());
    final padX = (dstW - newW) ~/ 2;
    final padY = (dstH - newH) ~/ 2;

    return LetterboxGeometry(
      newW: newW,
      newH: newH,
      padX: padX,
      padY: padY,
      dstW: dstW,
      dstH: dstH,
    );
  }
}

class _FramePreprocessArgs {
  const _FramePreprocessArgs({
    required this.planesTransferables,
    required this.rowStrides,
    required this.pixelStrides,
    required this.srcWidth,
    required this.srcHeight,
    required this.isBgra,
    required this.effectiveRotation,
    required this.targetWidth,
    required this.targetHeight,
    required this.asFloat,
    required this.isInt8,
  });

  final List<TransferableTypedData> planesTransferables;
  final List<int> rowStrides;
  final List<int> pixelStrides;
  final int srcWidth;
  final int srcHeight;
  final bool isBgra;
  final int effectiveRotation;
  final int targetWidth;
  final int targetHeight;
  final bool asFloat;
  final bool isInt8;
}

class _FramePreprocessResult {
  const _FramePreprocessResult({
    required this.tensorBytes,
    required this.meanLuma,
    required this.lowLightEnhanced,
    required this.appliedGamma,
  });

  final TransferableTypedData tensorBytes;
  final double meanLuma;
  final bool lowLightEnhanced;
  final double appliedGamma;
}

/// Runs luma estimation, adaptive LUT low-light enhancement, sensor rotation,
/// Ultralytics letterbox (`114` gray padding), and 100% RGB conversion inside a
/// background isolate.
_FramePreprocessResult _preprocessFrameInIsolate(_FramePreprocessArgs args) {
  final planes = <Uint8List>[
    for (final t in args.planesTransferables) t.materialize().asUint8List(),
  ];

  final dstW = args.targetWidth;
  final dstH = args.targetHeight;
  final srcW = args.srcWidth;
  final srcH = args.srcHeight;
  final totalPixels = dstW * dstH;

  final yPlane = planes[0];
  final yRowStride = args.rowStrides[0];
  final yPixelStride = args.pixelStrides[0];

  final lumaStats = args.isBgra
      ? LowLightEngine.analyzeBgraLuma(yPlane, srcW, srcH, yRowStride, step: 6)
      : LowLightEngine.analyzeYuv420Luma(
          yPlane,
          srcW,
          srcH,
          yRowStride,
          pixelStride: yPixelStride,
          step: 6,
        );

  final lut = LowLightEngine.buildLut(
    meanLuma: lumaStats.meanLuma,
    pLow: lumaStats.pLow,
    pHigh: lumaStats.pHigh,
  );
  final floatLut = lut.floatLut;
  final uint8Lut = lut.uint8Lut;

  final Float32List? floatBuf =
      args.asFloat ? Float32List(totalPixels * 3) : null;
  final Uint8List uintBuf =
      args.asFloat ? floatBuf!.buffer.asUint8List() : Uint8List(totalPixels * 3);

  final orientation = args.effectiveRotation;
  final rotated = orientation == 90 || orientation == 270;
  final rotW = rotated ? srcH : srcW;
  final rotH = rotated ? srcW : srcH;

  final geo = LetterboxGeometry.compute(
    srcW: srcW,
    srcH: srcH,
    sensorOrientation: orientation,
    dstW: dstW,
    dstH: dstH,
  );
  final padEndX = geo.padX + geo.newW;
  final padEndY = geo.padY + geo.newH;
  const double padGrayFloat = 114.0 / 255.0;
  const int padGrayUint = 114;
  final int padGrayInt8 = (114 - 128) & 0xFF;

  final isThreePlaneYuv = !args.isBgra && planes.length >= 3;
  final isTwoPlaneNv = !args.isBgra && planes.length == 2;
  final uPlane = isThreePlaneYuv ? planes[1] : null;
  final vPlane = isThreePlaneYuv ? planes[2] : null;
  final nvPlane = isTwoPlaneNv ? planes[1] : null;
  final uRowStride = isThreePlaneYuv ? args.rowStrides[1] : 0;
  final vRowStride = isThreePlaneYuv ? args.rowStrides[2] : 0;
  final nvRowStride = isTwoPlaneNv ? args.rowStrides[1] : 0;
  final uPixelStride = isThreePlaneYuv ? args.pixelStrides[1] : 1;
  final vPixelStride = isThreePlaneYuv ? args.pixelStrides[2] : 1;
  final nvPixelStride = isTwoPlaneNv ? math.max(2, args.pixelStrides[1]) : 2;

  var outIdx = 0;

  for (var dy = 0; dy < dstH; dy++) {
    final inY = dy >= geo.padY && dy < padEndY;
    final ry = inY ? ((dy - geo.padY) * rotH) ~/ geo.newH : 0;

    for (var dx = 0; dx < dstW; dx++) {
      if (!inY || dx < geo.padX || dx >= padEndX) {
        if (floatBuf != null) {
          floatBuf[outIdx] = padGrayFloat;
          floatBuf[outIdx + 1] = padGrayFloat;
          floatBuf[outIdx + 2] = padGrayFloat;
        } else {
          final fill = args.isInt8 ? padGrayInt8 : padGrayUint;
          uintBuf[outIdx] = fill;
          uintBuf[outIdx + 1] = fill;
          uintBuf[outIdx + 2] = fill;
        }
        outIdx += 3;
        continue;
      }

      final rx = ((dx - geo.padX) * rotW) ~/ geo.newW;

      final int sx;
      final int sy;
      switch (orientation) {
        case 90:
          sx = ry;
          sy = srcH - 1 - rx;
        case 180:
          sx = srcW - 1 - rx;
          sy = srcH - 1 - ry;
        case 270:
          sx = srcW - 1 - ry;
          sy = rx;
        default:
          sx = rx;
          sy = ry;
      }

      final safeX = sx.clamp(0, srcW - 1);
      final safeY = sy.clamp(0, srcH - 1);

      int r;
      int g;
      int b;

      if (args.isBgra) {
        final offset = safeY * yRowStride + safeX * 4;
        if (offset + 2 < yPlane.length) {
          b = yPlane[offset];
          g = yPlane[offset + 1];
          r = yPlane[offset + 2];
        } else {
          r = 0;
          g = 0;
          b = 0;
        }
      } else {
        final yIndex = safeY * yRowStride + safeX * yPixelStride;
        final yVal = yIndex < yPlane.length ? yPlane[yIndex] : 0;

        if (!isThreePlaneYuv && !isTwoPlaneNv) {
          r = yVal;
          g = yVal;
          b = yVal;
        } else {
          final uvRow = safeY >> 1;
          final uvCol = safeX >> 1;
          final int uVal;
          final int vVal;

          if (isThreePlaneYuv) {
            final uIndex = uvRow * uRowStride + uvCol * uPixelStride;
            final vIndex = uvRow * vRowStride + uvCol * vPixelStride;
            uVal = uIndex < uPlane!.length ? uPlane[uIndex] : 128;
            vVal = vIndex < vPlane!.length ? vPlane[vIndex] : 128;
          } else {
            final nvIndex = uvRow * nvRowStride + uvCol * nvPixelStride;
            vVal = nvIndex < nvPlane!.length ? nvPlane[nvIndex] : 128;
            uVal = nvIndex + 1 < nvPlane.length ? nvPlane[nvIndex + 1] : 128;
          }

          final uDiff = uVal - 128;
          final vDiff = vVal - 128;
          // Integer ITU-R BT.601 full-range YUV -> 100% RGB
          r = (yVal + ((1436 * vDiff) >> 10)).clamp(0, 255);
          g = (yVal - ((352 * uDiff + 731 * vDiff) >> 10)).clamp(0, 255);
          b = (yVal + ((1815 * uDiff) >> 10)).clamp(0, 255);
        }
      }

      if (floatBuf != null) {
        floatBuf[outIdx] = floatLut[r];
        floatBuf[outIdx + 1] = floatLut[g];
        floatBuf[outIdx + 2] = floatLut[b];
      } else if (args.isInt8) {
        uintBuf[outIdx] = (uint8Lut[r] - 128) & 0xFF;
        uintBuf[outIdx + 1] = (uint8Lut[g] - 128) & 0xFF;
        uintBuf[outIdx + 2] = (uint8Lut[b] - 128) & 0xFF;
      } else {
        uintBuf[outIdx] = uint8Lut[r];
        uintBuf[outIdx + 1] = uint8Lut[g];
        uintBuf[outIdx + 2] = uint8Lut[b];
      }
      outIdx += 3;
    }
  }

  return _FramePreprocessResult(
    tensorBytes: TransferableTypedData.fromList([uintBuf]),
    meanLuma: lumaStats.meanLuma,
    lowLightEnhanced: lut.isEnhanced,
    appliedGamma: lut.gamma,
  );
}

class _RawBoxCandidate {
  const _RawBoxCandidate({
    required this.classIndex,
    required this.confidence,
    required this.xc,
    required this.yc,
    required this.w,
    required this.h,
  });

  final int classIndex;
  final double confidence;
  final double xc;
  final double yc;
  final double w;
  final double h;
}

class _FilteredDetection {
  const _FilteredDetection({
    required this.classIndex,
    required this.confidence,
    required this.box,
    required this.areaRatio,
  });

  final int classIndex;
  final double confidence;
  final Rect box;
  final double areaRatio;
}

/// Production-grade on-device TFLite YOLO detector reading `assets/ml/best.tflite`
/// and `assets/ml/labels.txt`.
///
/// Features:
/// - Isolate-backed YUV420/BGRA8888 -> RGB conversion with sensor rotation & 114-gray letterbox
/// - Adaptive low-light gamma + contrast stretch via 256-entry LUT
/// - Per-class confidence thresholds (`mie_instan` stricter, small spices looser)
/// - Geometric sanity filtering (0.5% .. 85% frame area)
/// - Class-aware NMS (0.45 same-class, 0.75 cross-class)
/// - 5-frame voting buffer (`3/5` hits) with 1.5s exit cooldown
class TfliteDetectorService {
  TfliteDetectorService({
    this.confidenceThreshold = defaultConfidenceThreshold,
    Map<String, double>? perClassThresholds,
    this.nmsIouThreshold = defaultNmsIouThreshold,
    this.crossClassIouThreshold = defaultCrossClassIouThreshold,
    this.minBoxAreaRatio = defaultMinBoxAreaRatio,
    this.maxBoxAreaRatio = defaultMaxBoxAreaRatio,
    DetectionStabilizer? stabilizer,
    AssetBundle? assetBundle,
  })  : perClassThresholds = Map<String, double>.unmodifiable(
          perClassThresholds ?? defaultPerClassThresholds,
        ),
        _stabilizer = stabilizer ??
            DetectionStabilizer(
              windowSize: 5,
              minHitsToConfirm: 3,
              cooldownDuration: const Duration(milliseconds: 1500),
            ),
        _assetBundle = assetBundle ?? rootBundle;

  static const String modelAssetPath = 'assets/ml/best.tflite';
  static const String labelsAssetPath = 'assets/ml/labels.txt';

  static const double defaultConfidenceThreshold = 0.45;
  static const double defaultNmsIouThreshold = 0.45;
  static const double defaultCrossClassIouThreshold = 0.75;
  static const double defaultMinBoxAreaRatio = 0.005;
  static const double defaultMaxBoxAreaRatio = 0.85;

  /// Stricter thresholds for classes prone to background false positives,
  /// and slightly looser thresholds for small ingredients.
  static const Map<String, double> defaultPerClassThresholds = <String, double>{
    'mie_instan': 0.60,
    'kornet_kaleng': 0.52,
    'saus_sambal': 0.50,
    'bawang_putih': 0.40,
    'bawang_merah': 0.40,
    'telur': 0.40,
    'cabai': 0.40,
    'kemiri': 0.40,
  };

  /// Exact 37-class list matching `assets/ml/labels.txt` and `best.tflite`.
  static const List<String> _fallbackLabels = <String>[
    'bawang_bombai',
    'bawang_merah',
    'bawang_putih',
    'bayam',
    'cabai',
    'cengkeh',
    'daun_jeruk',
    'daun_salam',
    'jagung',
    'jahe',
    'kacang_polong',
    'kapulaga',
    'kayu_manis',
    'kembang_kol',
    'kemiri',
    'kencur',
    'kentang',
    'ketumbar',
    'kornet_kaleng',
    'kubis',
    'kunyit',
    'labu',
    'labu_air',
    'lada',
    'lengkuas',
    'mie_instan',
    'paprika',
    'pare',
    'saus_sambal',
    'serai',
    'sosis',
    'telur',
    'tempe',
    'terong',
    'timun',
    'tomat',
    'wortel',
  ];

  final double confidenceThreshold;
  final Map<String, double> perClassThresholds;
  final double nmsIouThreshold;
  final double crossClassIouThreshold;
  final double minBoxAreaRatio;
  final double maxBoxAreaRatio;
  final DetectionStabilizer _stabilizer;
  final AssetBundle _assetBundle;

  Interpreter? _interpreter;
  IsolateInterpreter? _isolateInterpreter;
  List<int> _inputShape = const <int>[];
  TensorType _inputType = TensorType.float32;
  List<int> _outputShape = const <int>[];
  TensorType _outputType = TensorType.float32;
  double _outputScale = 1.0;
  int _outputZeroPoint = 0;

  Float32List? _reusableFloatOutput;
  Uint8List? _reusableUintOutput;
  Int8List? _reusableInt8Output;

  List<String> _labels = const <String>[];
  bool _isInitialized = false;
  bool _isMockMode = false;
  bool _isDisposed = false;
  bool _isInferring = false;
  bool _disposePending = false;
  double _emaFps = 0.0;

  bool get isInitialized => _isInitialized;
  bool get isMockMode => _isMockMode;
  List<String> get labels => _labels;

  /// Clears temporal voting history and cooldown memory.
  void resetTemporalHistory() {
    _stabilizer.reset();
  }

  /// Loads `assets/ml/labels.txt` and `assets/ml/best.tflite`.
  /// Falls back to `isMockMode = true` cleanly if `best.tflite` is absent.
  Future<void> initialize() async {
    if (_isInitialized || _isDisposed) return;

    await _loadLabels();

    try {
      final options = InterpreterOptions()..threads = 4;
      final interpreter = await Interpreter.fromAsset(
        modelAssetPath,
        options: options,
      );
      if (_isDisposed) {
        interpreter.close();
        return;
      }

      _interpreter = interpreter;

      final inputTensor = interpreter.getInputTensor(0);
      final outputTensor = interpreter.getOutputTensor(0);
      _inputShape = List<int>.unmodifiable(inputTensor.shape);
      _inputType = inputTensor.type;
      _outputShape = List<int>.unmodifiable(outputTensor.shape);
      _outputType = outputTensor.type;
      _outputScale = outputTensor.params.scale;
      _outputZeroPoint = outputTensor.params.zeroPoint;

      final totalOutputElements = _outputShape.fold<int>(1, (a, b) => a * b);
      if (_outputType == TensorType.uint8) {
        _reusableUintOutput = Uint8List(totalOutputElements);
      } else if (_outputType == TensorType.int8) {
        _reusableInt8Output = Int8List(totalOutputElements);
      } else {
        _reusableFloatOutput = Float32List(totalOutputElements);
      }

      _isolateInterpreter = await IsolateInterpreter.create(
        address: interpreter.address,
      );
      if (_isDisposed) {
        await _closeNativeHandles();
        return;
      }
      _isMockMode = false;

      debugPrint(
        'TfliteDetectorService initialized: input=$_inputShape ($_inputType), '
        'output=$_outputShape ($_outputType), labels=${_labels.length}',
      );
    } catch (e) {
      debugPrint(
        'TfliteDetectorService: $modelAssetPath belum tersedia ($e). '
        'Mengaktifkan mode mock/fallback.',
      );
      await _closeNativeHandles();
      _isMockMode = true;
    }

    _isInitialized = true;
  }

  Future<void> _loadLabels() async {
    try {
      final raw = await _assetBundle.loadString(labelsAssetPath);
      final parsed = raw
          .split(RegExp(r'\r?\n'))
          .map(RecipeMatcher.normalizeLabel)
          .where((line) => line.isNotEmpty)
          .toList(growable: false);
      _labels = parsed.isNotEmpty
          ? List<String>.unmodifiable(parsed)
          : _fallbackLabels;
    } catch (_) {
      _labels = _fallbackLabels;
    }
  }

  /// Backward-compatible wrapper returning only stabilized ingredient detections.
  Future<List<DetectedClass>> detectFromCameraImageAsync(
    CameraImage image, {
    int sensorOrientation = 90,
  }) async {
    final result = await detectFrameWithDiagnosticsAsync(
      image,
      sensorOrientation: sensorOrientation,
    );
    return result.stabilizedDetections;
  }

  /// Runs isolate-backed preprocessing (luma + adaptive LUT + rotation + letterbox),
  /// TFLite inference, per-class thresholding, geometric sanity filtering,
  /// Class-Aware NMS, and 5-frame temporal stabilization.
  Future<DetectionFrameResult> detectFrameWithDiagnosticsAsync(
    CameraImage image, {
    int sensorOrientation = 90,
  }) async {
    final emptyDiagnostics = FrameDiagnostics(
      meanLuma: 128.0,
      lowLightEnhanced: false,
      appliedGamma: 1.0,
      preprocessMs: 0.0,
      inferenceMs: 0.0,
      totalMs: 0.0,
      inferenceFps: _emaFps,
      rawDetectionCount: 0,
      stabilizedCount: _stabilizer.activeDetections.length,
    );

    final interpreter = _interpreter;
    if (_isDisposed ||
        _isMockMode ||
        interpreter == null ||
        _labels.isEmpty ||
        _inputShape.length < 4 ||
        image.planes.isEmpty) {
      return DetectionFrameResult(
        stabilizedDetections: const <DetectedClass>[],
        overlayDetections: const <DetectedClass>[],
        diagnostics: emptyDiagnostics,
      );
    }

    final isBgra = image.format.group == ImageFormatGroup.bgra8888;
    final isYuv = image.format.group == ImageFormatGroup.yuv420 ||
        image.format.group == ImageFormatGroup.nv21;
    if (!isBgra && !isYuv) {
      return DetectionFrameResult(
        stabilizedDetections: const <DetectedClass>[],
        overlayDetections: const <DetectedClass>[],
        diagnostics: emptyDiagnostics,
      );
    }

    final targetHeight = _inputShape[1];
    final targetWidth = _inputShape[2];
    if (targetHeight <= 0 || targetWidth <= 0) {
      return DetectionFrameResult(
        stabilizedDetections: const <DetectedClass>[],
        overlayDetections: const <DetectedClass>[],
        diagnostics: emptyDiagnostics,
      );
    }

    // Copy camera planes synchronously BEFORE any async gap so native buffers
    // are never recycled mid-read.
    final planesTransferables = <TransferableTypedData>[
      for (final plane in image.planes)
        TransferableTypedData.fromList([Uint8List.fromList(plane.bytes)]),
    ];
    final rowStrides = <int>[
      for (final plane in image.planes) plane.bytesPerRow,
    ];
    final pixelStrides = <int>[
      for (final plane in image.planes) plane.bytesPerPixel ?? 1,
    ];

    final effectiveRotation = (isBgra && image.width < image.height)
        ? 0
        : ((sensorOrientation % 360) + 360) % 360;

    final geometry = LetterboxGeometry.compute(
      srcW: image.width,
      srcH: image.height,
      sensorOrientation: effectiveRotation,
      dstW: targetWidth,
      dstH: targetHeight,
    );

    final totalSw = Stopwatch()..start();
    final prepSw = Stopwatch()..start();

    final prepResult = await compute(
      _preprocessFrameInIsolate,
      _FramePreprocessArgs(
        planesTransferables: planesTransferables,
        rowStrides: rowStrides,
        pixelStrides: pixelStrides,
        srcWidth: image.width,
        srcHeight: image.height,
        isBgra: isBgra,
        effectiveRotation: effectiveRotation,
        targetWidth: targetWidth,
        targetHeight: targetHeight,
        asFloat: _inputType != TensorType.uint8 && _inputType != TensorType.int8,
        isInt8: _inputType == TensorType.int8,
      ),
    );
    prepSw.stop();

    if (_isDisposed || _interpreter == null) {
      return DetectionFrameResult(
        stabilizedDetections: const <DetectedClass>[],
        overlayDetections: const <DetectedClass>[],
        diagnostics: emptyDiagnostics,
      );
    }

    final inputBytes = prepResult.tensorBytes.materialize().asUint8List();

    final Object outputTarget;
    final totalOut = _outputShape.fold<int>(1, (a, b) => a * b);
    if (_outputType == TensorType.uint8) {
      _reusableUintOutput ??= Uint8List(totalOut);
      outputTarget = _reusableUintOutput!.buffer;
    } else if (_outputType == TensorType.int8) {
      _reusableInt8Output ??= Int8List(totalOut);
      outputTarget = _reusableInt8Output!.buffer;
    } else {
      _reusableFloatOutput ??= Float32List(totalOut);
      outputTarget = _reusableFloatOutput!.buffer;
    }

    final infSw = Stopwatch()..start();
    _isInferring = true;
    try {
      final isolateInterpreter = _isolateInterpreter;
      if (isolateInterpreter != null) {
        await isolateInterpreter.run(inputBytes, outputTarget);
      } else {
        interpreter.run(inputBytes, outputTarget);
      }
    } finally {
      _isInferring = false;
      if (_disposePending) {
        await _closeNativeHandles();
      }
    }
    infSw.stop();

    if (_isDisposed) {
      return DetectionFrameResult(
        stabilizedDetections: const <DetectedClass>[],
        overlayDetections: const <DetectedClass>[],
        diagnostics: emptyDiagnostics,
      );
    }

    final rawDetections = decodeYoloOutput(
      outputShape: _outputShape,
      readValue: _readOutputValue,
      labels: _labels,
      geometry: geometry,
      confidenceThreshold: confidenceThreshold,
      perClassThresholds: perClassThresholds,
      nmsIouThreshold: nmsIouThreshold,
      crossClassIouThreshold: crossClassIouThreshold,
      minBoxAreaRatio: minBoxAreaRatio,
      maxBoxAreaRatio: maxBoxAreaRatio,
    );

    final stabilized = _stabilizer.update(rawDetections);
    final confirmedLabels = _stabilizer.confirmedLabels;

    final seenLabelsInFrame = <String>{};
    final overlay = <DetectedClass>[];
    for (final det in rawDetections) {
      seenLabelsInFrame.add(det.label);
      overlay.add(
        det.copyWith(isConfirmed: confirmedLabels.contains(det.label)),
      );
    }
    for (final held in stabilized) {
      if (!seenLabelsInFrame.contains(held.label) &&
          held.normalizedBox != null) {
        overlay.add(held);
      }
    }

    totalSw.stop();
    final totalMs = totalSw.elapsedMicroseconds / 1000.0;
    final instFps = 1000.0 / math.max(totalMs, 1.0);
    _emaFps = _emaFps == 0.0 ? instFps : (_emaFps * 0.8 + instFps * 0.2);

    return DetectionFrameResult(
      stabilizedDetections: stabilized,
      overlayDetections: List<DetectedClass>.unmodifiable(overlay),
      diagnostics: FrameDiagnostics(
        meanLuma: prepResult.meanLuma,
        lowLightEnhanced: prepResult.lowLightEnhanced,
        appliedGamma: prepResult.appliedGamma,
        preprocessMs: prepSw.elapsedMicroseconds / 1000.0,
        inferenceMs: infSw.elapsedMicroseconds / 1000.0,
        totalMs: totalMs,
        inferenceFps: _emaFps,
        rawDetectionCount: rawDetections.length,
        stabilizedCount: stabilized.length,
      ),
    );
  }

  double _readOutputValue(int index) {
    if (_outputType == TensorType.uint8) {
      final raw = _reusableUintOutput![index];
      final scale = _outputScale == 0.0 ? 1.0 : _outputScale;
      return (raw - _outputZeroPoint) * scale;
    }
    if (_outputType == TensorType.int8) {
      final raw = _reusableInt8Output![index];
      final scale = _outputScale == 0.0 ? 1.0 : _outputScale;
      return (raw - _outputZeroPoint) * scale;
    }
    return _reusableFloatOutput![index];
  }

  /// Dynamically decodes YOLOv8/v11 (`[1, 4+C, N]` or `[1, N, 4+C]`) or YOLOv5
  /// (`[1, 5+C, N]` or `[1, N, 5+C]`) output tensors, un-letterboxes bounding
  /// boxes, filters extreme box areas, and applies Class-Aware NMS.
  @visibleForTesting
  static List<DetectedClass> decodeYoloOutput({
    required List<int> outputShape,
    required double Function(int index) readValue,
    required List<String> labels,
    required LetterboxGeometry geometry,
    double confidenceThreshold = defaultConfidenceThreshold,
    Map<String, double> perClassThresholds = defaultPerClassThresholds,
    double nmsIouThreshold = defaultNmsIouThreshold,
    double crossClassIouThreshold = defaultCrossClassIouThreshold,
    double minBoxAreaRatio = defaultMinBoxAreaRatio,
    double maxBoxAreaRatio = defaultMaxBoxAreaRatio,
  }) {
    final numClasses = labels.length;
    if (numClasses == 0) return const <DetectedClass>[];

    final classThresholds = List<double>.generate(
      numClasses,
      (i) => perClassThresholds[labels[i]] ?? confidenceThreshold,
      growable: false,
    );

    // 2D Classification fallback: [1, numClasses]
    if (outputShape.length == 2 && outputShape[1] >= numClasses) {
      final results = <DetectedClass>[];
      for (var c = 0; c < numClasses; c++) {
        final score = readValue(c);
        if (!score.isNaN && score.isFinite && score >= classThresholds[c]) {
          results.add(
            DetectedClass(
              label: labels[c],
              confidence: score.clamp(0.0, 1.0),
              classIndex: c,
              isConfirmed: false,
            ),
          );
        }
      }
      results.sort((a, b) => b.confidence.compareTo(a.confidence));
      return results;
    }

    if (outputShape.length != 3) {
      return const <DetectedClass>[];
    }

    final dim1 = outputShape[1];
    final dim2 = outputShape[2];
    final rawCandidates = <_RawBoxCandidate>[];

    final bool isTransposed;
    final bool hasObjectness;
    final int effectiveClasses;
    final int numBoxes;

    if (dim1 == 4 + numClasses) {
      isTransposed = true;
      hasObjectness = false;
      effectiveClasses = numClasses;
      numBoxes = dim2;
    } else if (dim2 == 4 + numClasses) {
      isTransposed = false;
      hasObjectness = false;
      effectiveClasses = numClasses;
      numBoxes = dim1;
    } else if (dim1 == 5 + numClasses) {
      isTransposed = true;
      hasObjectness = true;
      effectiveClasses = numClasses;
      numBoxes = dim2;
    } else if (dim2 == 5 + numClasses) {
      isTransposed = false;
      hasObjectness = true;
      effectiveClasses = numClasses;
      numBoxes = dim1;
    } else if (dim1 < dim2 && dim1 > 4) {
      isTransposed = true;
      hasObjectness = false;
      effectiveClasses = math.min(numClasses, dim1 - 4);
      numBoxes = dim2;
    } else if (dim2 > 4) {
      isTransposed = false;
      hasObjectness = false;
      effectiveClasses = math.min(numClasses, dim2 - 4);
      numBoxes = dim1;
    } else {
      return const <DetectedClass>[];
    }

    final classOffset = hasObjectness ? 5 : 4;

    if (isTransposed) {
      for (var box = 0; box < numBoxes; box++) {
        final objConf = hasObjectness ? readValue(4 * numBoxes + box) : 1.0;
        if (hasObjectness && (objConf.isNaN || !objConf.isFinite || objConf <= 0.0)) {
          continue;
        }

        var bestScore = -1.0;
        var bestClass = -1;
        for (var c = 0; c < effectiveClasses; c++) {
          final clsProb = readValue((classOffset + c) * numBoxes + box);
          final score = hasObjectness ? (objConf * clsProb) : clsProb;
          if (score > bestScore) {
            bestScore = score;
            bestClass = c;
          }
        }

        if (bestClass >= 0 &&
            bestScore.isFinite &&
            bestScore >= classThresholds[bestClass]) {
          rawCandidates.add(
            _RawBoxCandidate(
              classIndex: bestClass,
              confidence: bestScore.clamp(0.0, 1.0),
              xc: readValue(box),
              yc: readValue(numBoxes + box),
              w: readValue(2 * numBoxes + box),
              h: readValue(3 * numBoxes + box),
            ),
          );
        }
      }
    } else {
      for (var box = 0; box < numBoxes; box++) {
        final rowOffset = box * dim2;
        final objConf = hasObjectness ? readValue(rowOffset + 4) : 1.0;
        if (hasObjectness && (objConf.isNaN || !objConf.isFinite || objConf <= 0.0)) {
          continue;
        }

        var bestScore = -1.0;
        var bestClass = -1;
        for (var c = 0; c < effectiveClasses; c++) {
          final clsProb = readValue(rowOffset + classOffset + c);
          final score = hasObjectness ? (objConf * clsProb) : clsProb;
          if (score > bestScore) {
            bestScore = score;
            bestClass = c;
          }
        }

        if (bestClass >= 0 &&
            bestScore.isFinite &&
            bestScore >= classThresholds[bestClass]) {
          rawCandidates.add(
            _RawBoxCandidate(
              classIndex: bestClass,
              confidence: bestScore.clamp(0.0, 1.0),
              xc: readValue(rowOffset),
              yc: readValue(rowOffset + 1),
              w: readValue(rowOffset + 2),
              h: readValue(rowOffset + 3),
            ),
          );
        }
      }
    }

    if (rawCandidates.isEmpty) {
      return const <DetectedClass>[];
    }

    // Detect coordinate scale globally across all surviving candidates.
    final isPixelSpace = rawCandidates.any(
      (c) =>
          c.xc.abs() > 2.0 ||
          c.yc.abs() > 2.0 ||
          c.w.abs() > 2.0 ||
          c.h.abs() > 2.0,
    );

    final filtered = <_FilteredDetection>[];
    for (final cand in rawCandidates) {
      final rect = _unprojectLetterboxRect(
        cand.xc,
        cand.yc,
        cand.w,
        cand.h,
        geometry,
        isPixelSpace: isPixelSpace,
      );
      if (rect == null) continue;

      final areaRatio = rect.width * rect.height;
      if (areaRatio < minBoxAreaRatio || areaRatio > maxBoxAreaRatio) {
        continue;
      }

      filtered.add(
        _FilteredDetection(
          classIndex: cand.classIndex,
          confidence: cand.confidence,
          box: rect,
          areaRatio: areaRatio,
        ),
      );
    }

    if (filtered.isEmpty) {
      return const <DetectedClass>[];
    }

    // Step 1: Same-class NMS (iou > nmsIouThreshold).
    filtered.sort((a, b) => b.confidence.compareTo(a.confidence));
    final keptByClass = <int, List<_FilteredDetection>>{};
    final sameClassSurvivors = <_FilteredDetection>[];

    for (final cand in filtered) {
      final list =
          keptByClass.putIfAbsent(cand.classIndex, () => <_FilteredDetection>[]);
      final overlapsSameClass = list.any(
        (existing) => computeIoU(existing.box, cand.box) > nmsIouThreshold,
      );
      if (!overlapsSameClass) {
        list.add(cand);
        sameClassSurvivors.add(cand);
      }
    }

    // Step 2: Cross-class extreme-overlap suppression (iou > crossClassIouThreshold).
    sameClassSurvivors.sort((a, b) => b.confidence.compareTo(a.confidence));
    final finalKept = <_FilteredDetection>[];
    for (final cand in sameClassSurvivors) {
      final extremeOverlap = finalKept.any(
        (existing) =>
            existing.classIndex != cand.classIndex &&
            computeIoU(existing.box, cand.box) > crossClassIouThreshold,
      );
      if (!extremeOverlap) {
        finalKept.add(cand);
      }
    }

    return List<DetectedClass>.unmodifiable(
      finalKept.map(
        (d) => DetectedClass(
          label: labels[d.classIndex],
          confidence: d.confidence,
          normalizedBox: d.box,
          classIndex: d.classIndex,
          areaRatio: d.areaRatio,
          isConfirmed: false,
        ),
      ),
    );
  }

  static Rect? _unprojectLetterboxRect(
    double xcRaw,
    double ycRaw,
    double wRaw,
    double hRaw,
    LetterboxGeometry geo, {
    required bool isPixelSpace,
  }) {
    if (xcRaw.isNaN || ycRaw.isNaN || wRaw.isNaN || hRaw.isNaN) return null;
    if (wRaw <= 0.0 || hRaw <= 0.0) return null;

    final xcLb = isPixelSpace ? (xcRaw / geo.dstW) : xcRaw;
    final ycLb = isPixelSpace ? (ycRaw / geo.dstH) : ycRaw;
    final wLb = isPixelSpace ? (wRaw / geo.dstW) : wRaw;
    final hLb = isPixelSpace ? (hRaw / geo.dstH) : hRaw;

    final padXNorm = geo.padX / geo.dstW;
    final padYNorm = geo.padY / geo.dstH;
    final contentWNorm = math.max(1e-6, geo.newW / geo.dstW);
    final contentHNorm = math.max(1e-6, geo.newH / geo.dstH);

    final xc = (xcLb - padXNorm) / contentWNorm;
    final yc = (ycLb - padYNorm) / contentHNorm;
    final w = wLb / contentWNorm;
    final h = hLb / contentHNorm;

    final left = (xc - w / 2.0).clamp(0.0, 1.0);
    final top = (yc - h / 2.0).clamp(0.0, 1.0);
    final right = (xc + w / 2.0).clamp(0.0, 1.0);
    final bottom = (yc + h / 2.0).clamp(0.0, 1.0);

    if (right <= left || bottom <= top) return null;
    return Rect.fromLTRB(left, top, right, bottom);
  }

  @visibleForTesting
  static double computeIoU(Rect a, Rect b) {
    final interLeft = math.max(a.left, b.left);
    final interTop = math.max(a.top, b.top);
    final interRight = math.min(a.right, b.right);
    final interBottom = math.min(a.bottom, b.bottom);

    final interW = math.max(0.0, interRight - interLeft);
    final interH = math.max(0.0, interBottom - interTop);
    final interArea = interW * interH;
    if (interArea <= 0.0) return 0.0;

    final unionArea = (a.width * a.height) + (b.width * b.height) - interArea;
    return unionArea > 0.0 ? interArea / unionArea : 0.0;
  }

  Future<void> _closeNativeHandles() async {
    final isolateInterp = _isolateInterpreter;
    _isolateInterpreter = null;
    if (isolateInterp != null) {
      try {
        await isolateInterp.close();
      } catch (_) {}
    }

    final interp = _interpreter;
    _interpreter = null;
    if (interp != null) {
      try {
        interp.close();
      } catch (_) {}
    }
  }

  void dispose() {
    _isDisposed = true;
    _isInitialized = false;
    _stabilizer.reset();

    if (_isInferring) {
      _disposePending = true;
      return;
    }

    _closeNativeHandles();
  }
}
