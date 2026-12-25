import 'dart:async';
import 'dart:io' show Platform;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/core/network/stream_probe.dart';
import 'package:fensy/player/player_factory.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/models/playable_source.dart';
import 'package:fensy/providers/history_providers.dart';

class PlaybackState {
  final String? title;
  final String? mediaUrl;
  final MediaItem? mediaItem;
  final PlayableSource? playable;
  final Duration position;
  final Duration duration;
  final Duration buffer;
  final bool isPlaying;
  final bool isBuffering;
  final bool isCompleted;
  final String? error;
  final double volume;
  final double rate;
  final bool isMinimized;
  final Tracks tracks;
  final Track track;
  final double subDelay;
  final double subFontSize;
  final bool subHasBackground;
  final int? seasonNum;
  final int? episodeNum;
  final String? episodeTitle;

  const PlaybackState({
    this.title,
    this.mediaUrl,
    this.mediaItem,
    this.playable,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffer = Duration.zero,
    this.isPlaying = false,
    this.isBuffering = false,
    this.isCompleted = false,
    this.error,
    this.volume = 100.0,
    this.rate = 1.0,
    this.isMinimized = false,
    this.tracks = const Tracks(),
    this.track = const Track(),
    this.subDelay = 0.0,
    this.subFontSize = 32.0,
    this.subHasBackground = true,
    this.seasonNum,
    this.episodeNum,
    this.episodeTitle,
  });

  PlaybackState copyWith({
    String? title,
    String? mediaUrl,
    MediaItem? mediaItem,
    PlayableSource? playable,
    bool clearPlayable = false,
    Duration? position,
    Duration? duration,
    Duration? buffer,
    bool? isPlaying,
    bool? isBuffering,
    bool? isCompleted,
    String? error,
    bool clearError = false,
    double? volume,
    double? rate,
    bool? isMinimized,
    Tracks? tracks,
    Track? track,
    double? subDelay,
    double? subFontSize,
    bool? subHasBackground,
    int? seasonNum,
    int? episodeNum,
    String? episodeTitle,
  }) {
    return PlaybackState(
      title: title ?? this.title,
      mediaUrl: mediaUrl ?? this.mediaUrl,
      mediaItem: mediaItem ?? this.mediaItem,
      playable: clearPlayable ? null : (playable ?? this.playable),
      position: position ?? this.position,
      duration: duration ?? this.duration,
      buffer: buffer ?? this.buffer,
      isPlaying: isPlaying ?? this.isPlaying,
      isBuffering: isBuffering ?? this.isBuffering,
      isCompleted: isCompleted ?? this.isCompleted,
      error: clearError ? null : (error ?? this.error),
      volume: volume ?? this.volume,
      rate: rate ?? this.rate,
      isMinimized: isMinimized ?? this.isMinimized,
      tracks: tracks ?? this.tracks,
      track: track ?? this.track,
      subDelay: subDelay ?? this.subDelay,
      subFontSize: subFontSize ?? this.subFontSize,
      subHasBackground: subHasBackground ?? this.subHasBackground,
      seasonNum: seasonNum ?? this.seasonNum,
      episodeNum: episodeNum ?? this.episodeNum,
      episodeTitle: episodeTitle ?? this.episodeTitle,
    );
  }
}

class PlaybackNotifier extends StateNotifier<PlaybackState>
    with WidgetsBindingObserver {
  final Player player;
  late final VideoController? videoController;
  final Ref? ref;
  final List<StreamSubscription> _subscriptions = [];
  Map<String, String>? _lastHeaders;
  DateTime _lastHistorySaved = DateTime.fromMillisecondsSinceEpoch(0);
  int _openGeneration = 0;
  Timer? _bufferingWatchdog;
  String? _lastAppliedMpvProxyUrl;

  static const _ratePrefKey = 'fensy_playback_speed';

  PlaybackNotifier({
    Player? customPlayer,
    VideoController? customVideoController,
    this.ref,
  })  : player = customPlayer ?? PlayerFactory.createPlayer(),
        super(const PlaybackState()) {
    videoController = customVideoController ??
        PlayerFactory.createVideoController(player);
    try {
      WidgetsBinding.instance.addObserver(this);
    } catch (_) {}
    _initListeners();
    _loadSavedRate();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _recordCurrentHistory();
      ref?.read(watchHistoryProvider.notifier).flush();
    } else if (state == AppLifecycleState.resumed) {
      unawaited(
        MihomoController.instance.ensureHealthy().then((healthy) {
          if (healthy && mounted) {
            unawaited(_refreshPlayerProxyProperty());
          }
        }).catchError((_) {}),
      );
    }
  }

  Future<void> _refreshPlayerProxyProperty() async {
    final url = state.mediaUrl;
    if (!mounted ||
        url == null ||
        (!url.startsWith('http://') && !url.startsWith('https://')) ||
        (!ProxyRuntime.coreReady && !PlayerFactory.isTestEnvironment)) {
      return;
    }
    final nextProxy = ProxyRuntime.mpvProxyUrl();
    if (_lastAppliedMpvProxyUrl == nextProxy) return;
    try {
      final platform = player.platform;
      if (platform != null) {
        await (platform as dynamic).setProperty('http-proxy', nextProxy);
        _lastAppliedMpvProxyUrl = nextProxy;
        AppLogger.info(
          'Player',
          'Updated active libmpv http-proxy to ${ProxyRuntime.redactedProxyUrl()}',
        );
      }
    } catch (_) {}
  }

  Future<void> _loadSavedRate() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final savedRate = prefs.getDouble(_ratePrefKey);
      if (savedRate != null && savedRate > 0) {
        state = state.copyWith(rate: savedRate);
        await player.setRate(savedRate);
      }
      final savedSubSize = prefs.getDouble('fensy_sub_font_size');
      final savedSubBg = prefs.getBool('fensy_sub_has_background');
      if (mounted && (savedSubSize != null || savedSubBg != null)) {
        state = state.copyWith(
          subFontSize: savedSubSize ?? state.subFontSize,
          subHasBackground: savedSubBg ?? state.subHasBackground,
        );
      }
    } catch (_) {}
  }

  void _recordCurrentHistory(
      {bool? isCompletedOverride, bool allowProgressRegression = false}) {
    try {
      final item = state.mediaItem;
      final url = state.mediaUrl;
      final title = state.title;
      // Record even when duration is unknown yet (slow-metadata sources):
      // without this, exiting during the buffering window loses the entry
      // entirely. A zero-duration row stays out of Continue Watching until a
      // later play reports real duration, but the watch-history signal for
      // the recommendation engine is preserved.
      if (item != null &&
          item.type != MediaType.live &&
          url != null &&
          title != null &&
          (state.duration > Duration.zero || state.position > Duration.zero)) {
        final notifier = ref?.read(watchHistoryProvider.notifier);
        // Fire-and-forget: the write resumes after awaits and must never
        // surface as an unhandled async error if the provider container is
        // torn down first (app exit, test teardown).
        final write = notifier?.updateProgress(
          id: item.id,
          mediaId: item.id,
          mediaType: item.type,
          title: title,
          posterUrl: item.posterUrl,
          bannerUrl: item.bannerUrl,
          streamUrl: url,
          position: state.position,
          duration: state.duration,
          seasonNum: state.seasonNum,
          episodeNum: state.episodeNum,
          episodeTitle: state.episodeTitle,
          isCompletedOverride: isCompletedOverride ?? state.isCompleted,
          allowProgressRegression: allowProgressRegression,
          pluginId: item.pluginId,
        );
        if (write != null) {
          unawaited(write.then((_) {}, onError: (_) {}));
        }
      }
    } catch (_) {}
  }

  void _saveHistoryIfNeeded(Duration pos) {
    final now = DateTime.now();
    if (now.difference(_lastHistorySaved).inSeconds >= 4) {
      _lastHistorySaved = now;
      _recordCurrentHistory();
    }
  }

  /// Turns raw libmpv/ffmpeg strings into text a user can act on.
  ///
  /// The dominant real failure is a BDIX source answering with its web portal
  /// (or a proxy node timing out), which libmpv reports as a broken plaintext
  /// playlist rather than "the source is unreachable".
  static String _friendlyPlaybackError(String raw) {
    final lower = raw.toLowerCase();
    if (lower.contains('404') || lower.contains('not found')) {
      return 'The file no longer exists on the server (HTTP 404).';
    }
    if (lower.contains('plaintext playlist') ||
        lower.contains('could not open codec') ||
        lower.contains('unknown format')) {
      return 'The source returned a web page instead of a video. '
          'Your proxy node is probably not peered with the media server — '
          'switch nodes under Settings > Proxies and retry.';
    }
    if (lower.contains('timed out') ||
        lower.contains('timeout') ||
        lower.contains('i/o error')) {
      return 'The media server timed out. Switch proxy nodes under '
          'Settings > Proxies and retry.';
    }
    if (lower.contains('401') || lower.contains('403')) {
      return 'The media server refused the request. '
          'Try another proxy node under Settings > Proxies.';
    }
    return 'Playback error: $raw';
  }

  void _initListeners() {
    _subscriptions.add(
      MihomoController.instance.statusStream.listen((status) {
        if (status == MihomoStatus.running && mounted) {
          unawaited(_refreshPlayerProxyProperty());
        }
      }),
    );

    _subscriptions.add(
      player.stream.position.listen((pos) {
        if (!mounted || state.mediaUrl == null) return;
        final reachedCompletion = state.duration > Duration.zero &&
            pos.inMilliseconds >= (state.duration.inMilliseconds * 0.90) &&
            !state.isCompleted;
        final deltaMs = (pos - state.position).inMilliseconds.abs();
        if (state.isPlaying &&
            !reachedCompletion &&
            pos != Duration.zero &&
            deltaMs < 200) {
          _saveHistoryIfNeeded(pos);
          return;
        }
        final clearStuckBuffer = state.isBuffering &&
            state.isPlaying &&
            pos > Duration.zero &&
            deltaMs >= 120;
        state = state.copyWith(
          position: pos,
          isBuffering: clearStuckBuffer ? false : state.isBuffering,
          isCompleted: reachedCompletion ? true : state.isCompleted,
        );
        if (reachedCompletion) {
          _recordCurrentHistory(isCompletedOverride: true);
        } else {
          _saveHistoryIfNeeded(pos);
        }
      }),
    );

    _subscriptions.add(
      player.stream.duration.listen((dur) {
        if (state.mediaUrl == null) return;
        state = state.copyWith(duration: dur);
      }),
    );

    _subscriptions.add(
      player.stream.buffer.listen((buf) {
        if (state.mediaUrl == null) return;
        state = state.copyWith(buffer: buf);
      }),
    );

    _subscriptions.add(
      player.stream.playing.listen((playing) {
        if (state.mediaUrl == null) return;
        state = state.copyWith(isPlaying: playing, isBuffering: false);
        _bufferingWatchdog?.cancel();
      }),
    );

    _subscriptions.add(
      player.stream.buffering.listen((buffering) {
        if (state.mediaUrl == null) return;
        _onBufferingChanged(buffering);
      }),
    );

    _subscriptions.add(
      player.stream.completed.listen((completed) {
        _bufferingWatchdog?.cancel();
        if (state.mediaUrl == null) return;
        state = state.copyWith(isCompleted: completed, isBuffering: false);
        if (completed && state.duration > const Duration(seconds: 15)) {
          _recordCurrentHistory(isCompletedOverride: true);
        }
      }),
    );

    _subscriptions.add(
      player.stream.error.listen((err) {
        _bufferingWatchdog?.cancel();
        if (state.mediaUrl == null) return;
        AppLogger.error('Player', 'libmpv playback error: $err');
        state = state.copyWith(
          isBuffering: false,
          error: _friendlyPlaybackError(err),
        );
      }),
    );

    _subscriptions.add(
      player.stream.log.listen((log) {
        if (log.level == 'error' || log.level == 'warn') {
          if (log.text.contains('_setProperty(osc') ||
              log.text.contains('property not found') ||
              log.text.contains('Reading plaintext playlist') ||
              log.text.contains('Failed to create EGL surface') ||
              log.text.contains('Failed to create file cache')) {
            return;
          }
          AppLogger.warn('Player', 'libmpv [${log.prefix}]: ${log.text}');
        }
      }),
    );

    _subscriptions.add(
      player.stream.volume.listen((vol) {
        state = state.copyWith(volume: vol);
      }),
    );

    _subscriptions.add(
      player.stream.rate.listen((r) {
        state = state.copyWith(rate: r);
      }),
    );

    _subscriptions.add(
      player.stream.tracks.listen((tracks) {
        state = state.copyWith(tracks: tracks);
      }),
    );

    _subscriptions.add(
      player.stream.track.listen((track) {
        state = state.copyWith(track: track);
      }),
    );
  }

  void _onBufferingChanged(bool buffering) {
    if (!mounted) return;
    state = state.copyWith(isBuffering: buffering);
    _bufferingWatchdog?.cancel();
    if (buffering && state.isPlaying) {
      _bufferingWatchdog = Timer(const Duration(seconds: 20), () {
        if (mounted && state.isBuffering && state.isPlaying) {
          state = state.copyWith(
            isBuffering: false,
            error:
                'Playback stalled: server timed out. Check your connection or try another stream/proxy node.',
          );
        }
      });
    }
  }

  Future<void> openMedia({
    required String url,
    required String title,
    MediaItem? mediaItem,
    PlayableSource? playable,
    Map<String, String>? httpHeaders,
    bool autoPlay = true,
    Duration? startPosition,
    int? seasonNum,
    int? episodeNum,
    String? episodeTitle,
  }) async {
    final currentGen = ++_openGeneration;
    _bufferingWatchdog?.cancel();

    // Flush any pending progress for previously playing media before switching streams
    if (state.mediaItem != null &&
        state.mediaUrl != null &&
        state.duration > Duration.zero) {
      _recordCurrentHistory();
    }

    _lastHeaders = httpHeaders;
    state = state.copyWith(
      title: title,
      mediaUrl: url,
      mediaItem: mediaItem ?? state.mediaItem,
      playable: playable ?? state.playable,
      position: startPosition ?? Duration.zero,
      duration: Duration.zero,
      buffer: Duration.zero,
      tracks: const Tracks(),
      track: const Track(),
      subDelay: 0.0,
      isCompleted: false,
      isBuffering: true,
      clearError: true,
      isMinimized: false,
      seasonNum: seasonNum,
      episodeNum: episodeNum,
      episodeTitle: episodeTitle,
    );

    // Stop existing playback so stale position ticks do not overwrite new media state
    try {
      await player.stop();
    } catch (_) {}

    AppLogger.info('Player',
        'Preparing playback for: $url ${startPosition != null ? "(start: $startPosition)" : ""}');

    final isNetworkUrl =
        url.startsWith('http://') || url.startsWith('https://');
    final lowerUrl = url.toLowerCase();
    final isAdaptiveManifest = lowerUrl.contains('.m3u8');

    // Configure proxy directly on libmpv platform player before open
    try {
      final platform = player.platform;
      if (platform != null) {
        if (isNetworkUrl &&
            (ProxyRuntime.coreReady || PlayerFactory.isTestEnvironment)) {
          final proxyUrl = ProxyRuntime.mpvProxyUrl();
          await (platform as dynamic).setProperty('http-proxy', proxyUrl);
          _lastAppliedMpvProxyUrl = proxyUrl;
          AppLogger.info(
            'Player',
            'Successfully set libmpv http-proxy to ${ProxyRuntime.redactedProxyUrl()}',
          );
        } else {
          await (platform as dynamic).setProperty('http-proxy', '');
          _lastAppliedMpvProxyUrl = '';
          AppLogger.info(
            'Player',
            isNetworkUrl
                ? 'Proxy core offline: fallback to direct stream connection'
                : 'Playing local file: http-proxy disabled',
          );
        }
        await (platform as dynamic).setProperty('cache', 'yes');
        await (platform as dynamic).setProperty('cache-on-disk', 'no');
        await (platform as dynamic).setProperty('demuxer-readahead-secs', '20');
        await (platform as dynamic).setProperty('network-timeout', '30');
        await (platform as dynamic).setProperty('demuxer-max-bytes', '64000000');
        await (platform as dynamic).setProperty('demuxer-max-back-bytes', '32000000');
        await (platform as dynamic).setProperty(
          'demuxer-lavf-o',
          isAdaptiveManifest
              ? ''
              : 'reconnect=1,reconnect_streamed=1,reconnect_delay_max=5',
        );
        final hwdecMode = Platform.isAndroid ? 'auto' : 'auto-safe';
        await (platform as dynamic).setProperty('hwdec', hwdecMode);
        await (platform as dynamic)
            .setProperty('sub-delay', '${state.subDelay}');
        await (platform as dynamic)
            .setProperty('sub-font-size', '${state.subFontSize}');
        final backColor =
            state.subHasBackground ? '0.0/0.0/0.0/0.65' : '0.0/0.0/0.0/0.0';
        await (platform as dynamic).setProperty('sub-back-color', backColor);
      }
    } catch (e) {
      AppLogger.warn('Player', 'Failed to configure mpv properties: $e');
    }

    final uri = Uri.tryParse(url);
    final isPlainHttp = uri?.scheme.toLowerCase() == 'http';
    final hasExplicitProxyAuth = (httpHeaders?.keys ?? const <String>[])
        .any((k) => k.toLowerCase() == 'proxy-authorization');

    final headers = isNetworkUrl
        ? <String, String>{
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
            'Accept-Encoding': 'identity',
            if (isPlainHttp &&
                ProxyRuntime.coreReady &&
                ProxyRuntime.hasProxyAuth &&
                !hasExplicitProxyAuth)
              'Proxy-Authorization': ProxyRuntime.proxyAuthHeader,
            ...?httpHeaders,
          }
        : null;

    // Pre-flight: a BDIX source that answers with its web portal (or a dead
    // proxy node) would otherwise reach libmpv as a broken plaintext playlist.
    // Skip pre-flight Range probe on adaptive manifests (.m3u8).
    if (isNetworkUrl &&
        !isAdaptiveManifest &&
        !PlayerFactory.isTestEnvironment) {
      final probeResult = await StreamProbe.proxied().probe(
        url,
        headers: httpHeaders,
      );
      if (_openGeneration != currentGen) return;
      if (!probeResult.isPlayable) {
        if (probeResult == StreamProbeResult.htmlResponse ||
            probeResult == StreamProbeResult.notFound) {
          final message = probeResult.userMessage ?? 'Stream is unavailable.';
          AppLogger.warn('Player', 'Stream probe rejected: ${probeResult.name}');
          state = state.copyWith(isBuffering: false, error: message);
          return;
        }
        AppLogger.warn('Player',
            'Stream probe soft-fail (${probeResult.name}); continuing to player open');
      }
    }

    if (_openGeneration != currentGen) return;

    final media = Media(url, httpHeaders: headers, start: startPosition);
    await player.open(media, play: autoPlay);
    if (_openGeneration != currentGen) return;
    if (!autoPlay) {
      state = state.copyWith(isBuffering: false);
    }
    _recordCurrentHistory();
    AppLogger.info('Player', 'Player open() completed.');
  }

  Future<void> retry() async {
    if (state.mediaUrl != null && state.title != null) {
      await openMedia(
        url: state.mediaUrl!,
        title: state.title!,
        mediaItem: state.mediaItem,
        playable: state.playable,
        httpHeaders: _lastHeaders,
        startPosition: state.position > Duration.zero ? state.position : null,
        seasonNum: state.seasonNum,
        episodeNum: state.episodeNum,
        episodeTitle: state.episodeTitle,
      );
    }
  }

  String? get currentMediaUrl => state.mediaUrl;

  Future<void> play() => player.play();
  Future<void> pause() {
    _recordCurrentHistory();
    return player.pause();
  }
  Future<void> playOrPause() {
    if (state.isPlaying) {
      _recordCurrentHistory();
    }
    return player.playOrPause();
  }
  Future<void> togglePlayPause() => playOrPause();
  Future<void> seek(Duration position, {bool recordHistory = true}) {
    state = state.copyWith(position: position);
    if (recordHistory) {
      // "Start Over" seeks to zero: that reset is intentional and must reach
      // history even though it regresses stored progress.
      _recordCurrentHistory(
        allowProgressRegression: position <= Duration.zero,
      );
    }
    return player.seek(position);
  }
  Future<void> seekBy(Duration delta) {
    var target = state.position + delta;
    if (target < Duration.zero) {
      target = Duration.zero;
    } else if (state.duration > Duration.zero && target > state.duration) {
      target = state.duration;
    }
    return seek(target);
  }
  Future<void> setVolume(double volume) => player.setVolume(volume);
  Future<void> setRate(double rate) async {
    state = state.copyWith(rate: rate);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_ratePrefKey, rate);
    } catch (_) {}
    return player.setRate(rate);
  }

  void minimize() {
    _recordCurrentHistory();
    state = state.copyWith(isMinimized: true);
  }

  void restore() {
    state = state.copyWith(isMinimized: false);
  }

  void setPlayable(PlayableSource? playable) {
    state = state.copyWith(playable: playable);
  }

  void closePlayer() {
    _openGeneration++;
    _bufferingWatchdog?.cancel();
    _recordCurrentHistory();
    state = PlaybackState(
      volume: state.volume,
      rate: state.rate,
      subDelay: state.subDelay,
      subFontSize: state.subFontSize,
      subHasBackground: state.subHasBackground,
    );
    player.stop();
  }

  void recordHistoryOnExit() {
    _recordCurrentHistory();
  }

  Future<void> setAudioTrack(AudioTrack track) async =>
      player.setAudioTrack(track);
  Future<void> setSubtitleTrack(SubtitleTrack track) async =>
      player.setSubtitleTrack(track);

  Future<void> setSubtitleDelay(double delaySeconds) async {
    state = state.copyWith(subDelay: delaySeconds);
    try {
      final platform = player.platform;
      if (platform != null) {
        await (platform as dynamic).setProperty('sub-delay', '$delaySeconds');
      }
    } catch (_) {}
  }

  Timer? _subFontSizeDebounce;

  Future<void> setSubtitleFontSize(double fontSize) async {
    state = state.copyWith(subFontSize: fontSize);
    try {
      final platform = player.platform;
      if (platform != null) {
        await (platform as dynamic).setProperty('sub-font-size', '$fontSize');
      }
      _subFontSizeDebounce?.cancel();
      _subFontSizeDebounce = Timer(const Duration(milliseconds: 300), () async {
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setDouble('fensy_sub_font_size', fontSize);
        } catch (_) {}
      });
    } catch (_) {}
  }

  Future<void> setSubtitleBackground(bool enabled) async {
    state = state.copyWith(subHasBackground: enabled);
    try {
      final platform = player.platform;
      if (platform != null) {
        final color = enabled ? '0.0/0.0/0.0/0.65' : '0.0/0.0/0.0/0.0';
        await (platform as dynamic).setProperty('sub-back-color', color);
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('fensy_sub_has_background', enabled);
    } catch (_) {}
  }

  @override
  void dispose() {
    _bufferingWatchdog?.cancel();
    _subFontSizeDebounce?.cancel();
    try {
      WidgetsBinding.instance.removeObserver(this);
    } catch (_) {}
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    player.dispose();
    super.dispose();
  }
}

final playbackProvider =
    StateNotifierProvider<PlaybackNotifier, PlaybackState>((ref) {
  return PlaybackNotifier(ref: ref);
});
