import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/ui/mini_player_dock.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/measure.dart';

void main() {
  testWidgets('MiniPlayerDock hides when no active media is minimized',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const Scaffold(
            body: MiniPlayerDock(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(MiniPlayerDock), findsOneWidget);
    expect(find.text('Streaming'), findsNothing);
  });

  testWidgets('MiniPlayerDock displays title and progress when minimized',
      (WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    const testItem = MediaItem(
      id: 'test-1',
      title: 'Inception 1080p',
      type: MediaType.movie,
    );

    // Minimize playback
    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/test.mkv',
          title: 'Inception 1080p',
          mediaItem: testItem,
          autoPlay: false,
        );
    container.read(playbackProvider.notifier).minimize();

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const Scaffold(
            body: Stack(
              children: [
                Positioned(
                  bottom: 20,
                  left: 20,
                  right: 20,
                  child: MiniPlayerDock(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Inception 1080p'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsWidgets);
  });
}
