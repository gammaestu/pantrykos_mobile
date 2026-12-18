import 'dart:ui';

import 'recipe_matcher.dart';

/// Single ingredient class detected by local TFLite inference or mock mode.
class DetectedClass {
  const DetectedClass({
    required this.label,
    required this.confidence,
    this.normalizedBox,
    this.classIndex = -1,
    this.areaRatio = 0.0,
    this.isConfirmed = true,
  });

  /// Normalized lowercase class name matching `assets/ml/labels.txt` and `recipes.json`.
  final String label;

  /// Detection confidence normalized within `[0.0, 1.0]`.
  final double confidence;

  /// Upright portrait bounding box normalized in `[0.0, 1.0]` coordinates.
  final Rect? normalizedBox;

  /// Zero-based index from `assets/ml/labels.txt` (`-1` in mock mode).
  final int classIndex;

  /// Bounding box area fraction relative to the full upright frame `[0.0, 1.0]`.
  final double areaRatio;

  /// Whether this detection has passed temporal voting confirmation.
  final bool isConfirmed;

  String get displayName => RecipeMatcher.formatDisplayName(label);

  DetectedClass copyWith({
    String? label,
    double? confidence,
    Rect? normalizedBox,
    int? classIndex,
    double? areaRatio,
    bool? isConfirmed,
  }) {
    return DetectedClass(
      label: label ?? this.label,
      confidence: confidence ?? this.confidence,
      normalizedBox: normalizedBox ?? this.normalizedBox,
      classIndex: classIndex ?? this.classIndex,
      areaRatio: areaRatio ?? this.areaRatio,
      isConfirmed: isConfirmed ?? this.isConfirmed,
    );
  }

  static int? _quantizeBox(Rect? box) {
    if (box == null) return null;
    return Object.hash(
      (box.left * 1000).round(),
      (box.top * 1000).round(),
      (box.right * 1000).round(),
      (box.bottom * 1000).round(),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is DetectedClass &&
        other.label == label &&
        (other.confidence * 100).round() == (confidence * 100).round() &&
        other.isConfirmed == isConfirmed &&
        _quantizeBox(other.normalizedBox) == _quantizeBox(normalizedBox);
  }

  @override
  int get hashCode => Object.hash(
        label,
        (confidence * 100).round(),
        isConfirmed,
        _quantizeBox(normalizedBox),
      );
}

class _StabilizedEntry {
  const _StabilizedEntry({
    required this.latest,
    required this.lastSeenAt,
  });

  final DetectedClass latest;
  final DateTime lastSeenAt;
}

/// Sliding-window frame voting buffer with exit cooldown to eliminate
/// single-frame false positives and UI chip flickering.
///
/// An ingredient is confirmed only when seen in at least [minHitsToConfirm]
/// of the last [windowSize] frames, and remains active for [cooldownDuration]
/// after its last sighting before leaving the confirmed list.
class DetectionStabilizer {
  DetectionStabilizer({
    this.windowSize = 5,
    this.minHitsToConfirm = 3,
    this.cooldownDuration = const Duration(milliseconds: 1500),
  });

  final int windowSize;
  final int minHitsToConfirm;
  final Duration cooldownDuration;

  final List<Map<String, DetectedClass>> _frameHistory =
      <Map<String, DetectedClass>>[];
  final Map<String, _StabilizedEntry> _activeEntries =
      <String, _StabilizedEntry>{};

  Set<String> get confirmedLabels => Set<String>.unmodifiable(_activeEntries.keys);

  List<DetectedClass> get activeDetections {
    final list = _activeEntries.values
        .map((e) => e.latest)
        .toList(growable: false)
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    return List<DetectedClass>.unmodifiable(list);
  }

  /// Records detections from the latest frame and returns stabilized ingredients.
  List<DetectedClass> update(
    List<DetectedClass> frameDetections, {
    DateTime? now,
  }) {
    final timestamp = now ?? DateTime.now();

    final currentMap = <String, DetectedClass>{};
    for (final det in frameDetections) {
      final existing = currentMap[det.label];
      if (existing == null || det.confidence > existing.confidence) {
        currentMap[det.label] = det;
      }
    }

    _frameHistory.add(currentMap);
    while (_frameHistory.length > windowSize) {
      _frameHistory.removeAt(0);
    }

    final candidateLabels = <String>{};
    for (final frame in _frameHistory) {
      candidateLabels.addAll(frame.keys);
    }

    for (final label in candidateLabels) {
      var hits = 0;
      var confSum = 0.0;
      Rect? latestBox;
      var latestClassIndex = -1;
      var latestAreaRatio = 0.0;

      for (final frame in _frameHistory) {
        final hit = frame[label];
        if (hit != null) {
          hits++;
          confSum += hit.confidence;
          latestBox = hit.normalizedBox ?? latestBox;
          if (hit.classIndex >= 0) latestClassIndex = hit.classIndex;
          if (hit.areaRatio > 0) latestAreaRatio = hit.areaRatio;
        }
      }

      final current = currentMap[label];
      if (current != null &&
          (hits >= minHitsToConfirm || _activeEntries.containsKey(label))) {
        final avgConf = hits > 0 ? (confSum / hits) : current.confidence;
        final confirmedDet = DetectedClass(
          label: label,
          confidence: (current.confidence > 0 ? current.confidence : avgConf)
              .clamp(0.0, 1.0),
          normalizedBox: current.normalizedBox ?? latestBox,
          classIndex: current.classIndex >= 0
              ? current.classIndex
              : latestClassIndex,
          areaRatio: current.areaRatio > 0
              ? current.areaRatio
              : latestAreaRatio,
          isConfirmed: true,
        );
        _activeEntries[label] = _StabilizedEntry(
          latest: confirmedDet,
          lastSeenAt: timestamp,
        );
      }
    }

    _activeEntries.removeWhere(
      (_, entry) => timestamp.difference(entry.lastSeenAt) > cooldownDuration,
    );

    return activeDetections;
  }

  /// Clears frame voting history and active cooldown entries.
  void reset() {
    _frameHistory.clear();
    _activeEntries.clear();
  }
}
