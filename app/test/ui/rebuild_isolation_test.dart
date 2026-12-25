import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/player_factory.dart';
import 'package:fensy/player/ui/mini_player_dock.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/measure.dart';

void main() {
  testWidgets(
      'MiniPlayerDock remains SizedBox.shrink and does NOT rebuild on position updates when isMinimized is false',
      (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    const testItem = MediaItem(
      id: 'test-item-1',
      title: 'Interstellar',
      type: MediaType.movie,
    );

    container.read(playbackProvider.notifier).openMedia(
          url: 'http://example.com/movie.mkv',
          title: 'Interstellar',
          mediaItem: testItem,
          autoPlay: false,
        );

    // Initial state: playing but NOT minimized (user is in WatchView or fullscreen)
    expect(container.read(playbackProvider).isMinimized, isFalse);

    var buildCount = 0;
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
          home: Scaffold(
            body: Builder(
              builder: (context) {
                buildCount++;
                return const MiniPlayerDock();
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final initialBuilds = buildCount;
    expect(find.byType(MiniPlayerDock), findsOneWidget);
    expect(find.text('Interstellar'), findsNothing);

    // Now emit 10 position ticks while isMinimized is false
    final platform =
        container.read(playbackProvider.notifier).player.platform;
    for (var i = 1; i <= 10; i++) {
      if (platform is FakePlatformPlayer) {
        platform.emitPosition(Duration(seconds: i));
      }
      await tester.pump(const Duration(milliseconds: 100));
    }

    // Host should not have rebuilt, and MiniPlayerDock internal contents remain shrink
    expect(buildCount, equals(initialBuilds));
    expect(find.text('Interstellar'), findsNothing);
  });

  testWidgets(
      'CachedThumbnailImage renders SizedBox.shrink and does not fall back to Image.network while loading without placeholder',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: CachedThumbnailImage(
            url: 'http://example.com/poster.jpg',
            cacheWidth: 360,
            cacheHeight: 540,
          ),
        ),
      ),
    );

    // In initial loading state before network completes:
    // Should NOT mount an Image.network widget concurrently!
    final networkImages = find.byWidgetPredicate(
      (w) =>
          w is Image &&
          (w.image is NetworkImage ||
              (w.image is ResizeImage &&
                  (w.image as ResizeImage).imageProvider is NetworkImage)),
    );
    expect(networkImages, findsNothing);
  });
}
