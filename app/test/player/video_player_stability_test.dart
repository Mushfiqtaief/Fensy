import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/player_factory.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/player/watch_view.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('PlayerFactory & URL sanitization', () {
    test('defaultProtocolWhitelist includes httpproxy, https, tls, ftp, dash',
        () {
      expect(PlayerFactory.defaultProtocolWhitelist, contains('httpproxy'));
      expect(PlayerFactory.defaultProtocolWhitelist, contains('https'));
      expect(PlayerFactory.defaultProtocolWhitelist, contains('tls'));
      expect(PlayerFactory.defaultProtocolWhitelist, contains('ftp'));
      expect(PlayerFactory.defaultProtocolWhitelist, contains('dash'));
    });

    test('sanitizeStreamUrl encodes raw spaces and brackets without double encoding',
        () {
      expect(
        PlaybackNotifier.sanitizeStreamUrl(
          'http://bdix.example/Movie Name (2024) [1080p].mkv',
        ),
        'http://bdix.example/Movie%20Name%20(2024)%20%5B1080p%5D.mkv',
      );

      const alreadyEncoded =
          'https://cdn.example/Movie%20Name%20%5B1080p%5D.mkv?token=a%2Bb';
      expect(
        PlaybackNotifier.sanitizeStreamUrl(alreadyEncoded),
        alreadyEncoded,
      );

      const localPath = r'C:\Users\User\Movies\My Movie [1080p].mkv';
      expect(PlaybackNotifier.sanitizeStreamUrl(localPath), localPath);
    });
  });

  group('VOD vs Live TV libmpv property profiles', () {
    test('VOD sets full cache, auto-safe hwdec, audio downmix, subs, and reconnect',
        () async {
      final player = PlayerFactory.createPlayer();
      final fake = player.platform as FakePlatformPlayer;
      final notifier = PlaybackNotifier(customPlayer: player);
      addTearDown(notifier.dispose);

      await notifier.openMedia(
        url: 'http://example.com/movie.mkv',
        title: 'Test Movie',
        mediaItem: const MediaItem(
          id: 'vod-1',
          title: 'Test Movie',
          type: MediaType.movie,
        ),
      );

      const expectedReconnect =
          'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5';
      expect(fake.properties['stream-lavf-o'], expectedReconnect);
      expect(fake.properties['demuxer-lavf-o'], expectedReconnect);
      expect(fake.properties['hwdec'], 'auto-safe');
      expect(fake.properties['tls-verify'], 'no');
      expect(fake.properties['demuxer-readahead-secs'], '25');
      expect(fake.properties['demuxer-max-bytes'], '64000000');
      expect(fake.properties['demuxer-max-back-bytes'], '32000000');
      expect(fake.properties['network-timeout'], '30');
      expect(fake.properties['audio-normalize-downmix'], 'yes');
      expect(fake.properties['ad-lavc-downmix'], 'yes');
      expect(fake.properties['audio-pitch-correction'], 'yes');
      expect(fake.properties['demuxer-mkv-subtitle-preroll'], 'yes');
      expect(fake.properties['sub-fix-timing'], 'yes');
      expect(fake.properties['sub-codepage'], 'utf8:cp1252');
    });

    test('Live TV HLS (.m3u8) uses lighter cache and keeps lavf reconnect enabled',
        () async {
      final player = PlayerFactory.createPlayer();
      final fake = player.platform as FakePlatformPlayer;
      final notifier = PlaybackNotifier(customPlayer: player);
      addTearDown(notifier.dispose);

      await notifier.openMedia(
        url: 'http://example.com/live/channel.m3u8',
        title: 'Live Channel',
        mediaItem: const MediaItem(
          id: 'live-1',
          title: 'Live Channel',
          type: MediaType.live,
        ),
      );

      const expectedReconnect =
          'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5';
      expect(fake.properties['stream-lavf-o'], expectedReconnect);
      expect(fake.properties['demuxer-lavf-o'], expectedReconnect);
      expect(fake.properties['hls-bitrate'], 'max');
      expect(fake.properties['demuxer-readahead-secs'], '8');
      expect(fake.properties['demuxer-max-bytes'], '24000000');
      expect(fake.properties['demuxer-max-back-bytes'], '8000000');
      expect(fake.properties['network-timeout'], '20');
    });

    test('DecoderMode.software sets hwdec=no', () async {
      final player = PlayerFactory.createPlayer();
      final fake = player.platform as FakePlatformPlayer;
      final notifier = PlaybackNotifier(customPlayer: player);
      addTearDown(notifier.dispose);

      await notifier.setDecoderMode(DecoderMode.software);
      await notifier.openMedia(
        url: 'http://example.com/hevc10bit.mkv',
        title: 'HEVC 10-bit',
      );

      expect(notifier.state.decoderMode, DecoderMode.software);
      expect(fake.properties['hwdec'], 'no');
    });
  });

  group('Automatic single-shot recovery & error classification', () {
    test('codec error triggers one SW decode fallback, then surfaces codec error (not web page)',
        () async {
      final player = PlayerFactory.createPlayer();
      final fake = player.platform as FakePlatformPlayer;
      final notifier = PlaybackNotifier(customPlayer: player);
      addTearDown(notifier.dispose);

      await notifier.openMedia(
        url: 'http://example.com/hi10p.mkv',
        title: 'Hi10P Anime',
        startPosition: const Duration(minutes: 5),
      );
      expect(fake.openCount, 1);
      expect(fake.properties['hwdec'], 'auto-safe');

      fake.emitError('Could not open codec.');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(notifier.state.usingSoftwareFallback, isTrue);
      expect(notifier.state.error, isNull);
      expect(fake.properties['hwdec'], 'no');
      expect(fake.openCount, 2);

      // A second failure in software mode must surface a real codec message.
      fake.emitError('Could not open codec.');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(fake.openCount, 2);
      expect(notifier.state.error, isNotNull);
      expect(
        notifier.state.error!.toLowerCase(),
        contains('software mode'),
      );
      expect(
        notifier.state.error!.toLowerCase(),
        isNot(contains('web page')),
      );
    });

    test('transient network error triggers one auto-reconnect before surfacing error',
        () async {
      final player = PlayerFactory.createPlayer();
      final fake = player.platform as FakePlatformPlayer;
      final notifier = PlaybackNotifier(customPlayer: player);
      addTearDown(notifier.dispose);

      await notifier.openMedia(
        url: 'http://example.com/stream.mkv',
        title: 'Movie',
      );
      expect(fake.openCount, 1);

      fake.emitError('I/O error while reading stream');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(fake.openCount, 2);
      expect(notifier.state.error, isNull);

      fake.emitError('Connection timed out');
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(fake.openCount, 2);
      expect(notifier.state.error, isNotNull);
      expect(notifier.state.error!.toLowerCase(), contains('timed out'));
    });

    test('playing=true does not prematurely clear isBuffering', () async {
      final player = PlayerFactory.createPlayer();
      final fake = player.platform as FakePlatformPlayer;
      final notifier = PlaybackNotifier(customPlayer: player);
      addTearDown(notifier.dispose);

      await notifier.openMedia(
        url: 'http://example.com/stream.mkv',
        title: 'Buffering Test',
        autoPlay: false,
      );

      fake.emitBuffering(true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(notifier.state.isBuffering, isTrue);

      await fake.play();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(notifier.state.isPlaying, isTrue);
      expect(notifier.state.isBuffering, isTrue);

      fake.emitBuffering(false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(notifier.state.isBuffering, isFalse);
    });
  });

  group('WatchView retry button', () {
    testWidgets('Retry button calls PlaybackNotifier.retry() and reopens media',
        (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final player = PlayerFactory.createPlayer();
      final fake = player.platform as FakePlatformPlayer;
      final container = ProviderContainer(
        overrides: [
          playbackProvider.overrideWith(
            (ref) => PlaybackNotifier(customPlayer: player, ref: ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      const testItem = MediaItem(
        id: 'retry-test',
        title: 'Retry Test Movie',
        type: MediaType.movie,
      );

      await container.read(playbackProvider.notifier).openMedia(
            url: 'http://example.com/retry.mkv',
            title: 'Retry Test Movie',
            mediaItem: testItem,
            autoPlay: false,
          );
      expect(fake.openCount, 1);

      container.read(playbackProvider.notifier).state =
          container.read(playbackProvider).copyWith(
                error: 'The media server timed out.',
                isBuffering: false,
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
              size: const Size(1920, 1080),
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
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(fake.openCount, 2);
      expect(container.read(playbackProvider).error, isNull);
    });
  });
}
