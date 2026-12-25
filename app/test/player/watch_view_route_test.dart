import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/player/watch_view.dart';

void main() {
  const testItem = MediaItem(
    id: 'test-dune',
    title: 'Dune: Part Two',
    type: MediaType.movie,
  );

  testWidgets('WatchView.push pushes custom PageRouteBuilder with Scale and Slide transition',
      (WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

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
          builder: (context, child) {
            return ViewScope(
              size: const Size(800, 600),
              isMobile: false,
              child: MeasureScope(
                measure: Measure.of(context, 1.0),
                child: child!,
              ),
            );
          },
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () => WatchView.push(ctx, testItem),
                  child: const Text('Open Watch'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Tap button to trigger WatchView.push
    await tester.tap(find.text('Open Watch'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // Verify ScaleTransition and SlideTransition are actively animating in
    expect(find.byType(ScaleTransition), findsWidgets);
    expect(find.byType(SlideTransition), findsWidgets);
    expect(find.byType(FadeTransition), findsWidgets);

    await tester.pumpAndSettle();
    expect(find.byType(WatchView), findsOneWidget);
    expect(find.text('Dune: Part Two'), findsWidgets);

    // Verify top-left minimize button exists in embedded mode
    expect(find.byIcon(Icons.keyboard_arrow_down), findsOneWidget);
  });

  testWidgets('Fullscreen mode hides the top-left minimize button',
      (WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/dune.mkv',
          title: 'Dune: Part Two',
          mediaItem: testItem,
          autoPlay: false,
        );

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
          builder: (context, child) => ViewScope(
            size: const Size(800, 600),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const WatchView(item: testItem),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Initially in embedded mode: minimize button is shown
    expect(find.byIcon(Icons.keyboard_arrow_down), findsOneWidget);

    // Tap fullscreen button to enter fullscreen
    await tester.tap(find.byIcon(Icons.fullscreen));
    await tester.pumpAndSettle();

    // In fullscreen mode: minimize button must be hidden
    expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);

    // Exit fullscreen
    await tester.tap(find.byIcon(Icons.fullscreen_exit));
    await tester.pumpAndSettle();

    // Minimize button is restored in embedded mode
    expect(find.byIcon(Icons.keyboard_arrow_down), findsOneWidget);
  });

  testWidgets('WatchView renders playbackProvider error text and Retry button',
      (WidgetTester tester) async {
    final container = ProviderContainer(
      overrides: [
        playbackProvider.overrideWith(
          (ref) => _SeededPlaybackNotifier(
            const PlaybackState(
              mediaUrl: 'http://example.com/dune.mkv',
              title: 'Dune: Part Two',
              mediaItem: testItem,
              error: 'The media server timed out.',
            ),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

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
          builder: (context, child) => ViewScope(
            size: const Size(800, 600),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const WatchView(item: testItem),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('The media server timed out.'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byIcon(Icons.refresh), findsOneWidget);
  });
}

class _SeededPlaybackNotifier extends PlaybackNotifier {
  _SeededPlaybackNotifier(PlaybackState initial) {
    state = initial;
  }
}
