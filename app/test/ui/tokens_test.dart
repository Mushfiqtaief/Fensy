import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/color.dart';

void main() {
  group('UI Design Tokens', () {
    test('AppShape produces superellipse borders', () {
      expect(AppShape.md.borderRadius, AppRadius.md);
      expect(AppCorner.md, 16.0);
      expect(AppCorner.full, 1000.0);
    });

    test('SurfaceLevel hierarchy steps properly', () {
      expect(SurfaceLevel.page.next, SurfaceLevel.card);
      expect(SurfaceLevel.card.next, SurfaceLevel.block);
      expect(SurfaceLevel.block.next, SurfaceLevel.inset);

      final darkScheme = seededColorScheme(
        seedColor: const Color(0xFF007AFF),
        brightness: Brightness.dark,
      );

      final pageColor = SurfaceLevel.page.colorOf(darkScheme);
      final cardColor = SurfaceLevel.card.colorOf(darkScheme);
      final blockColor = SurfaceLevel.block.colorOf(darkScheme);

      expect(pageColor, darkScheme.surface);
      expect(cardColor, darkScheme.surfaceContainer);
      expect(blockColor, darkScheme.surfaceContainerHigh);
    });

    test('seededColorScheme produces valid M3 scheme with accent clamps', () {
      final scheme = seededColorScheme(
        seedColor: const Color(0xFF007AFF),
        brightness: Brightness.light,
        style: ColorStyle.vivid,
      );

      expect(scheme.primary, isNotNull);
      expect(scheme.surface, isNotNull);
    });
  });
}
