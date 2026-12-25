import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/player_factory.dart';
import 'package:fensy/player/ui/mini_player_dock.dart';
import 'package:fensy/player/ui/player_controls.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Player Controls & MiniPlayerDock Liquid Glass Toggle Contract', () {
    testWidgets(
        'PlayerControlsOverlay and MiniPlayerDock render cleanly with LiquidGlassScope(enabled: false)',
        (tester) async {
      final container = ProviderContainer(
        overrides: [
          playbackProvider.overrideWith(
            (ref) => PlaybackNotifier(
              customPlayer: PlayerFactory.createPlayer(),
            )..openMedia(
                url: 'http://example.com/video.mp4',
                title: 'Test Stream',
                mediaItem: const MediaItem(
                  id: 'test_1',
                  title: 'Test Stream',
                  type: MediaType.movie,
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
            theme: ThemeData.dark(),
            home: LiquidGlassScope(
              enabled: false,
              child: Scaffold(
                body: Stack(
                  children: [
                    PlayerControlsOverlay(onBack: () {}),
                    const Align(
                      alignment: Alignment.bottomCenter,
                      child: MiniPlayerDock(),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Test Stream'), findsOneWidget);
      // Under disabled scope, zero BackdropFilter should be active in controls
      expect(find.byType(BackdropFilter), findsNothing);
    });

    testWidgets(
        'PlayerControlsOverlay renders BackdropFilter when LiquidGlassScope(enabled: true)',
        (tester) async {
      final container = ProviderContainer(
        overrides: [
          playbackProvider.overrideWith(
            (ref) => PlaybackNotifier(
              customPlayer: PlayerFactory.createPlayer(),
            )..openMedia(
                url: 'http://example.com/video.mp4',
                title: 'Glass Video',
              ),
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: ThemeData.dark(),
            home: LiquidGlassScope(
              enabled: true,
              quality: LiquidGlassQuality.ultra,
              child: Scaffold(
                body: PlayerControlsOverlay(onBack: () {}),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Glass Video'), findsOneWidget);
      expect(find.byType(BackdropFilter), findsWidgets);
    });
  });
}
