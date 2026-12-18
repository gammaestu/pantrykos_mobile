import 'dart:math' as math;
import 'dart:typed_data';

/// Luma estimation summary from sampled YUV420/BGRA camera pixels.
class LumaStats {
  const LumaStats({
    required this.meanLuma,
    required this.pLow,
    required this.pHigh,
  });

  /// Average perceptual brightness in `[0.0, 255.0]`.
  final double meanLuma;

  /// 2nd-percentile shadow anchor in `[0, 255]`.
  final int pLow;

  /// 98th-percentile highlight anchor in `[0, 255]`.
  final int pHigh;
}

/// Pre-computed 256-entry lookup tables for adaptive gamma & contrast stretch.
class LowLightLut {
  const LowLightLut({
    required this.meanLuma,
    required this.isEnhanced,
    required this.gamma,
    required this.floatLut,
    required this.uint8Lut,
  });

  final double meanLuma;
  final bool isEnhanced;
  final double gamma;

  /// Normalized `[0.0, 1.0]` LUT for `float32` TFLite input tensors.
  final Float32List floatLut;

  /// Integer `[0, 255]` LUT for `uint8` / quantized TFLite input tensors.
  final Uint8List uint8Lut;
}

/// High-speed real-time low-light analyzer and 256-entry LUT enhancer.
///
/// Designed to run inside a background Dart isolate on raw `CameraImage` planes
/// with < 2 ms overhead on mobile CPUs.
class LowLightEngine {
  LowLightEngine._();

  /// Frames with mean Y luma strictly below this threshold trigger enhancement.
  static const double lowLightLumaThreshold = 85.0;

  /// Target perceptual brightness after adaptive gamma lift.
  static const double targetLuma = 125.0;

  static const double minGamma = 0.42;
  static const double maxGamma = 0.88;

  static final Float32List _identityFloatLut = Float32List.fromList(
    List<double>.generate(256, (i) => i / 255.0, growable: false),
  );

  static final Uint8List _identityUint8Lut = Uint8List.fromList(
    List<int>.generate(256, (i) => i, growable: false),
  );

  /// Fast sub-sampled Y-plane luma + percentile estimator for Android YUV420.
  static LumaStats analyzeYuv420Luma(
    Uint8List yPlane,
    int width,
    int height,
    int rowStride, {
    int pixelStride = 1,
    int step = 6,
  }) {
    if (yPlane.isEmpty || width <= 0 || height <= 0 || rowStride <= 0) {
      return const LumaStats(meanLuma: 128.0, pLow: 0, pHigh: 255);
    }

    final safeStep = math.max(1, step);
    final safePixelStride = math.max(1, pixelStride);
    final histogram = Int32List(256);
    var sum = 0;
    var count = 0;

    for (var y = 0; y < height; y += safeStep) {
      final rowOffset = y * rowStride;
      if (rowOffset >= yPlane.length) break;

      for (var x = 0; x < width; x += safeStep) {
        final idx = rowOffset + x * safePixelStride;
        if (idx >= yPlane.length) break;
        final lum = yPlane[idx];
        histogram[lum]++;
        sum += lum;
        count++;
      }
    }

    return _summarizeHistogram(histogram, sum, count);
  }

  /// Fast sub-sampled BT.601 luma + percentile estimator for iOS BGRA8888.
  static LumaStats analyzeBgraLuma(
    Uint8List bgraPlane,
    int width,
    int height,
    int rowStride, {
    int step = 6,
  }) {
    if (bgraPlane.isEmpty || width <= 0 || height <= 0 || rowStride <= 0) {
      return const LumaStats(meanLuma: 128.0, pLow: 0, pHigh: 255);
    }

    final safeStep = math.max(1, step);
    final histogram = Int32List(256);
    var sum = 0;
    var count = 0;

    for (var y = 0; y < height; y += safeStep) {
      final rowOffset = y * rowStride;
      if (rowOffset >= bgraPlane.length) break;

      for (var x = 0; x < width; x += safeStep) {
        final idx = rowOffset + x * 4;
        if (idx + 2 >= bgraPlane.length) break;
        final b = bgraPlane[idx];
        final g = bgraPlane[idx + 1];
        final r = bgraPlane[idx + 2];
        final lum = ((77 * r + 150 * g + 29 * b) >> 8).clamp(0, 255);
        histogram[lum]++;
        sum += lum;
        count++;
      }
    }

    return _summarizeHistogram(histogram, sum, count);
  }

  static LumaStats _summarizeHistogram(Int32List histogram, int sum, int count) {
    if (count == 0) {
      return const LumaStats(meanLuma: 128.0, pLow: 0, pHigh: 255);
    }

    final mean = sum / count;
    final lowTarget = (count * 0.02).ceil();
    final highTarget = (count * 0.98).ceil();

    var cumulative = 0;
    var pLow = 0;
    var pHigh = 255;
    var foundLow = false;

    for (var i = 0; i < 256; i++) {
      cumulative += histogram[i];
      if (!foundLow && cumulative >= lowTarget) {
        pLow = i;
        foundLow = true;
      }
      if (cumulative >= highTarget) {
        pHigh = i;
        break;
      }
    }

    return LumaStats(meanLuma: mean, pLow: pLow, pHigh: pHigh);
  }

  /// Builds a 256-entry LUT combining safe contrast stretching and adaptive gamma.
  ///
  /// When `meanLuma >= lowLightThreshold`, returns cached identity LUTs with
  /// zero allocation and zero math overhead.
  static LowLightLut buildLut({
    required double meanLuma,
    int pLow = 0,
    int pHigh = 255,
    double lowLightThreshold = lowLightLumaThreshold,
  }) {
    if (meanLuma >= lowLightThreshold) {
      return LowLightLut(
        meanLuma: meanLuma,
        isEnhanced: false,
        gamma: 1.0,
        floatLut: _identityFloatLut,
        uint8Lut: _identityUint8Lut,
      );
    }

    final safeLuma = math.max(meanLuma, 10.0);
    final rawGamma =
        math.log(targetLuma / 255.0) / math.log(safeLuma / 255.0);
    final gamma = rawGamma.clamp(minGamma, maxGamma).toDouble();

    final blackPt = pLow.clamp(0, 40);
    final whitePt = pHigh.clamp(math.max(blackPt + 64, 140), 255);
    final span = (whitePt - blackPt).toDouble();

    final floatLut = Float32List(256);
    final uint8Lut = Uint8List(256);

    for (var i = 0; i < 256; i++) {
      final orig = i / 255.0;
      final norm = ((i - blackPt) / span).clamp(0.0, 1.0);
      // Blend 70% stretched + 30% original to lift shadows without clipping bright edges.
      final val = (norm * 0.70 + orig * 0.30).clamp(0.0, 1.0);
      final enhanced = math.pow(val, gamma).toDouble().clamp(0.0, 1.0);
      floatLut[i] = enhanced;
      uint8Lut[i] = (enhanced * 255.0).round().clamp(0, 255);
    }

    return LowLightLut(
      meanLuma: meanLuma,
      isEnhanced: true,
      gamma: gamma,
      floatLut: floatLut,
      uint8Lut: uint8Lut,
    );
  }
}
