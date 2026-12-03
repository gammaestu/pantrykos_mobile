import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:tflite_flutter/tflite_flutter.dart';

import 'recipe_matcher.dart';

/// Single ingredient class detected by local TFLite inference or mock mode.
class DetectedClass {
  const DetectedClass({
    required this.label,
    required this.confidence,
    this.normalizedBox,
  });

  /// Normalized lowercase class name matching `assets/ml/labels.txt` and `recipes.json`.
  final String label;

  /// Detection confidence normalized within `[0.0, 1.0]`.
  final double confidence;

  /// Upright portrait bounding box normalized in `[0.0, 1.0]` coordinates.
  final Rect? normalizedBox;

  String get displayName => RecipeMatcher.formatDisplayName(label);

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is DetectedClass &&
        other.label == label &&
        (other.confidence * 100).round() == (confidence * 100).round();
  }

  @override
  int get hashCode => Object.hash(label, (confidence * 100).round());
}

/// Lightweight isolate payload holding copied camera plane bytes and metadata.
class _FramePreprocessArgs {
  const _FramePreprocessArgs({
    required this.planesBytes,
    required this.rowStrides,
    required this.pixelStrides,
    required this.srcWidth,
    required this.srcHeight,
    required this.isBgra,
    required this.sensorOrientation,
    required this.targetWidth,
    required this.targetHeight,
    required this.asFloat,
  });

  final List<Uint8List> planesBytes;
  final List<int> rowStrides;
  final List<int> pixelStrides;
  final int srcWidth;
  final int srcHeight;
  final bool isBgra;
  final int sensorOrientation;
  final int targetWidth;
  final int targetHeight;
  final bool asFloat;
}

class _LetterboxGeometry {
  const _LetterboxGeometry({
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

  static _LetterboxGeometry compute({
    required int srcW,
    required int srcH,
    required int sensorOrientation,
    required int dstW,
    required int dstH,
  }) {
    final orientation = sensorOrientation % 360;
    final rotated = orientation == 90 || orientation == 270;
    final rotW = rotated ? srcH : srcW;
    final rotH = rotated ? srcW : srcH;

    final scale = math.min(dstW / rotW, dstH / rotH);
    final newW = math.max(1, (rotW * scale).round());
    final newH = math.max(1, (rotH * scale).round());
    final padX = (dstW - newW) ~/ 2;
    final padY = (dstH - newH) ~/ 2;

    return _LetterboxGeometry(
      newW: newW,
      newH: newH,
      padX: padX,
      padY: padY,
      dstW: dstW,
      dstH: dstH,
    );
  }
}

/// Runs camera frame rotation + Ultralytics Letterbox (`114/255` padding) +
/// YUV/BGRA -> RGB conversion inside a background Dart isolate.
Uint8List _preprocessFrameInIsolate(_FramePreprocessArgs args) {
  final dstW = args.targetWidth;
  final dstH = args.targetHeight;
  final srcW = args.srcWidth;
  final srcH = args.srcHeight;
  final totalPixels = dstW * dstH;

  final Float32List? floatBuf = args.asFloat ? Float32List(totalPixels * 3) : null;
  final Uint8List uintBuf =
      args.asFloat ? floatBuf!.buffer.asUint8List() : Uint8List(totalPixels * 3);

  final orientation = args.sensorOrientation % 360;
  final rotated = orientation == 90 || orientation == 270;
  final rotW = rotated ? srcH : srcW;
  final rotH = rotated ? srcW : srcH;

  final geo = _LetterboxGeometry.compute(
    srcW: srcW,
    srcH: srcH,
    sensorOrientation: orientation,
    dstW: dstW,
    dstH: dstH,
  );
  final padEndX = geo.padX + geo.newW;
  final padEndY = geo.padY + geo.newH;
  const double padGrayFloat = 114.0 / 255.0;
  const int padGrayInt = 114;

  final yPlane = args.planesBytes[0];
  final yRowStride = args.rowStrides[0];
  final hasChroma = !args.isBgra && args.planesBytes.length >= 3;
  final uPlane = hasChroma ? args.planesBytes[1] : null;
  final vPlane = hasChroma ? args.planesBytes[2] : null;
  final uRowStride = hasChroma ? args.rowStrides[1] : 0;
  final vRowStride = hasChroma ? args.rowStrides[2] : 0;
  final uPixelStride = hasChroma ? args.pixelStrides[1] : 1;
  final vPixelStride = hasChroma ? args.pixelStrides[2] : 1;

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
          uintBuf[outIdx] = padGrayInt;
          uintBuf[outIdx + 1] = padGrayInt;
          uintBuf[outIdx + 2] = padGrayInt;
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
        final yIndex = safeY * yRowStride + safeX;
        final yVal = yIndex < yPlane.length ? yPlane[yIndex] : 0;

        if (!hasChroma) {
          r = yVal;
          g = yVal;
          b = yVal;
        } else {
          final uvRow = safeY >> 1;
          final uvCol = safeX >> 1;
          final uIndex = uvRow * uRowStride + uvCol * uPixelStride;
          final vIndex = uvRow * vRowStride + uvCol * vPixelStride;
          final uVal = uIndex < uPlane!.length ? uPlane[uIndex] : 128;
          final vVal = vIndex < vPlane!.length ? vPlane[vIndex] : 128;

          final uDiff = uVal - 128;
          final vDiff = vVal - 128;
          r = (yVal + (1.370705 * vDiff)).round().clamp(0, 255);
          g = (yVal - (0.337633 * uDiff) - (0.698001 * vDiff))
              .round()
              .clamp(0, 255);
          b = (yVal + (1.732446 * uDiff)).round().clamp(0, 255);
        }
      }

      if (floatBuf != null) {
        floatBuf[outIdx] = r / 255.0;
        floatBuf[outIdx + 1] = g / 255.0;
        floatBuf[outIdx + 2] = b / 255.0;
      } else {
        uintBuf[outIdx] = r;
        uintBuf[outIdx + 1] = g;
        uintBuf[outIdx + 2] = b;
      }
      outIdx += 3;
    }
  }

  return uintBuf;
}

class _RawDetection {
  const _RawDetection({
    required this.classIndex,
    required this.confidence,
    required this.box,
  });

  final int classIndex;
  final double confidence;
  final Rect box;
}

/// On-device TFLite ingredient detector reading `assets/ml/best.tflite` and
/// `assets/ml/labels.txt`, running letterboxed preprocessing + inference off
/// the UI thread with per-class NMS and 3-frame temporal smoothing.
class TfliteDetectorService {
  TfliteDetectorService({
    this.confidenceThreshold = 0.28,
    this.instantConfirmThreshold = 0.55,
    this.smoothedConfirmThreshold = 0.30,
    this.nmsIouThreshold = 0.45,
    AssetBundle? assetBundle,
  }) : _assetBundle = assetBundle ?? rootBundle;

  static const String modelAssetPath = 'assets/ml/best.tflite';
  static const String labelsAssetPath = 'assets/ml/labels.txt';
  static const int _historyWindow = 3;

  static const List<String> _fallbackLabels = <String>[
    'kangkung',
    'sawi',
    'kubis',
    'wortel',
    'buncis',
    'tauge',
    'bayam',
    'tomat',
    'bawang_putih',
    'bawang_merah',
    'cabai',
    'garam',
    'kecap_manis',
    'saus_tiram',
    'saus_sambal',
    'mie_instan',
    'sosis',
    'telur',
    'tempe',
    'tahu',
    'sarden_kaleng',
    'kornet_kaleng',
    'tuna_kaleng',
    'jagung_kaleng',
    'jamur_kaleng',
  ];

  final double confidenceThreshold;
  final double instantConfirmThreshold;
  final double smoothedConfirmThreshold;
  final double nmsIouThreshold;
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

  final List<Map<String, DetectedClass>> _recentFrames =
      <Map<String, DetectedClass>>[];

  List<String> _labels = const <String>[];
  bool _isInitialized = false;
  bool _isMockMode = false;

  bool get isInitialized => _isInitialized;
  bool get isMockMode => _isMockMode;
  List<String> get labels => _labels;

  /// Clears temporal smoothing history (e.g. when pausing or resetting scan).
  void resetTemporalHistory() {
    _recentFrames.clear();
  }

  /// Loads `assets/ml/labels.txt` and `assets/ml/best.tflite`.
  /// Falls back to `isMockMode = true` cleanly if `best.tflite` is absent.
  Future<void> initialize() async {
    if (_isInitialized) return;

    await _loadLabels();

    try {
      final options = InterpreterOptions()..threads = 2;
      final interpreter = await Interpreter.fromAsset(
        modelAssetPath,
        options: options,
      );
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
      } else {
        _reusableFloatOutput = Float32List(totalOutputElements);
      }

      _isolateInterpreter = await IsolateInterpreter.create(
        address: interpreter.address,
      );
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
      await _isolateInterpreter?.close();
      _isolateInterpreter = null;
      _interpreter?.close();
      _interpreter = null;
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

  /// Runs letterboxed camera preprocessing and TFLite inference asynchronously
  /// off the main UI thread, followed by NMS and 3-frame temporal smoothing.
  Future<List<DetectedClass>> detectFromCameraImageAsync(
    CameraImage image, {
    int sensorOrientation = 90,
  }) async {
    final interpreter = _interpreter;
    if (_isMockMode ||
        interpreter == null ||
        _labels.isEmpty ||
        _inputShape.length < 4 ||
        image.planes.isEmpty) {
      return const <DetectedClass>[];
    }

    final isBgra = image.format.group == ImageFormatGroup.bgra8888;
    final isYuv = image.format.group == ImageFormatGroup.yuv420;
    if (!isBgra && !isYuv) {
      return const <DetectedClass>[];
    }

    final planesBytes = <Uint8List>[
      for (final plane in image.planes) Uint8List.fromList(plane.bytes),
    ];
    final rowStrides = <int>[
      for (final plane in image.planes) plane.bytesPerRow,
    ];
    final pixelStrides = <int>[
      for (final plane in image.planes) plane.bytesPerPixel ?? 1,
    ];

    final targetHeight = _inputShape[1];
    final targetWidth = _inputShape[2];
    if (targetHeight <= 0 || targetWidth <= 0) {
      return const <DetectedClass>[];
    }

    final geometry = _LetterboxGeometry.compute(
      srcW: image.width,
      srcH: image.height,
      sensorOrientation: sensorOrientation,
      dstW: targetWidth,
      dstH: targetHeight,
    );

    final inputBytes = await compute(
      _preprocessFrameInIsolate,
      _FramePreprocessArgs(
        planesBytes: planesBytes,
        rowStrides: rowStrides,
        pixelStrides: pixelStrides,
        srcWidth: image.width,
        srcHeight: image.height,
        isBgra: isBgra,
        sensorOrientation: sensorOrientation,
        targetWidth: targetWidth,
        targetHeight: targetHeight,
        asFloat: _inputType != TensorType.uint8,
      ),
    );

    final Object outputTarget;
    if (_outputType == TensorType.uint8) {
      _reusableUintOutput ??= Uint8List(
        _outputShape.fold<int>(1, (a, b) => a * b),
      );
      outputTarget = _reusableUintOutput!.buffer;
    } else {
      _reusableFloatOutput ??= Float32List(
        _outputShape.fold<int>(1, (a, b) => a * b),
      );
      outputTarget = _reusableFloatOutput!.buffer;
    }

    final isolateInterpreter = _isolateInterpreter;
    if (isolateInterpreter != null) {
      await isolateInterpreter.run(inputBytes, outputTarget);
    } else {
      interpreter.run(inputBytes, outputTarget);
    }

    final frameDetections = _parseFlatDetectionsWithNms(geometry);
    return _applyTemporalSmoothing(frameDetections);
  }

  double _readOutputValue(int index) {
    if (_outputType == TensorType.uint8) {
      final raw = _reusableUintOutput![index];
      final scale = _outputScale == 0.0 ? 1.0 : _outputScale;
      return (raw - _outputZeroPoint) * scale;
    }
    return _reusableFloatOutput![index];
  }

  Rect _unprojectLetterboxRect(
    double xcRaw,
    double ycRaw,
    double wRaw,
    double hRaw,
    _LetterboxGeometry geo,
  ) {
    final isPixelSpace =
        xcRaw > 2.0 || ycRaw > 2.0 || wRaw > 2.0 || hRaw > 2.0;

    final xcLb = isPixelSpace ? (xcRaw / geo.dstW) : xcRaw;
    final ycLb = isPixelSpace ? (ycRaw / geo.dstH) : ycRaw;
    final wLb = isPixelSpace ? (wRaw / geo.dstW) : wRaw;
    final hLb = isPixelSpace ? (hRaw / geo.dstH) : hRaw;

    final padXNorm = geo.padX / geo.dstW;
    final padYNorm = geo.padY / geo.dstH;
    final contentWNorm = geo.newW / geo.dstW;
    final contentHNorm = geo.newH / geo.dstH;

    final xc = ((xcLb - padXNorm) / contentWNorm).clamp(0.0, 1.0);
    final yc = ((ycLb - padYNorm) / contentHNorm).clamp(0.0, 1.0);
    final w = (wLb / contentWNorm).clamp(0.0, 1.0);
    final h = (hLb / contentHNorm).clamp(0.0, 1.0);

    final left = (xc - w / 2.0).clamp(0.0, 1.0);
    final top = (yc - h / 2.0).clamp(0.0, 1.0);
    final right = (xc + w / 2.0).clamp(0.0, 1.0);
    final bottom = (yc + h / 2.0).clamp(0.0, 1.0);

    return Rect.fromLTRB(left, top, right, bottom);
  }

  static double _computeIoU(Rect a, Rect b) {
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

  List<DetectedClass> _parseFlatDetectionsWithNms(_LetterboxGeometry geo) {
    final numClasses = _labels.length;
    final rawCandidates = <_RawDetection>[];

    if (_outputShape.length == 2 && _outputShape[1] >= numClasses) {
      // Image classification output: [1, numClasses]
      final results = <DetectedClass>[];
      for (var c = 0; c < numClasses; c++) {
        final score = _readOutputValue(c);
        if (!score.isNaN && score >= confidenceThreshold) {
          results.add(
            DetectedClass(
              label: _labels[c],
              confidence: score.clamp(0.0, 1.0),
            ),
          );
        }
      }
      results.sort((a, b) => b.confidence.compareTo(a.confidence));
      return results;
    }

    if (_outputShape.length == 3) {
      final dim1 = _outputShape[1];
      final dim2 = _outputShape[2];

      if (dim1 == 4 + numClasses) {
        // YOLOv8/v11 transposed: [1, 4 + numClasses, numBoxes]
        for (var box = 0; box < dim2; box++) {
          var bestScore = 0.0;
          var bestClass = -1;
          for (var c = 0; c < numClasses; c++) {
            final score = _readOutputValue((4 + c) * dim2 + box);
            if (score > bestScore) {
              bestScore = score;
              bestClass = c;
            }
          }
          if (bestClass >= 0 &&
              !bestScore.isNaN &&
              bestScore >= confidenceThreshold) {
            final rect = _unprojectLetterboxRect(
              _readOutputValue(box),
              _readOutputValue(dim2 + box),
              _readOutputValue(2 * dim2 + box),
              _readOutputValue(3 * dim2 + box),
              geo,
            );
            rawCandidates.add(
              _RawDetection(
                classIndex: bestClass,
                confidence: bestScore.clamp(0.0, 1.0),
                box: rect,
              ),
            );
          }
        }
      } else if (dim2 == 4 + numClasses) {
        // YOLOv8/v11 standard: [1, numBoxes, 4 + numClasses]
        for (var box = 0; box < dim1; box++) {
          final rowOffset = box * dim2;
          var bestScore = 0.0;
          var bestClass = -1;
          for (var c = 0; c < numClasses; c++) {
            final score = _readOutputValue(rowOffset + 4 + c);
            if (score > bestScore) {
              bestScore = score;
              bestClass = c;
            }
          }
          if (bestClass >= 0 &&
              !bestScore.isNaN &&
              bestScore >= confidenceThreshold) {
            final rect = _unprojectLetterboxRect(
              _readOutputValue(rowOffset),
              _readOutputValue(rowOffset + 1),
              _readOutputValue(rowOffset + 2),
              _readOutputValue(rowOffset + 3),
              geo,
            );
            rawCandidates.add(
              _RawDetection(
                classIndex: bestClass,
                confidence: bestScore.clamp(0.0, 1.0),
                box: rect,
              ),
            );
          }
        }
      } else if (dim2 == 5 + numClasses) {
        // YOLOv5 standard: [1, numBoxes, 5 + numClasses]
        for (var box = 0; box < dim1; box++) {
          final rowOffset = box * dim2;
          final objConf = _readOutputValue(rowOffset + 4);
          if (objConf.isNaN || objConf < confidenceThreshold) continue;
          var bestClassScore = 0.0;
          var bestClass = -1;
          for (var c = 0; c < numClasses; c++) {
            final classProb = _readOutputValue(rowOffset + 5 + c);
            if (classProb > bestClassScore) {
              bestClassScore = classProb;
              bestClass = c;
            }
          }
          final finalScore = math.min(1.0, objConf * bestClassScore);
          if (bestClass >= 0 && finalScore >= confidenceThreshold) {
            final rect = _unprojectLetterboxRect(
              _readOutputValue(rowOffset),
              _readOutputValue(rowOffset + 1),
              _readOutputValue(rowOffset + 2),
              _readOutputValue(rowOffset + 3),
              geo,
            );
            rawCandidates.add(
              _RawDetection(
                classIndex: bestClass,
                confidence: finalScore,
                box: rect,
              ),
            );
          }
        }
      }
    }

    if (rawCandidates.isEmpty) {
      return const <DetectedClass>[];
    }

    // Per-class greedy NMS, keeping the highest-confidence box per class.
    rawCandidates.sort((a, b) => b.confidence.compareTo(a.confidence));
    final keptByClass = <int, List<_RawDetection>>{};

    for (final cand in rawCandidates) {
      final list = keptByClass.putIfAbsent(cand.classIndex, () => <_RawDetection>[]);
      final overlaps = list.any(
        (existing) => _computeIoU(existing.box, cand.box) > nmsIouThreshold,
      );
      if (!overlaps) {
        list.add(cand);
      }
    }

    final bestPerLabel = <DetectedClass>[];
    for (final entry in keptByClass.entries) {
      final best = entry.value.first; // Already sorted descending by confidence
      bestPerLabel.add(
        DetectedClass(
          label: _labels[entry.key],
          confidence: best.confidence,
          normalizedBox: best.box,
        ),
      );
    }
    bestPerLabel.sort((a, b) => b.confidence.compareTo(a.confidence));
    return bestPerLabel;
  }

  List<DetectedClass> _applyTemporalSmoothing(
    List<DetectedClass> currentDetections,
  ) {
    final currentMap = <String, DetectedClass>{
      for (final det in currentDetections) det.label: det,
    };

    _recentFrames.add(currentMap);
    if (_recentFrames.length > _historyWindow) {
      _recentFrames.removeAt(0);
    }

    final allLabels = <String>{};
    for (final frame in _recentFrames) {
      allLabels.addAll(frame.keys);
    }

    final confirmed = <DetectedClass>[];
    for (final label in allLabels) {
      final current = currentMap[label];
      if (current != null && current.confidence >= instantConfirmThreshold) {
        confirmed.add(current);
        continue;
      }

      var count = 0;
      var confSum = 0.0;
      Rect? latestBox;
      for (final frame in _recentFrames) {
        final hit = frame[label];
        if (hit != null) {
          count++;
          confSum += hit.confidence;
          latestBox = hit.normalizedBox ?? latestBox;
        }
      }

      final avgConf = count > 0 ? (confSum / count) : 0.0;
      if (count >= 2 && avgConf >= smoothedConfirmThreshold) {
        confirmed.add(
          DetectedClass(
            label: label,
            confidence: current?.confidence ?? avgConf,
            normalizedBox: current?.normalizedBox ?? latestBox,
          ),
        );
      }
    }

    confirmed.sort((a, b) => b.confidence.compareTo(a.confidence));
    return List<DetectedClass>.unmodifiable(confirmed);
  }

  void dispose() {
    _recentFrames.clear();
    _isolateInterpreter?.close();
    _isolateInterpreter = null;
    _interpreter?.close();
    _interpreter = null;
    _isInitialized = false;
  }
}
