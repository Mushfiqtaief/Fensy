import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/player_factory.dart';

void main() {
  group('PlaybackState', () {
    test('PlayerFactory.defaultProtocolWhitelist includes httpproxy for proxied HTTPS/DASH streams', () {
      expect(PlayerFactory.defaultProtocolWhitelist, contains('httpproxy'));
      expect(PlayerFactory.defaultProtocolWhitelist, contains('https'));
      expect(PlayerFactory.defaultProtocolWhitelist, contains('tls'));
      final player = PlayerFactory.createPlayer();
      expect(
        player.platform?.configuration.protocolWhitelist,
        contains('httpproxy'),
      );
    });

    test('initial state has expected defaults', () {
      const state = PlaybackState();
      expect(state.isPlaying, isFalse);
      expect(state.isBuffering, isFalse);
      expect(state.position, Duration.zero);
      expect(state.duration, Duration.zero);
      expect(state.volume, 100.0);
    });

    test('copyWith updates fields correctly', () {
      const state = PlaybackState();
      final updated = state.copyWith(
        title: 'Test Stream',
        isPlaying: true,
        duration: const Duration(minutes: 90),
        position: const Duration(minutes: 10),
      );

      expect(updated.title, 'Test Stream');
      expect(updated.isPlaying, isTrue);
      expect(updated.duration.inMinutes, 90);
      expect(updated.position.inMinutes, 10);
      expect(updated.volume, 100.0);
    });

    test('copyWith preserves episode metadata and clears error when requested',
        () {
      const state = PlaybackState(
        title: 'Episode 1',
        seasonNum: 2,
        episodeNum: 5,
        episodeTitle: 'The Finale',
        error: 'Network failure',
      );
      final cleared = state.copyWith(clearError: true);

      expect(cleared.seasonNum, 2);
      expect(cleared.episodeNum, 5);
      expect(cleared.episodeTitle, 'The Finale');
      expect(cleared.error, isNull);
    });

    test('openMedia resets tracks, track, buffer, and duration', () async {
      final notifier = PlaybackNotifier(
        customPlayer: PlayerFactory.createPlayer(),
      );
      addTearDown(notifier.dispose);

      await notifier.openMedia(
        url: 'http://example.com/stream.mkv',
        title: 'Fresh Stream',
      );

      final state = notifier.state;
      expect(state.title, 'Fresh Stream');
      expect(state.buffer, Duration.zero);
      expect(state.duration, Duration.zero);
      expect(state.isCompleted, isFalse);
    });
  });
}
