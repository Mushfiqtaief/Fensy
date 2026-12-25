import 'dart:async';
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

enum DecoderMode { auto, software }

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
  final DecoderMode decoderMode;
  final bool usingSoftwareFallback;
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
    this.decoderMode = DecoderMode.auto,
    this.usingSoftwareFallback = false,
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
    DecoderMode? decoderMode,
    bool? usingSoftwareFallback,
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
      decoderMode: decoderMode ?? this.decoderMode,
      usingSoftwareFallback:
          usingSoftwareFallback ?? this.usingSoftwareFallback,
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
  bool _codecFallbackAttempted = false;
  bool _networkRecoveryAttempted = false;
  bool _sessionForceSoftwareDecode = false;
  Duration? _pendingResumePosition;
  DateTime? _pendingResumeSetAt;

  static const _ratePrefKey = 'fensy_playback_speed';
  static const _decoderPrefKey = 'fensy_decoder_mode';
  static const _lavfReconnectOpts =
      'reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_delay_max=5';
  static final RegExp _percentHexRegex = RegExp(r'%[0-9A-Fa-f]{2}');

  static bool _isNetworkUrl(String url) =>
      url.startsWith('http://') || url.startsWith('https://');

  /// Sanitizes network stream URLs by percent-encoding raw spaces, brackets,
  /// and non-ASCII characters without double-encoding existing `%XX` escapes.
  static String sanitizeStreamUrl(String url) {
    final trimmed = url.trim();
    if (!_isNetworkUrl(trimmed)) {
      return url;
    }
    final hasUnsafeChars = trimmed.contains(' ') ||
        trimmed.contains('[') ||
        trimmed.contains(']') ||
        trimmed.codeUnits.any((c) => c > 0x7F);
    if (!hasUnsafeChars && Uri.tryParse(trimmed) != null) {
      return trimmed;
    }

    final schemeSep = trimmed.indexOf('://');
    if (schemeSep < 0) return trimmed;
    final authorityStart = schemeSep + 3;
    final pathStart = trimmed.indexOf('/', authorityStart);
    final queryStart = trimmed.indexOf('?', authorityStart);
    final hashStart = trimmed.indexOf('#', authorityStart);

    var splitIdx = trimmed.length;
    for (final idx in [pathStart, queryStart, hashStart]) {
      if (idx >= 0 && idx < splitIdx) splitIdx = idx;
    }

    final buf = StringBuffer(trimmed.substring(0, splitIdx));
    final suffix = trimmed.substring(splitIdx);
    var i = 0;
    while (i < suffix.length) {
      final unit = suffix.codeUnitAt(i);
      if (unit == 0x25 /* % */ &&
          i + 2 < suffix.length &&
          _percentHexRegex.hasMatch(suffix.substring(i, i + 3))) {
        buf.write(suffix.substring(i, i + 3));
        i += 3;
        continue;
      }
      if (unit == 0x20 /* space */) {
        buf.write('%20');
      } else if (unit == 0x5B /* [ */) {
        buf.write('%5B');
      } else if (unit == 0x5D /* ] */) {
        buf.write('%5D');
      } else if (unit >= 0xD800 &&
          unit <= 0xDBFF &&
          i + 1 < suffix.length &&
          suffix.codeUnitAt(i + 1) >= 0xDC00 &&
          suffix.codeUnitAt(i + 1) <= 0xDFFF) {
        buf.write(Uri.encodeComponent(suffix.substring(i, i + 2)));
        i += 2;
        continue;
      } else if (unit > 0x7F) {
        buf.write(Uri.encodeComponent(suffix[i]));
      } else {
        buf.writeCharCode(unit);
      }
      i++;
    }
    return buf.toString();
  }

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
      final savedDecoder = prefs.getString(_decoderPrefKey);
      final decoderMode = savedDecoder == 'software'
          ? DecoderMode.software
          : DecoderMode.auto;
      if (mounted &&
          (savedSubSize != null ||
              savedSubBg != null ||
              savedDecoder != null)) {
        state = state.copyWith(
          subFontSize: savedSubSize ?? state.subFontSize,
          subHasBackground: savedSubBg ?? state.subHasBackground,
          decoderMode: decoderMode,
        );
      }
      if (mounted && decoderMode == DecoderMode.software) {
        try {
          await (player.platform as dynamic)?.setProperty('hwdec', 'no');
        } catch (_) {}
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

  /// Returns true when [raw] indicates a video/audio codec or hardware
  /// decoder initialization failure rather than a network/HTML portal error.
  static bool isCodecOrDecoderError(String raw) {
    final lower = raw.toLowerCase();
    return lower.contains('could not open codec') ||
        lower.contains('hwdec') ||
        lower.contains('mediacodec') ||
        lower.contains('d3d11') ||
        lower.contains('dxva') ||
        lower.contains('vdpau') ||
        lower.contains('vaapi') ||
        lower.contains('failed to initialize decoder') ||
        lower.contains('no video decoder') ||
        lower.contains('error while decoding') ||
        lower.contains('decoder failed') ||
        lower.contains('unsupported codec');
  }

  /// Returns true when [raw] looks like a transient network or transport error
  /// that may succeed after verifying proxy health and reconnecting once.
  static bool isNetworkOrIoError(String raw) {
    final lower = raw.toLowerCase();
    return lower.contains('timed out') ||
        lower.contains('timeout') ||
        lower.contains('i/o error') ||
        lower.contains('connection reset') ||
        lower.contains('connection refused') ||
        lower.contains('broken pipe') ||
        lower.contains('end of file') ||
        lower.contains('failed to open') ||
        lower.contains('tls') ||
        lower.contains('ssl') ||
        lower.contains('network') ||
        lower.contains('server returned 5');
  }

  /// Turns raw libmpv/ffmpeg strings into text a user can act on.
  static String friendlyPlaybackError(
    String raw, {
    bool softwareFallbackFailed = false,
  }) {
    final lower = raw.toLowerCase();
    if (lower.contains('404') || lower.contains('not found')) {
      return 'The file no longer exists on the server (HTTP 404).';
    }
    if (isCodecOrDecoderError(raw)) {
      if (softwareFallbackFailed) {
        return 'Unable to decode this video format even in software mode. '
            'Try another stream or mirror.';
      }
      return 'Video decoder error. Switching to Software Decoder may fix playback.';
    }
    if (lower.contains('plaintext playlist') ||
        lower.contains('unknown format') ||
        lower.contains('unrecognized file format') ||
        lower.contains('failed to recognize file format')) {
      return 'The source returned a web page instead of a video. '
          'Your proxy node is probably not peered with the media server — '
          'switch nodes under Settings > Proxies and retry.';
    }
    if (lower.contains('401') || lower.contains('403')) {
      return 'The media server refused the request. '
          'Try another proxy node under Settings > Proxies.';
    }
    if (isNetworkOrIoError(raw)) {
      return 'The media server timed out. Switch proxy nodes under '
          'Settings > Proxies and retry.';
    }
    return 'Playback error: $raw';
  }

  void _checkPendingResumePosition(Duration pos) {
    final target = _pendingResumePosition;
    final setAt = _pendingResumeSetAt;
    if (target == null || setAt == null) return;
    if (DateTime.now().difference(setAt) > const Duration(seconds: 8)) {
      _pendingResumePosition = null;
      _pendingResumeSetAt = null;
      return;
    }
    if (state.duration <= Duration.zero) return;
    if (pos < target - const Duration(seconds: 5) &&
        pos < const Duration(seconds: 3)) {
      _pendingResumePosition = null;
      _pendingResumeSetAt = null;
      if (target < state.duration - const Duration(seconds: 2)) {
        AppLogger.info(
          'Player',
          'Re-applying resume seek to $target after surface attach reset',
        );
        unawaited(player.seek(target));
      }
    } else if (pos >= target - const Duration(seconds: 5)) {
      _pendingResumePosition = null;
      _pendingResumeSetAt = null;
    }
  }

  void _armBufferingWatchdog() {
    _bufferingWatchdog?.cancel();
    _bufferingWatchdog = Timer(const Duration(seconds: 20), () {
      if (!mounted || !state.isBuffering || !state.isPlaying) return;
      final url = state.mediaUrl;
      if (!_networkRecoveryAttempted && url != null && _isNetworkUrl(url)) {
        _networkRecoveryAttempted = true;
        AppLogger.warn(
          'Player',
          'Playback stalled for 20s; verifying proxy and auto-reconnecting once',
        );
        unawaited(_recoverStream(ensureProxy: true));
        return;
      }
      state = state.copyWith(
        isBuffering: false,
        error:
            'Playback stalled: server timed out. Check your connection or try another stream/proxy node.',
      );
    });
  }

  Future<void> _recoverStream({
    bool forceSoftware = false,
    bool ensureProxy = false,
  }) async {
    final url = state.mediaUrl;
    final title = state.title;
    if (url == null || title == null) return;
    final mediaItem = state.mediaItem;
    final playable = state.playable;
    final headers = _lastHeaders;
    final position = state.position;
    final seasonNum = state.seasonNum;
    final episodeNum = state.episodeNum;
    final episodeTitle = state.episodeTitle;
    final gen = _openGeneration;

    if (forceSoftware) {
      _sessionForceSoftwareDecode = true;
    }

    if (ensureProxy && !PlayerFactory.isTestEnvironment) {
      await MihomoController.instance.ensureHealthy().catchError((_) => false);
    }

    if (!mounted || _openGeneration != gen || state.mediaUrl != url) return;

    await openMedia(
      url: url,
      title: title,
      mediaItem: mediaItem,
      playable: playable,
      httpHeaders: headers,
      startPosition:
          (mediaItem?.type == MediaType.live || position <= Duration.zero)
              ? null
              : position,
      seasonNum: seasonNum,
      episodeNum: episodeNum,
      episodeTitle: episodeTitle,
      isRecovery: true,
    );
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
        _checkPendingResumePosition(pos);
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
        if (clearStuckBuffer) {
          _bufferingWatchdog?.cancel();
        }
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
        _checkPendingResumePosition(state.position);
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
        if (!playing) {
          _bufferingWatchdog?.cancel();
          state = state.copyWith(isPlaying: false, isBuffering: false);
        } else {
          state = state.copyWith(isPlaying: true);
          if (state.isBuffering) {
            _armBufferingWatchdog();
          }
        }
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

        if (isCodecOrDecoderError(err) &&
            state.decoderMode != DecoderMode.software &&
            !_sessionForceSoftwareDecode &&
            !_codecFallbackAttempted) {
          _codecFallbackAttempted = true;
          _sessionForceSoftwareDecode = true;
          state = state.copyWith(
            usingSoftwareFallback: true,
            isBuffering: true,
            clearError: true,
          );
          AppLogger.warn(
            'Player',
            'Hardware decoder failed ($err); retrying with software decoder (hwdec=no)',
          );
          unawaited(_recoverStream(forceSoftware: true));
          return;
        }

        if (isNetworkOrIoError(err) &&
            !_networkRecoveryAttempted &&
            _isNetworkUrl(state.mediaUrl!)) {
          _networkRecoveryAttempted = true;
          state = state.copyWith(isBuffering: true, clearError: true);
          AppLogger.warn(
            'Player',
            'Transient network error ($err); verifying proxy and auto-reconnecting once',
          );
          unawaited(_recoverStream(ensureProxy: true));
          return;
        }

        state = state.copyWith(
          isBuffering: false,
          error: friendlyPlaybackError(
            err,
            softwareFallbackFailed: _sessionForceSoftwareDecode ||
                state.decoderMode == DecoderMode.software,
          ),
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
      _armBufferingWatchdog();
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
    bool isRecovery = false,
  }) async {
    final currentGen = ++_openGeneration;
    _bufferingWatchdog?.cancel();

    final sanitizedUrl = sanitizeStreamUrl(url);
    final effectiveItem = mediaItem ?? state.mediaItem;

    if (!isRecovery) {
      _codecFallbackAttempted = false;
      _networkRecoveryAttempted = false;
      _sessionForceSoftwareDecode = false;
    }

    if (startPosition != null &&
        startPosition > const Duration(seconds: 2) &&
        effectiveItem?.type != MediaType.live) {
      _pendingResumePosition = startPosition;
      _pendingResumeSetAt = DateTime.now();
    } else {
      _pendingResumePosition = null;
      _pendingResumeSetAt = null;
    }

    // Flush any pending progress for previously playing media before switching streams
    if (!isRecovery &&
        state.mediaItem != null &&
        state.mediaUrl != null &&
        state.duration > Duration.zero) {
      _recordCurrentHistory();
    }

    _lastHeaders = httpHeaders;
    state = state.copyWith(
      title: title,
      mediaUrl: sanitizedUrl,
      mediaItem: effectiveItem,
      playable: playable ?? state.playable,
      position: startPosition ?? Duration.zero,
      duration: Duration.zero,
      buffer: Duration.zero,
      tracks: const Tracks(),
      track: const Track(),
      subDelay: isRecovery ? state.subDelay : 0.0,
      isCompleted: false,
      isBuffering: true,
      clearError: true,
      isMinimized: false,
      usingSoftwareFallback: isRecovery ? state.usingSoftwareFallback : false,
      seasonNum: seasonNum,
      episodeNum: episodeNum,
      episodeTitle: episodeTitle,
    );

    // Stop existing playback so stale position ticks do not overwrite new media state
    try {
      await player.stop();
    } catch (_) {}

    AppLogger.info('Player',
        'Preparing playback for: $sanitizedUrl ${startPosition != null ? "(start: $startPosition)" : ""}${isRecovery ? " (recovery)" : ""}');

    final isNetworkUrl = _isNetworkUrl(sanitizedUrl);
    final lowerUrl = sanitizedUrl.toLowerCase();
    final isAdaptiveManifest = lowerUrl.contains('.m3u8');
    final isLiveStream = effectiveItem?.type == MediaType.live ||
        isAdaptiveManifest ||
        lowerUrl.endsWith('.ts');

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
        await (platform as dynamic).setProperty('tls-verify', 'no');
        await (platform as dynamic).setProperty(
          'network-timeout',
          isLiveStream ? '20' : '30',
        );
        await (platform as dynamic).setProperty(
          'demuxer-readahead-secs',
          isLiveStream ? '8' : '25',
        );
        await (platform as dynamic).setProperty(
          'demuxer-max-bytes',
          isLiveStream ? '24000000' : '64000000',
        );
        await (platform as dynamic).setProperty(
          'demuxer-max-back-bytes',
          isLiveStream ? '8000000' : '32000000',
        );
        if (isNetworkUrl) {
          await (platform as dynamic)
              .setProperty('stream-lavf-o', _lavfReconnectOpts);
          await (platform as dynamic)
              .setProperty('demuxer-lavf-o', _lavfReconnectOpts);
          if (isAdaptiveManifest) {
            await (platform as dynamic).setProperty('hls-bitrate', 'max');
          }
        } else {
          await (platform as dynamic).setProperty('stream-lavf-o', '');
          await (platform as dynamic).setProperty('demuxer-lavf-o', '');
        }
        final useSoftware = state.decoderMode == DecoderMode.software ||
            _sessionForceSoftwareDecode;
        await (platform as dynamic)
            .setProperty('hwdec', useSoftware ? 'no' : 'auto-safe');
        await (platform as dynamic)
            .setProperty('audio-pitch-correction', 'yes');
        await (platform as dynamic)
            .setProperty('audio-normalize-downmix', 'yes');
        await (platform as dynamic).setProperty('ad-lavc-downmix', 'yes');
        await (platform as dynamic)
            .setProperty('demuxer-mkv-subtitle-preroll', 'yes');
        await (platform as dynamic).setProperty('sub-fix-timing', 'yes');
        await (platform as dynamic)
            .setProperty('sub-codepage', 'utf8:cp1252');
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

    final uri = Uri.tryParse(sanitizedUrl);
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
    // Skip pre-flight Range probe on adaptive manifests (.m3u8) and recoveries.
    if (isNetworkUrl &&
        !isAdaptiveManifest &&
        !isRecovery &&
        !PlayerFactory.isTestEnvironment) {
      final probeResult = await StreamProbe.proxied().probe(
        sanitizedUrl,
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

    final media =
        Media(sanitizedUrl, httpHeaders: headers, start: startPosition);
    await player.open(media, play: autoPlay);
    if (_openGeneration != currentGen) return;
    if (!autoPlay) {
      state = state.copyWith(isBuffering: false);
    }
    _recordCurrentHistory();
    AppLogger.info('Player', 'Player open() completed.');
  }

  Future<void> retry() async {
    final url = state.mediaUrl;
    final title = state.title;
    if (url == null || title == null) return;
    if (_isNetworkUrl(url) && !PlayerFactory.isTestEnvironment) {
      await MihomoController.instance.ensureHealthy().catchError((_) => false);
    }
    final isLive = state.mediaItem?.type == MediaType.live;
    await openMedia(
      url: url,
      title: title,
      mediaItem: state.mediaItem,
      playable: state.playable,
      httpHeaders: _lastHeaders,
      startPosition:
          (!isLive && state.position > Duration.zero) ? state.position : null,
      seasonNum: state.seasonNum,
      episodeNum: state.episodeNum,
      episodeTitle: state.episodeTitle,
      isRecovery: false,
    );
  }

  Future<void> setDecoderMode(DecoderMode mode) async {
    _codecFallbackAttempted = false;
    _sessionForceSoftwareDecode = false;
    state = state.copyWith(
      decoderMode: mode,
      usingSoftwareFallback: false,
      clearError: true,
    );
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _decoderPrefKey,
        mode == DecoderMode.software ? 'software' : 'auto',
      );
    } catch (_) {}
    try {
      await (player.platform as dynamic)?.setProperty(
        'hwdec',
        mode == DecoderMode.software ? 'no' : 'auto-safe',
      );
    } catch (_) {}
    final url = state.mediaUrl;
    final title = state.title;
    if (url != null && title != null) {
      final isLive = state.mediaItem?.type == MediaType.live;
      await openMedia(
        url: url,
        title: title,
        mediaItem: state.mediaItem,
        playable: state.playable,
        httpHeaders: _lastHeaders,
        startPosition: (!isLive && state.position > Duration.zero)
            ? state.position
            : null,
        seasonNum: state.seasonNum,
        episodeNum: state.episodeNum,
        episodeTitle: state.episodeTitle,
        isRecovery: false,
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
    _pendingResumePosition = null;
    _pendingResumeSetAt = null;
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
    _pendingResumePosition = null;
    _pendingResumeSetAt = null;
    _codecFallbackAttempted = false;
    _networkRecoveryAttempted = false;
    _sessionForceSoftwareDecode = false;
    _recordCurrentHistory();
    state = PlaybackState(
      volume: state.volume,
      rate: state.rate,
      subDelay: state.subDelay,
      subFontSize: state.subFontSize,
      subHasBackground: state.subHasBackground,
      decoderMode: state.decoderMode,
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
