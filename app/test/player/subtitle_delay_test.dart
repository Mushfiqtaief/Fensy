import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/ui/subtitle_settings_sheet.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('PlaybackNotifier updates subtitle delay, font size, and background',
      () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final notifier = container.read(playbackProvider.notifier);

    // Initial default values
    expect(container.read(playbackProvider).subDelay, equals(0.0));
    expect(container.read(playbackProvider).subFontSize, equals(32.0));
    expect(container.read(playbackProvider).subHasBackground, isTrue);

    // Adjust subtitle timing sync delay
    await notifier.setSubtitleDelay(1.5);
    expect(container.read(playbackProvider).subDelay, equals(1.5));

    await notifier.setSubtitleDelay(-0.3);
    expect(container.read(playbackProvider).subDelay, equals(-0.3));

    // Adjust font size
    await notifier.setSubtitleFontSize(24.0);
    expect(container.read(playbackProvider).subFontSize, equals(24.0));

    // Toggle background box
    await notifier.setSubtitleBackground(false);
    expect(container.read(playbackProvider).subHasBackground, isFalse);
  });

  testWidgets(
      'SubtitleSettingsSheet renders LiquidGlassSheetContainer and LiquidGlassBox steppers and updates subDelay',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    late BuildContext hostContext;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                hostContext = ctx;
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      ),
    );

    SubtitleSettingsSheet.show(hostContext);
    await tester.pumpAndSettle();

    expect(find.byType(LiquidGlassSheetContainer), findsOneWidget);

    final stepperFinder = find.byWidgetPredicate(
      (w) => w is LiquidGlassBox && w.onTap != null,
    );
    expect(stepperFinder, findsNWidgets(5));

    Finder resetStepper() => find.ancestor(
          of: find.text('Reset'),
          matching: stepperFinder,
        );

    expect(tester.widget<LiquidGlassBox>(resetStepper()).isSelected, isFalse);

    await tester.tap(find.text('+500ms'));
    await tester.pumpAndSettle();

    expect(container.read(playbackProvider).subDelay, equals(0.5));
    expect(tester.widget<LiquidGlassBox>(resetStepper()).isSelected, isTrue);

    await tester.tap(find.text('Reset'));
    await tester.pumpAndSettle();

    expect(container.read(playbackProvider).subDelay, equals(0.0));
    expect(tester.widget<LiquidGlassBox>(resetStepper()).isSelected, isFalse);
  });
}
