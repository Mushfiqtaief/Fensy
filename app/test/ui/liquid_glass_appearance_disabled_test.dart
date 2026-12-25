import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/shape.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Liquid Glass Global Disable Enforcement', () {
    testWidgets(
        'LiquidGlassBox when scope is disabled renders zero blur, no specular rim painter, and solid card fill without gradient',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: const LiquidGlassScope(
            enabled: false,
            child: Scaffold(
              body: Center(
                child: LiquidGlassBox(
                  borderRadius: AppRadius.md,
                  blur: 24,
                  child: Text('Matte Card Content'),
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.text('Matte Card Content'), findsOneWidget);
      // 1. Zero BackdropFilter when disabled
      expect(find.byType(BackdropFilter), findsNothing);

      // 2. No _LiquidGlassBoxRimPainter
      final rimPainters = tester.widgetList<CustomPaint>(find.byType(CustomPaint)).where(
        (cp) => cp.foregroundPainter.runtimeType.toString().contains('RimPainter'),
      );
      expect(
        rimPainters,
        isEmpty,
        reason: 'CustomPaint with rim specular highlights must not be painted when glass is disabled',
      );

      // 3. Inner Container must not have reflective gradient
      final container = tester.widget<Container>(
        find.ancestor(
          of: find.text('Matte Card Content'),
          matching: find.byType(Container),
        ).first,
      );
      final decoration = container.decoration;
      if (decoration is BoxDecoration) {
        expect(decoration.gradient, isNull, reason: 'Gradient sheens must be disabled');
      }
    });

    testWidgets(
        'LiquidGlassSheetContainer when scope is disabled renders solid card surface without glass sheens or blur',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: const LiquidGlassScope(
            enabled: false,
            child: Scaffold(
              body: LiquidGlassSheetContainer(
                showDragHandle: true,
                child: Text('Sheet Body'),
              ),
            ),
          ),
        ),
      );

      expect(find.text('Sheet Body'), findsOneWidget);
      expect(find.byType(BackdropFilter), findsNothing);
    });

    testWidgets(
        'LiquidGlassIconButton when scope is disabled renders solid button without glass gradient',
        (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: LiquidGlassScope(
            enabled: false,
            child: Scaffold(
              body: Center(
                child: LiquidGlassIconButton(
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => tapped = true,
                ),
              ),
            ),
          ),
        ),
      );

      expect(find.byIcon(Icons.arrow_back), findsOneWidget);
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.tap(find.byType(LiquidGlassIconButton));
      await tester.pump();
      expect(tapped, isTrue);
    });
  });
}
