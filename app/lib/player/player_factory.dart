import 'dart:io' show Platform;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/network/proxied_client.dart';

class FakePlatformPlayer extends PlatformPlayer {
  FakePlatformPlayer({super.configuration = const PlayerConfiguration()});

  final Map<String, String> properties = <String, String>{};
  Playable? lastOpened;
  int openCount = 0;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    lastOpened = playable;
    openCount++;
    state = state.copyWith(playing: play, buffering: false);
    bufferingController.add(true);
    playingController.add(play);
    bufferingController.add(false);
  }

  @override
  Future<void> stop() async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> play() async {
    state = state.copyWith(playing: true);
    playingController.add(true);
  }

  @override
  Future<void> pause() async {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }

  @override
  Future<void> playOrPause() async {
    final next = !state.playing;
    state = state.copyWith(playing: next);
    playingController.add(next);
  }

  @override
  Future<void> seek(Duration duration) async {
    state = state.copyWith(position: duration);
    positionController.add(duration);
  }

  @override
  Future<void> setVolume(double volume) async {
    state = state.copyWith(volume: volume);
    volumeController.add(volume);
  }

  @override
  Future<void> setRate(double rate) async {
    state = state.copyWith(rate: rate);
    rateController.add(rate);
  }

  @override
  Future<void> setAudioTrack(AudioTrack track) async {
    state = state.copyWith(track: state.track.copyWith(audio: track));
    trackController.add(state.track);
  }

  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) async {
    state = state.copyWith(track: state.track.copyWith(subtitle: track));
    trackController.add(state.track);
  }

  @override
  Future<void> setVideoTrack(VideoTrack track) async {
    state = state.copyWith(track: state.track.copyWith(video: track));
    trackController.add(state.track);
  }

  Future<void> setProperty(String name, String value) async {
    properties[name] = value;
  }

  void emitDuration(Duration dur) {
    state = state.copyWith(duration: dur);
    durationController.add(dur);
  }

  void emitPosition(Duration pos) {
    state = state.copyWith(position: pos);
    positionController.add(pos);
  }

  void emitError(String message) => errorController.add(message);

  void emitBuffering(bool val) {
    state = state.copyWith(buffering: val);
    bufferingController.add(val);
  }

  void emitCompleted(bool val) {
    state = state.copyWith(completed: val);
    completedController.add(val);
  }
}

abstract final class PlayerFactory {
  static Player Function()? playerBuilder;
  static VideoController? Function(Player player)? videoControllerBuilder;

  static bool get isTestEnvironment =>
      Platform.environment.containsKey('FLUTTER_TEST');

  static void ensureInitialized() {
    try {
      MediaKit.ensureInitialized();
    } catch (_) {}
  }

  static const List<String> defaultProtocolWhitelist = [
    'udp',
    'rtp',
    'tcp',
    'tls',
    'data',
    'file',
    'http',
    'https',
    'ftp',
    'dash',
    'crypto',
    'httpproxy',
    'subfile',
    'async',
    'cache',
    'fd',
    'rtmp',
    'rtsp',
    'hls',
    'applehttp',
  ];

  static Player createPlayer({
    bool useProxy = true,
    String? proxyHost,
    int? proxyPort,
    int bufferSizeBytes = 32 * 1024 * 1024,
  }) {
    final effectiveHost = proxyHost ?? ProxyRuntime.host;
    final effectivePort = proxyPort ?? ProxyRuntime.port;

    if (playerBuilder != null) {
      return playerBuilder!();
    }

    if (isTestEnvironment) {
      return Player(
        platformPlayer: FakePlatformPlayer(
          configuration: const PlayerConfiguration(
            protocolWhitelist: defaultProtocolWhitelist,
          ),
        ),
      );
    }

    try {
      ensureInitialized();

      final player = Player(
        configuration: PlayerConfiguration(
          osc: false,
          bufferSize: bufferSizeBytes,
          logLevel: MPVLogLevel.warn,
          protocolWhitelist: defaultProtocolWhitelist,
        ),
      );

      if (useProxy) {
        try {
          final proxyUrl = (proxyHost == null && proxyPort == null)
              ? ProxyRuntime.mpvProxyUrl()
              : 'http://$effectiveHost:$effectivePort';
          (player.platform as dynamic)?.setProperty('http-proxy', proxyUrl);
        } catch (_) {}
      }

      try {
        final platform = player.platform as dynamic;
        // AndroidVideoController.create() sets hwdec='auto-safe' (or 'no' on emulators).
        // Do not overwrite it here so emulator software fallback is preserved.
        if (!Platform.isAndroid) {
          platform?.setProperty('hwdec', 'auto-safe');
        }
        platform?.setProperty('cache-on-disk', 'no');
        platform?.setProperty('demuxer-max-bytes', '50000000');
        platform?.setProperty('network-timeout', '20');
        platform?.setProperty('tls-verify', 'no');
        platform?.setProperty('framedrop', 'vo');
        platform?.setProperty('vd-lavc-threads', '0');
        platform?.setProperty('hr-seek', 'yes');
        platform?.setProperty('hr-seek-framedrop', 'yes');
        platform?.setProperty('audio-pitch-correction', 'yes');
        platform?.setProperty('audio-normalize-downmix', 'yes');
        platform?.setProperty('ad-lavc-downmix', 'yes');
        platform?.setProperty('audio-channels', 'auto-safe');
        platform?.setProperty('audio-stream-silence', 'yes');
        platform?.setProperty('demuxer-mkv-subtitle-preroll', 'yes');
        platform?.setProperty('sub-fix-timing', 'yes');
        platform?.setProperty('sub-codepage', 'utf8:cp1252');
        platform?.setProperty('sub-auto', 'no');
      } catch (_) {}

      return player;
    } catch (e) {
      AppLogger.warn('PlayerFactory',
          'Native Player initialization failed ($e). Falling back to FakePlatformPlayer.');
      return Player(platformPlayer: FakePlatformPlayer());
    }
  }

  static VideoController? createVideoController(Player player) {
    if (videoControllerBuilder != null) {
      return videoControllerBuilder!(player);
    }
    if (isTestEnvironment) {
      return null;
    }
    try {
      return VideoController(
        player,
        configuration: VideoControllerConfiguration(
          hwdec: Platform.isAndroid ? null : 'auto-safe',
        ),
      );
    } catch (e) {
      AppLogger.warn('PlayerFactory',
          'VideoController initialization failed ($e). Returning null.');
      return null;
    }
  }
}
