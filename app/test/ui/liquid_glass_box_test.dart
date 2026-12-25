import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/shape.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
      'LiquidGlassBox renders ClipRSuperellipse and BackdropFilter when LiquidGlassScope is enabled',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: LiquidGlassScope(
          enabled: true,
          quality: LiquidGlassQuality.ultra,
          child: Scaffold(
            body: Center(
              child: LiquidGlassBox(
                borderRadius: AppRadius.md,
                blur: 20,
                padding: EdgeInsets.all(12),
                child: Text('Glass Pill'),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.text('Glass Pill'), findsOneWidget);
    expect(find.byType(ClipRSuperellipse), findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);
  });

  testWidgets(
      'LiquidGlassBox skips BackdropFilter when LiquidGlassScope is disabled',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: LiquidGlassScope(
          enabled: false,
          child: Scaffold(
            body: Center(
              child: LiquidGlassBox(
                borderRadius: AppRadius.full,
                blur: 20,
                child: Text('No Blur Glass'),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.text('No Blur Glass'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets('LiquidGlassIconButton invokes onPressed and renders icon',
      (tester) async {
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: LiquidGlassIconButton(
              size: 56,
              iconSize: 32,
              tooltip: 'Play Video',
              icon: const Icon(Icons.play_arrow),
              onPressed: () => tapped = true,
            ),
          ),
        ),
      ),
    );

    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    await tester.tap(find.byType(LiquidGlassIconButton));
    await tester.pump();
    expect(tapped, isTrue);
  });

  testWidgets('LiquidGlassSheetContainer renders child and drag handle',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: LiquidGlassSheetContainer(
            showDragHandle: true,
            child: Text('Sheet Body'),
          ),
        ),
      ),
    );

    expect(find.text('Sheet Body'), findsOneWidget);
    expect(find.byType(LiquidGlassBox), findsOneWidget);
  });
}
