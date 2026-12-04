import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:pantrykos_mobile/services/tflite_detector_service.dart';

void main() {
  const labels37 = <String>[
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

  group('LowLightEngine', () {
    test('estimates YUV420 and BGRA8888 mean luma accurately', () {
      const w = 24;
      const h = 24;
      final darkY = Uint8List.fromList(List<int>.filled(w * h, 42));
      final yStats = LowLightEngine.analyzeYuv420Luma(darkY, w, h, w, step: 4);
      expect(yStats.meanLuma, closeTo(42.0, 0.01));

      final bgra = Uint8List(w * h * 4);
      for (var i = 0; i < w * h; i++) {
        bgra[i * 4] = 200; // B
        bgra[i * 4 + 1] = 200; // G
        bgra[i * 4 + 2] = 200; // R
        bgra[i * 4 + 3] = 255; // A
      }
      final bgraStats =
          LowLightEngine.analyzeBgraLuma(bgra, w, h, w * 4, step: 4);
      expect(bgraStats.meanLuma, closeTo(200.0, 1.5));
    });

    test('returns identity LUT for normal light and lifted LUT for dim scenes', () {
      final normalLut = LowLightEngine.buildLut(meanLuma: 120.0);
      expect(normalLut.isEnhanced, isFalse);
      expect(normalLut.gamma, 1.0);
      expect(normalLut.uint8Lut[64], 64);
      expect(normalLut.floatLut[128], closeTo(128 / 255.0, 1e-5));

      final dimLut = LowLightEngine.buildLut(
        meanLuma: 38.0,
        pLow: 8,
        pHigh: 150,
      );
      expect(dimLut.isEnhanced, isTrue);
      expect(dimLut.gamma, lessThan(1.0));
      expect(dimLut.uint8Lut[40], greaterThan(40));
      expect(dimLut.floatLut[40], greaterThan(40 / 255.0));
      expect(dimLut.uint8Lut[255], 255);
    });
  });

  group('TfliteDetectorService.decodeYoloOutput', () {
    test('decodes transposed [1, 41, N] normalized boxes and applies per-class thresholds', () {
      // Letterbox for 720x1280 portrait into 512x512 -> newW=288, newH=512, padX=112, padY=0
      final geo = LetterboxGeometry.compute(
        srcW: 1280,
        srcH: 720,
        sensorOrientation: 90,
        dstW: 512,
        dstH: 512,
      );

      const numBoxes = 4;
      final tensor = Float32List(41 * numBoxes);

      void setTransposedBox(
        int boxIdx,
        double xc,
        double yc,
        double w,
        double h,
        int clsIdx,
        double score,
      ) {
        tensor[0 * numBoxes + boxIdx] = xc;
        tensor[1 * numBoxes + boxIdx] = yc;
        tensor[2 * numBoxes + boxIdx] = w;
        tensor[3 * numBoxes + boxIdx] = h;
        tensor[(4 + clsIdx) * numBoxes + boxIdx] = score;
      }

      // Box 0: mie_instan (idx 25) at 0.55 -> REJECTED because mie_instan threshold is 0.60
      setTransposedBox(0, 0.50, 0.50, 0.25, 0.25, 25, 0.55);

      // Box 1: bawang_putih (idx 2) at 0.42 -> ACCEPTED because bawang_putih threshold is 0.40
      setTransposedBox(1, 0.50, 0.50, 0.20, 0.20, 2, 0.42);

      // Box 2: mie_instan full-frame hallucination (area > 85%) -> REJECTED by sanity filter
      setTransposedBox(2, 0.50, 0.50, 0.55, 0.96, 25, 0.92);

      // Box 3: cabai (idx 4) tiny pixel noise (area < 0.5%) -> REJECTED by sanity filter
      setTransposedBox(3, 0.50, 0.50, 0.02, 0.02, 4, 0.88);

      final dets = TfliteDetectorService.decodeYoloOutput(
        outputShape: const [1, 41, numBoxes],
        readValue: (i) => tensor[i],
        labels: labels37,
        geometry: geo,
      );

      expect(dets.length, 1);
      expect(dets.first.label, 'bawang_putih');
      expect(dets.first.confidence, closeTo(0.42, 1e-4));
      expect(dets.first.classIndex, 2);

      // Center box in letterboxed 512x512 (padX=112, newW=288) un-letterboxes to xc=0.5, yc=0.5
      final box = dets.first.normalizedBox!;
      expect(box.center.dx, closeTo(0.5, 0.01));
      expect(box.center.dy, closeTo(0.5, 0.01));
      expect(box.width, greaterThan(0.20)); // Un-letterboxed width expands relative to contentWNorm
    });

    test('decodes standard [1, N, 41] pixel-space boxes and applies Class-Aware NMS', () {
      const geo = LetterboxGeometry(
        newW: 512,
        newH: 512,
        padX: 0,
        padY: 0,
        dstW: 512,
        dstH: 512,
      );

      const numBoxes = 4;
      const stride = 41;
      final tensor = Float32List(numBoxes * stride);

      void setRowBox(
        int row,
        double xcPx,
        double ycPx,
        double wPx,
        double hPx,
        int clsIdx,
        double score,
      ) {
        final base = row * stride;
        tensor[base] = xcPx;
        tensor[base + 1] = ycPx;
        tensor[base + 2] = wPx;
        tensor[base + 3] = hPx;
        tensor[base + 4 + clsIdx] = score;
      }

      // Row 0: telur (idx 31) at left side, conf 0.85
      setRowBox(0, 150, 256, 100, 100, 31, 0.85);
      // Row 1: duplicate telur overlapping strongly with Row 0 -> suppressed by same-class NMS
      setRowBox(1, 156, 260, 100, 100, 31, 0.72);
      // Row 2: tomat (idx 35) slightly overlapping telur (IoU ~ 0.25 < 0.75) -> KEPT
      setRowBox(2, 210, 256, 100, 100, 35, 0.78);
      // Row 3: cabai (idx 4) virtually identical box to telur (IoU > 0.75) -> suppressed by cross-class NMS
      setRowBox(3, 152, 256, 100, 100, 4, 0.65);

      final dets = TfliteDetectorService.decodeYoloOutput(
        outputShape: const [1, numBoxes, stride],
        readValue: (i) => tensor[i],
        labels: labels37,
        geometry: geo,
      );

      expect(dets.map((d) => d.label).toList(), ['telur', 'tomat']);
      expect(dets.first.normalizedBox!.center.dx, closeTo(150 / 512, 0.01));
    });
  });

  group('DetectionStabilizer', () {
    test('requires 3 of 5 frames to confirm and holds for 1.5s cooldown', () {
      final stabilizer = DetectionStabilizer(
        windowSize: 5,
        minHitsToConfirm: 3,
        cooldownDuration: const Duration(milliseconds: 1500),
      );

      final t0 = DateTime(2026, 12, 3, 12, 0, 0);
      const ghostMie = DetectedClass(
        label: 'mie_instan',
        confidence: 0.74,
        normalizedBox: Rect.fromLTWH(0.2, 0.2, 0.3, 0.3),
        classIndex: 25,
      );
      const validTelur = DetectedClass(
        label: 'telur',
        confidence: 0.78,
        normalizedBox: Rect.fromLTWH(0.4, 0.4, 0.15, 0.2),
        classIndex: 31,
      );

      // Frame 1: ghost mie_instan appears once -> NOT confirmed
      expect(stabilizer.update([ghostMie, validTelur], now: t0), isEmpty);

      // Frame 2: ghost disappears, telur seen 2/5 -> still NOT confirmed
      expect(
        stabilizer.update([validTelur], now: t0.add(const Duration(milliseconds: 200))),
        isEmpty,
      );

      // Frame 3: telur hits 3/5 -> CONFIRMED; ghost mie_instan never confirmed
      final f3 = stabilizer.update(
        [validTelur],
        now: t0.add(const Duration(milliseconds: 400)),
      );
      expect(f3.map((d) => d.label).toList(), ['telur']);
      expect(f3.first.isConfirmed, isTrue);

      // Frame 4..5: telur temporarily occluded for 1.0s (< 1.5s cooldown) -> still held!
      final duringCooldown = stabilizer.update(
        const <DetectedClass>[],
        now: t0.add(const Duration(milliseconds: 1400)),
      );
      expect(duringCooldown.map((d) => d.label).toList(), ['telur']);

      // After > 1.5s since last sighting (t0 + 400ms + 1501ms) -> cleanly evicted
      final afterCooldown = stabilizer.update(
        const <DetectedClass>[],
        now: t0.add(const Duration(milliseconds: 1901)),
      );
      expect(afterCooldown, isEmpty);
    });
  });
}
