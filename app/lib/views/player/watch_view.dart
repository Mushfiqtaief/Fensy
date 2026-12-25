import 'dart:async';
import 'dart:io' show Platform, File;
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:window/window.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/catalog/media_badge_formatter.dart';
import 'package:fensy/catalog/metadata_resolver.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/widgets/media_card.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/player_factory.dart';
import 'package:fensy/player/ui/subtitle_settings_sheet.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/models/playable_source.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/downloads/downloads_state.dart';

class WatchView extends ConsumerStatefulWidget {
  final MediaItem item;
  final String? initialStreamUrl;
  final Duration? initialResumePosition;
  final int? initialSeasonNum;
  final int? initialEpisodeNum;

  const WatchView({
    super.key,
    required this.item,
    this.initialStreamUrl,
    this.initialResumePosition,
    this.initialSeasonNum,
    this.initialEpisodeNum,
  });

  static Future<void> push(
    BuildContext context,
    MediaItem item, {
    String? initialStreamUrl,
    Duration? initialResumePosition,
    int? initialSeasonNum,
    int? initialEpisodeNum,
  }) {
    return Navigator.of(context).push(
      PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) => WatchView(
          item: item,
          initialStreamUrl: initialStreamUrl,
          initialResumePosition: initialResumePosition,
          initialSeasonNum: initialSeasonNum,
          initialEpisodeNum: initialEpisodeNum,
        ),
        transitionDuration: context.motionDuration(kMotionSmooth),
        reverseTransitionDuration: context.motionDuration(
          const Duration(milliseconds: 240),
        ),
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          final curved = CurvedAnimation(
            parent: animation,
            curve: kEaseOutStrong,
            reverseCurve: kEaseInFast,
          );
          return FadeTransition(
            opacity: CurvedAnimation(
              parent: animation,
              curve: const Interval(0.0, 0.7, curve: Curves.easeOut),
              reverseCurve: const Interval(0.3, 1.0, curve: Curves.easeIn),
            ),
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0.0, 0.10),
                end: Offset.zero,
              ).animate(curved),
              child: ScaleTransition(
                alignment: Alignment.bottomCenter,
                scale: Tween<double>(begin: 0.95, end: 1.0).animate(curved),
                child: child,
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  ConsumerState<WatchView> createState() => _WatchViewState();
}

class _WatchSeekIntent extends Intent {
  final Duration delta;
  const _WatchSeekIntent(this.delta);
}

class _WatchVolumeIntent extends Intent {
  final double delta;
  const _WatchVolumeIntent(this.delta);
}

class _WatchPlayPauseIntent extends Intent {
  const _WatchPlayPauseIntent();
}

class _WatchMuteIntent extends Intent {
  const _WatchMuteIntent();
}

class _WatchFullscreenIntent extends Intent {
  const _WatchFullscreenIntent();
}

class _WatchTheaterIntent extends Intent {
  const _WatchTheaterIntent();
}

class _WatchViewState extends ConsumerState<WatchView> {
  PlayableSource? _playable;
  bool _loading = true;
  String? _error;
  int _selectedSeasonIndex = 0;
  String? _currentSubjectId;
  PlayableEpisode? _playingEpisode;
  String? _activeStreamUrl;
  String? _activeTitle;
  bool _isFullscreen = false;
  bool _isTheaterMode = false;
  bool _isPipMode = false;
  Rect? _restoreBounds;
  bool _isSynopsisExpanded = false;
  Timer? _autoNextTimer;
  int _autoNextSeconds = 5;
  bool _isAutoNextActive = false;
  bool _autoNextCancelled = false;
  int _playStreamSequence = 0;
  double? _preMuteVolume;
  String _queueEpisodeFilter = '';
  BoxFit _videoFit = BoxFit.contain;
  ImdbMetadata? _imdbMetadata;
  List<MediaItem> _moreLikeThisItems = [];

  static final RegExp _bracketTagRegex = RegExp(r'\[.*?\]');
  static final RegExp _seasonTagRegex = RegExp(
    r'\b(s\d+(-s?\d+)?|season\s*\d+|complete\s*series|all\s*seasons?)\b',
    caseSensitive: false,
  );
  static final RegExp _multiSpaceRegex = RegExp(r'\s+');

  String get _cleanDisplayTitle {
    var t = widget.item.title;
    t = t.replaceAll(_bracketTagRegex, ' ');
    t = t.replaceAll(_seasonTagRegex, ' ');
    t = t.replaceAll(_multiSpaceRegex, ' ').trim();
    return t.isNotEmpty ? t : widget.item.title;
  }

  Future<void> _togglePipMode() async {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) return;
    if (_isPipMode) {
      try {
        await desktopWindow.setAlwaysOnTop(false);
        if (_restoreBounds != null) {
          await desktopWindow.setBounds(
            position: _restoreBounds!.topLeft,
            size: _restoreBounds!.size,
          );
        }
      } catch (_) {}
      if (mounted) setState(() => _isPipMode = false);
    } else {
      try {
        if (_isFullscreen) {
          _toggleFullscreen(false);
        }
        _restoreBounds = await desktopWindow.getBounds();
        const pipWidth = 384.0;
        const pipHeight = 216.0; // 16:9

        await desktopWindow.setAlwaysOnTop(true);
        await desktopWindow.setSize(const Size(pipWidth, pipHeight));
        await desktopWindow.setAlignment(Alignment.bottomRight);
        if (mounted) setState(() => _isPipMode = true);
      } catch (_) {
        await desktopWindow.setAlwaysOnTop(true);
        if (mounted) setState(() => _isPipMode = true);
      }
    }
  }

  void _cycleVideoFit() {
    setState(() {
      if (_videoFit == BoxFit.contain) {
        _videoFit = BoxFit.cover;
      } else if (_videoFit == BoxFit.cover) {
        _videoFit = BoxFit.fill;
      } else {
        _videoFit = BoxFit.contain;
      }
    });
    final label = switch (_videoFit) {
      BoxFit.cover => 'Aspect Ratio: Crop / Zoom',
      BoxFit.fill => 'Aspect Ratio: Stretch',
      _ => 'Aspect Ratio: Original Fit',
    };
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(label),
        duration: const Duration(seconds: 1),
      ),
    );
  }

  final _embeddedControlsKey = GlobalKey<_WatchPlayerControlsState>();
  final _fullscreenControlsKey = GlobalKey<_WatchPlayerControlsState>();

  _WatchPlayerControlsState? get _activeControls => _isFullscreen
      ? _fullscreenControlsKey.currentState
      : _embeddedControlsKey.currentState;

  String? _currentPluginId;

  ContentSource? get _effectiveSource =>
      PluginManager.instance.getSource(_currentPluginId ?? widget.item.pluginId) ??
      ref.read(primarySourceProvider) ??
      ref.read(activeSourceProvider);

  String get _sourceName {
    return _effectiveSource?.manifest.name ?? 'Circle FTP';
  }

  bool _isEpisodePlaying(PlayableEpisode ep) {
    if (_playingEpisode != null) {
      if (identical(ep, _playingEpisode)) return true;
      if (_playingEpisode!.seasonNum != null &&
          ep.seasonNum != null &&
          _playingEpisode!.episodeNum != null &&
          ep.episodeNum != null) {
        return _playingEpisode!.seasonNum == ep.seasonNum &&
            _playingEpisode!.episodeNum == ep.episodeNum;
      }
    }
    if (_activeStreamUrl == null || _activeStreamUrl!.isEmpty) return false;
    if (ep.link.isNotEmpty && _activeStreamUrl == ep.link) {
      return true;
    }
    final downloads = ref.read(downloadsProvider);
    final match = downloads.where((t) {
      if (t.localFilePath == _activeStreamUrl || t.url == _activeStreamUrl) {
        if (ep.link.isNotEmpty && t.url == ep.link) {
          return true;
        }
        if (t.seasonNum != null &&
            t.seasonNum == ep.seasonNum &&
            t.episodeNum != null &&
            t.episodeNum == ep.episodeNum) {
          return true;
        }
      }
      return false;
    }).firstOrNull;
    return match != null;
  }

  PlayableEpisode? get _activeEpisode {
    if (_playable == null || _activeStreamUrl == null) {
      final downloads = ref.read(downloadsProvider);
      final task = downloads.where((t) =>
          t.localFilePath == _activeStreamUrl || t.url == _activeStreamUrl).firstOrNull;
      if (task != null) {
        return PlayableEpisode(
          title: task.episodeTitle ?? task.title,
          link: task.url,
          seasonNum: task.seasonNum,
          episodeNum: task.episodeNum,
        );
      }
      return null;
    }
    for (final s in _playable!.seasons) {
      for (final ep in s.episodes) {
        if (_isEpisodePlaying(ep)) {
          return ep;
        }
      }
    }
    // Resilient fallback when a series is active: return current season's active/first episode
    if (_playable!.seasons.isNotEmpty) {
      final s = _playable!.seasons[
          _selectedSeasonIndex.clamp(0, _playable!.seasons.length - 1)];
      if (s.episodes.isNotEmpty) {
        return s.episodes.first;
      }
    }
    return null;
  }

  PlayableEpisode? get _nextEpisode {
    if (_playable == null || _playable!.isMovie || _playable!.seasons.isEmpty) {
      return null;
    }
    final seasons = _playable!.seasons;
    final currentSeason =
        seasons[_selectedSeasonIndex.clamp(0, seasons.length - 1)];
    final episodes = currentSeason.episodes;
    final currentIndex = episodes.indexWhere(_isEpisodePlaying);
    if (currentIndex >= 0 && currentIndex + 1 < episodes.length) {
      return episodes[currentIndex + 1];
    }
    return null;
  }

  static const MethodChannel _nativeChannel = MethodChannel('me.fensy.app/native');
  ProviderSubscription<bool>? _keepScreenSub;

  static void _setKeepScreenOn(bool enable) {
    if (!Platform.isAndroid) return;
    unawaited(
      _nativeChannel
          .invokeMethod<void>('setKeepScreenOn', {'enable': enable})
          .catchError((_) {}),
    );
  }

  @override
  void initState() {
    super.initState();
    _resolveAndAutoPlay();
    if (widget.item.type != MediaType.live) {
      _fetchImdbAndRecommendations();
    }
    if (Platform.isAndroid) {
      _setKeepScreenOn(true);
      _keepScreenSub = ref.listenManual<bool>(
        playbackProvider.select((s) => s.isPlaying || s.isBuffering),
        (prev, active) => _setKeepScreenOn(active),
      );
      try {
        VolumeController.instance.showSystemUI = false;
        VolumeController.instance.addListener((vol) {
          if (!mounted) return;
          final percent = (vol * 100.0).clamp(0.0, 100.0);
          _fullscreenControlsKey.currentState?.showVolumeHud(percent);
          _embeddedControlsKey.currentState?.showVolumeHud(percent);
        }, fetchInitialVolume: false);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _autoNextTimer?.cancel();
    _keepScreenSub?.close();
    _setKeepScreenOn(false);
    if (_isPipMode &&
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      try {
        desktopWindow.setAlwaysOnTop(false);
        if (_restoreBounds != null) {
          desktopWindow.setBounds(
            position: _restoreBounds!.topLeft,
            size: _restoreBounds!.size,
          );
        }
      } catch (_) {}
    }
    if (Platform.isAndroid) {
      try {
        VolumeController.instance.showSystemUI = true;
        VolumeController.instance.removeListener();
      } catch (_) {}
    }
    try {
      ref.read(playbackProvider.notifier).recordHistoryOnExit();
    } catch (_) {}
    SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  void _startAutoNextCountdown() {
    _autoNextTimer?.cancel();
    setState(() {
      _autoNextSeconds = 5;
      _isAutoNextActive = true;
    });
    _autoNextTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_autoNextSeconds <= 1) {
        timer.cancel();
        setState(() => _isAutoNextActive = false);
        if (_nextEpisode != null) {
          _playStream(
            _nextEpisode!.link,
            _nextEpisode!.title,
            episode: _nextEpisode,
          );
        }
      } else {
        setState(() => _autoNextSeconds--);
      }
    });
  }

  void _cancelAutoNext() {
    _autoNextTimer?.cancel();
    setState(() {
      _isAutoNextActive = false;
      _autoNextCancelled = true;
    });
  }

  void _syncActiveSeasonIndex() {
    if (_playable == null) return;
    if (_activeStreamUrl == null && _playingEpisode == null) return;
    for (var i = 0; i < _playable!.seasons.length; i++) {
      if (_playable!.seasons[i].episodes.any(_isEpisodePlaying)) {
        _selectedSeasonIndex = i;
        break;
      }
    }
  }

  Future<void> _resolveAndAutoPlay() async {
    _currentSubjectId = widget.item.id;
    final playback = ref.read(playbackProvider);
    final notifier = ref.read(playbackProvider.notifier);
    final source = _effectiveSource;

    // If stream is already playing for this exact media item, restore without restarting
    final isAlreadyPlayingThisItem = playback.mediaUrl != null &&
        playback.mediaItem?.id == widget.item.id;

    if (isAlreadyPlayingThisItem) {
      _activeStreamUrl = playback.mediaUrl;
      _activeTitle = playback.title ?? widget.item.title;
      _loading = false;
      if (playback.playable != null) {
        setState(() {
          _playable = playback.playable;
          _syncActiveSeasonIndex();
        });
        return;
      }
      if (PlayerFactory.isTestEnvironment) {
        return;
      }
    }

    // 1. If initialStreamUrl is provided directly (e.g. from Continue Watching or Downloads),
    //    play immediately only for verified local files, test environment, or when no source exists.
    //    A stored local path whose file was deleted must not poison playback:
    //    fall through to live resolution so the stream still works.
    var initialUrl = widget.initialStreamUrl;
    if (initialUrl != null &&
        initialUrl.isNotEmpty &&
        !initialUrl.startsWith('http') &&
        !File(initialUrl).existsSync()) {
      AppLogger.warn(
        'Player',
        'Continue Watching local file missing ($initialUrl); falling back to stream',
      );
      initialUrl = null;
    }
    final isLocalInitialFile = initialUrl != null &&
        initialUrl.isNotEmpty &&
        !initialUrl.startsWith('http') &&
        File(initialUrl).existsSync();
    if (initialUrl != null &&
        initialUrl.isNotEmpty &&
        (isLocalInitialFile ||
            PlayerFactory.isTestEnvironment ||
            source == null)) {
      if (mounted) {
        setState(() => _loading = false);
      }
      if (!isAlreadyPlayingThisItem) {
        Future.microtask(() {
          if (mounted) {
            _playStream(
              initialUrl!,
              widget.item.title,
              resumePositionOverride: widget.initialResumePosition,
            );
          }
        });
      }
      if (PlayerFactory.isTestEnvironment) {
        return;
      }
    }

    if (PlayerFactory.isTestEnvironment) {
      if (mounted) {
        setState(() => _loading = false);
      }
      return;
    }

    // 2. Resolve complete series catalog & seasons via active plugin
    if (source != null) {
      try {
        final playable = await source.resolve(widget.item.id);
        if (mounted) {
          setState(() {
            _playable = playable;
            _syncActiveSeasonIndex();
            _loading = false;
          });
          notifier.setPlayable(playable);

          // Auto-play movie, Live TV channel, or target episode immediately if not already playing
          if (!isAlreadyPlayingThisItem && !isLocalInitialFile) {
            if (playable.directUrl != null &&
                playable.directUrl!.isNotEmpty &&
                (playable.isMovie || playable.seasons.isEmpty)) {
              _playStream(
                playable.directUrl!,
                widget.item.title,
                resumePositionOverride: widget.initialResumePosition,
              );
            } else if (playable.seasons.isNotEmpty) {
              int targetSeasonIndex = 0;
              if (widget.initialSeasonNum != null) {
                final matchIdx = playable.seasons.indexWhere((s) {
                  if (s.episodes.isNotEmpty &&
                      s.episodes.first.seasonNum == widget.initialSeasonNum) {
                    return true;
                  }
                  final sNum = int.tryParse(
                      s.seasonName.replaceAll(RegExp(r'[^0-9]'), ''));
                  return sNum == widget.initialSeasonNum;
                });
                if (matchIdx >= 0) targetSeasonIndex = matchIdx;
              } else {
                final seasonMatch = RegExp(r'(?:S|Season\s*)(\d+)',
                        caseSensitive: false)
                    .firstMatch(widget.item.title);
                if (seasonMatch != null) {
                  final targetNum = int.tryParse(seasonMatch.group(1)!);
                  if (targetNum != null) {
                    final matchIdx = playable.seasons.indexWhere((s) {
                      final sNum = int.tryParse(
                          s.seasonName.replaceAll(RegExp(r'[^0-9]'), ''));
                      return sNum == targetNum;
                    });
                    if (matchIdx >= 0) targetSeasonIndex = matchIdx;
                  }
                }
              }
              _selectedSeasonIndex = targetSeasonIndex;
              final targetSeason = playable.seasons[targetSeasonIndex];
              if (targetSeason.episodes.isNotEmpty) {
                final ep = (widget.initialEpisodeNum != null
                        ? targetSeason.episodes
                            .where((e) =>
                                e.episodeNum == widget.initialEpisodeNum)
                            .firstOrNull
                        : null) ??
                    targetSeason.episodes.first;
                _playStream(
                  ep.link,
                  ep.title,
                  episode: ep,
                  resumePositionOverride: widget.initialResumePosition,
                );
              }
            }
          }
          if (mounted) setState(() {});
        }
      } catch (e) {
        AppLogger.warn('Player', 'Resolve failed for ${widget.item.id}: $e');
        if (mounted) {
          if (!isAlreadyPlayingThisItem &&
              !isLocalInitialFile &&
              initialUrl != null &&
              initialUrl.isNotEmpty) {
            setState(() => _loading = false);
            _playStream(
              initialUrl,
              widget.item.title,
              resumePositionOverride: widget.initialResumePosition,
            );
          } else {
            setState(() {
              _loading = false;
              if (!isAlreadyPlayingThisItem &&
                  (initialUrl == null || initialUrl.isEmpty)) {
                _error = 'Could not reach the source to load this title. '
                    'Check your connection or switch proxy nodes under '
                    'Settings > Proxies, then retry.';
              }
            });
          }
        }
      }
    } else {
      if (mounted &&
          !isAlreadyPlayingThisItem &&
          (initialUrl == null || initialUrl.isEmpty)) {
        setState(() {
          _loading = false;
          _error = 'No active source selected.';
        });
      }
    }

    // 3. If offline or remote resolve failed/empty, construct series from downloaded episodes!
    if ((_playable == null || _playable!.seasons.isEmpty) && mounted) {
      final downloads = ref.read(downloadsProvider);
      final seriesDownloads = downloads.where((t) =>
          t.canonicalMediaId == widget.item.id &&
          t.isCompleted &&
          t.localFilePath != null &&
          File(t.localFilePath!).existsSync()).toList();

      if (seriesDownloads.isNotEmpty) {
        final seasonMap = <int, List<PlayableEpisode>>{};
        for (final t in seriesDownloads) {
          final sNum = t.seasonNum ?? 1;
          final epNum = t.episodeNum ?? 1;
          final epTitle = t.episodeTitle ?? t.title;
          seasonMap.putIfAbsent(sNum, () => []).add(
            PlayableEpisode(
              title: epTitle,
              link: t.localFilePath!,
              seasonNum: sNum,
              episodeNum: epNum,
            ),
          );
        }

        final seasons = seasonMap.entries.map((entry) {
          entry.value.sort((a, b) =>
              (a.episodeNum ?? 0).compareTo(b.episodeNum ?? 0));
          return PlayableSeason(
            seasonName: 'Season ${entry.key}',
            episodes: entry.value,
          );
        }).toList()
          ..sort((a, b) => a.seasonName.compareTo(b.seasonName));

        if (seasons.isNotEmpty) {
          final offlinePlayable = PlayableSource(
            title: widget.item.title,
            isMovie: widget.item.type == MediaType.movie,
            seasons: seasons,
          );
          setState(() {
            _playable = offlinePlayable;
            _syncActiveSeasonIndex();
            _loading = false;
          });
          notifier.setPlayable(offlinePlayable);
        }
      }
    }
  }

  Future<void> _fetchImdbAndRecommendations() async {
    // 1. Immediately hydrate UI from pre-enriched offline SQLite IMDb columns if available
    final item = widget.item;
    final hasOfflineImdb = (item.imdbId != null && item.imdbId!.isNotEmpty) ||
        item.rating != null ||
        item.directors.isNotEmpty ||
        item.cast.isNotEmpty;
    if (hasOfflineImdb && mounted) {
      setState(() {
        _imdbMetadata = ImdbMetadata(
          imdbId: item.imdbId ?? '',
          title: item.title,
          year: item.year,
          rating: item.rating,
          genres: item.genres != null && item.genres!.isNotEmpty
              ? item.genres!
                  .split(RegExp(r'[,/|]+'))
                  .map((e) => e.trim())
                  .where((e) => e.isNotEmpty)
                  .toList()
              : const [],
          directors: item.directors,
          cast: item.cast,
          synopsis: item.synopsis,
        );
      });
    }

    // 2. Only hit live Cinemeta over network when cast/directors/synopsis are missing
    final needsRemoteCinemeta = item.directors.isEmpty ||
        item.cast.isEmpty ||
        (item.synopsis == null || item.synopsis!.trim().isEmpty) ||
        item.rating == null ||
        item.rating == 0.0;
    if (needsRemoteCinemeta) {
      try {
        final meta = await MetadataResolver.instance.resolveMetadata(
          item.title,
          type: item.type,
          year: int.tryParse(item.year ?? ''),
          knownImdbId: item.imdbId,
        );
        if (mounted && meta != null) {
          setState(() => _imdbMetadata = meta);
        }
      } catch (_) {}
    }

    try {
      final localIndex = ref.read(localIndexServiceProvider);
      if (localIndex.isReady) {
        final rel = await localIndex.getRelatedItems(item.id, count: 8);
        if (mounted && rel.isNotEmpty) {
          setState(() => _moreLikeThisItems = rel);
        }
      }
    } catch (_) {}
  }

  Future<void> _playStream(
    String streamUrl,
    String title, {
    PlayableEpisode? episode,
    Duration? resumePositionOverride,
  }) async {
    final seq = ++_playStreamSequence;
    _autoNextTimer?.cancel();
    final notifier = ref.read(playbackProvider.notifier);
    final downloads = ref.read(downloadsProvider);

    PlayableEpisode? activeEpisode = episode;
    if (activeEpisode == null && _playable != null) {
      for (final s in _playable!.seasons) {
        for (final ep in s.episodes) {
          if ((ep.link.isNotEmpty && ep.link == streamUrl) ||
              _isEpisodePlaying(ep)) {
            activeEpisode = ep;
            break;
          }
        }
        if (activeEpisode != null) break;
      }
    }
    _playingEpisode = activeEpisode;

    // If stream is a remote URL but already downloaded locally, switch to fast offline file
    final downloaded = downloads.where((t) {
      if (!t.isCompleted ||
          t.localFilePath == null ||
          !File(t.localFilePath!).existsSync()) {
        return false;
      }
      if (streamUrl.isNotEmpty &&
          (t.url == streamUrl || t.localFilePath == streamUrl)) {
        return true;
      }
      if (t.canonicalMediaId == widget.item.id &&
          activeEpisode != null &&
          activeEpisode.seasonNum != null &&
          activeEpisode.episodeNum != null &&
          t.seasonNum == activeEpisode.seasonNum &&
          t.episodeNum == activeEpisode.episodeNum) {
        return true;
      }
      return false;
    }).firstOrNull;

    if (seq != _playStreamSequence) return;

    final effectiveStreamUrl = downloaded?.localFilePath ?? streamUrl;

    if (activeEpisode == null && downloaded != null) {
      activeEpisode = PlayableEpisode(
        title: downloaded.episodeTitle ?? downloaded.title,
        link: downloaded.url,
        seasonNum: downloaded.seasonNum,
        episodeNum: downloaded.episodeNum,
      );
      _playingEpisode = activeEpisode;
    }

    setState(() {
      _activeStreamUrl = effectiveStreamUrl;
      _activeTitle = title;
      _isAutoNextActive = false;
      _autoNextCancelled = false;
    });
    _syncActiveSeasonIndex();

    final effectivePluginId =
        widget.item.pluginId ?? _effectiveSource?.manifest.id;
    final effectiveSeasonNum =
        activeEpisode?.seasonNum ?? widget.initialSeasonNum;
    final effectiveEpisodeNum =
        activeEpisode?.episodeNum ?? widget.initialEpisodeNum;
    final compoundId = WatchHistoryItem.makeId(
      widget.item.id,
      seasonNum: effectiveSeasonNum,
      episodeNum: effectiveEpisodeNum,
    );
    final historyNotifier = ref.read(watchHistoryProvider.notifier);
    final isLive = widget.item.type == MediaType.live;
    final historyItem = isLive
        ? null
        : (historyNotifier.getItem(compoundId, pluginId: effectivePluginId) ??
            historyNotifier.getItem(
              widget.item.id,
              pluginId: effectivePluginId,
            ));
    Duration? resumePosition = isLive ? null : resumePositionOverride;
    if (resumePosition == null &&
        historyItem != null &&
        !historyItem.isCompleted &&
        historyItem.positionMs > 15000) {
      resumePosition = Duration(milliseconds: historyItem.positionMs);
    }

    final effectiveHeaders = {
      ...?_playable?.headers,
    };

    await notifier.openMedia(
      url: effectiveStreamUrl,
      title: title,
      mediaItem: widget.item.pluginId != null
          ? widget.item
          : widget.item.copyWith(pluginId: _effectiveSource?.manifest.id),
      playable: _playable,
      httpHeaders: effectiveHeaders.isEmpty ? null : effectiveHeaders,
      autoPlay: true,
      startPosition: resumePosition,
      seasonNum: effectiveSeasonNum,
      episodeNum: effectiveEpisodeNum,
      episodeTitle: activeEpisode?.title,
    );

    if (!mounted || seq != _playStreamSequence) return;

    if (resumePosition != null) {
      final mins = resumePosition.inMinutes;
      final secs = (resumePosition.inSeconds % 60).toString().padLeft(2, '0');
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Resumed from $mins:$secs'),
              duration: const Duration(seconds: 3),
              action: SnackBarAction(
                label: 'Start Over',
                onPressed: () => notifier.seek(Duration.zero),
              ),
            ),
          );
        }
      });
    }
  }

  void _showMirrorSheet() {
    final mirrors = widget.item.alternateSources;
    if (mirrors.length <= 1) return;
    final colorScheme = Theme.of(context).colorScheme;
    final currentPid = _currentPluginId ?? widget.item.pluginId;

    showModalBottomSheet(
      context: context,
      shape: AppShape.top(AppCorner.xl),
      backgroundColor: SurfaceLevel.card.colorOf(colorScheme),
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: ShapeDecoration(
                    shape: AppShape.full,
                    color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
                  ),
                ),
              ),
              Text(
                'Source Mirrors',
                style: AppTextStyle.headline.of(ctx, emphasized: true),
              ),
              const SizedBox(height: 12),
              for (final mirror in mirrors) ...[
                ListTile(
                  shape: AppShape.sm,
                  tileColor: mirror.pluginId == currentPid
                      ? colorScheme.primaryContainer.withValues(alpha: 0.3)
                      : null,
                  leading: Icon(
                    Icons.alt_route,
                    color: mirror.pluginId == currentPid
                        ? colorScheme.primary
                        : colorScheme.onSurfaceVariant,
                  ),
                  title: Text(
                    PluginManager.instance.getSource(mirror.pluginId)?.manifest.name ??
                        mirror.pluginId,
                    style: AppTextStyle.subheadline.of(ctx, emphasized: true),
                  ),
                  subtitle: Text(
                    [
                      if (mirror.quality != null && mirror.quality!.isNotEmpty) mirror.quality,
                      if (mirror.rating != null) 'Rating: ${mirror.rating}',
                    ].join(' • '),
                    style: AppTextStyle.caption2.of(ctx),
                  ),
                  trailing: mirror.pluginId == currentPid
                      ? Icon(Icons.check, color: colorScheme.primary)
                      : null,
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _switchMirror(mirror);
                  },
                ),
                const SizedBox(height: 4),
              ],
            ],
          ),
        ),
      ),
    );
  }

  int _switchMirrorSeq = 0;

  Future<void> _switchMirror(MediaSourceRef mirror) async {
    final currentPid = _currentPluginId ?? widget.item.pluginId;
    if (mirror.pluginId == currentPid && mirror.id == (_currentSubjectId ?? widget.item.id)) {
      return;
    }
    final source = PluginManager.instance.getSource(mirror.pluginId);
    if (source == null) return;

    final seq = ++_switchMirrorSeq;
    final currentPos = ref.read(playbackProvider).position;
    setState(() {
      _currentPluginId = mirror.pluginId;
      _currentSubjectId = mirror.id;
      _loading = true;
    });

    try {
      final playable = await source.resolve(mirror.id);
      if (!mounted || seq != _switchMirrorSeq) return;
      setState(() {
        _playable = playable;
      });

      if (playable.isMovie) {
        if (playable.directUrl != null && playable.directUrl!.isNotEmpty) {
          await _playStream(
            playable.directUrl!,
            playable.title,
            resumePositionOverride: currentPos > Duration.zero ? currentPos : null,
          );
        }
      } else {
        final curEpNum = _playingEpisode?.episodeNum;
        PlayableEpisode? targetEp;

        if (playable.seasons.isNotEmpty) {
          final sIdx = _selectedSeasonIndex.clamp(0, playable.seasons.length - 1);
          final matchedSeason = playable.seasons[sIdx];
          targetEp = matchedSeason.episodes.firstWhere(
            (e) => e.episodeNum == curEpNum,
            orElse: () => matchedSeason.episodes.first,
          );
        }

        if (targetEp != null) {
          await _playStream(
            targetEp.link,
            targetEp.title,
            episode: targetEp,
            resumePositionOverride: currentPos > Duration.zero ? currentPos : null,
          );
        }
      }
    } catch (e) {
      AppLogger.warn('WatchView', 'Failed to switch mirror to ${mirror.pluginId}: $e');
    } finally {
      if (mounted && seq == _switchMirrorSeq) setState(() => _loading = false);
    }
  }

  void _minimizeToMiniPlayer() {
    ref.read(playbackProvider.notifier).minimize();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  void _toggleFullscreen([bool? force]) {
    final target = force ?? !_isFullscreen;
    setState(() => _isFullscreen = target);

    final isMobilePlatform = Platform.isAndroid || Platform.isIOS;
    if (isMobilePlatform) {
      if (target) {
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      } else {
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
        ]);
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
        // Release orientation lock after transition so device auto-rotation resumes
        Future.delayed(const Duration(milliseconds: 600), () {
          if (mounted && !_isFullscreen) {
            SystemChrome.setPreferredOrientations(DeviceOrientation.values);
          }
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isMobile = ViewScope.isMobileOf(context);
    final isMobilePlatform = Platform.isAndroid || Platform.isIOS;
    final isPhoneLandscape = isMobilePlatform &&
        MediaQuery.of(context).orientation == Orientation.landscape;
    final isFull = _isFullscreen || isPhoneLandscape;
    final colorScheme = Theme.of(context).colorScheme;
    final notifier = ref.read(playbackProvider.notifier);

    // Listen for completion and auto-next without rebuilding the entire 4000-line tree on every 10Hz position tick
    ref.listen<PlaybackState>(playbackProvider, (prev, next) {
      if (next.isCompleted &&
          next.duration.inSeconds > 15 &&
          next.position >= next.duration - const Duration(seconds: 5) &&
          _nextEpisode != null &&
          !_isAutoNextActive &&
          !_autoNextCancelled) {
        if (mounted && !_isAutoNextActive && !_autoNextCancelled) {
          _startAutoNextCountdown();
        }
      }
    });

    return Focus(
      autofocus: true,
      child: Shortcuts(
        shortcuts: const {
          SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
          SingleActivator(LogicalKeyboardKey.space): _WatchPlayPauseIntent(),
          SingleActivator(LogicalKeyboardKey.keyK): _WatchPlayPauseIntent(),
          SingleActivator(LogicalKeyboardKey.arrowLeft):
              _WatchSeekIntent(Duration(seconds: -10)),
          SingleActivator(LogicalKeyboardKey.keyJ):
              _WatchSeekIntent(Duration(seconds: -10)),
          SingleActivator(LogicalKeyboardKey.arrowRight):
              _WatchSeekIntent(Duration(seconds: 10)),
          SingleActivator(LogicalKeyboardKey.keyL):
              _WatchSeekIntent(Duration(seconds: 10)),
          SingleActivator(LogicalKeyboardKey.arrowUp): _WatchVolumeIntent(5.0),
          SingleActivator(LogicalKeyboardKey.arrowDown): _WatchVolumeIntent(-5.0),
          SingleActivator(LogicalKeyboardKey.audioVolumeUp): _WatchVolumeIntent(5.0),
          SingleActivator(LogicalKeyboardKey.audioVolumeDown): _WatchVolumeIntent(-5.0),
          SingleActivator(LogicalKeyboardKey.keyF): _WatchFullscreenIntent(),
          SingleActivator(LogicalKeyboardKey.keyT): _WatchTheaterIntent(),
          SingleActivator(LogicalKeyboardKey.keyM): _WatchMuteIntent(),
        },
      child: Actions(
        actions: {
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (_) {
              if (isFull) {
                _toggleFullscreen(false);
              } else {
                _minimizeToMiniPlayer();
              }
              return null;
            },
          ),
          _WatchPlayPauseIntent: CallbackAction<_WatchPlayPauseIntent>(
            onInvoke: (_) {
              final focus = FocusManager.instance.primaryFocus;
              if (focus != null && focus.context?.widget is EditableText) return null;
              notifier.togglePlayPause();
              _activeControls?.triggerPlayPauseFeedback();
              return null;
            },
          ),
          _WatchSeekIntent: CallbackAction<_WatchSeekIntent>(
            onInvoke: (intent) {
              final focus = FocusManager.instance.primaryFocus;
              if (focus != null && focus.context?.widget is EditableText) return null;
              notifier.seekBy(intent.delta);
              _activeControls?.triggerSeekRipple(intent.delta.inSeconds);
              return null;
            },
          ),
          _WatchVolumeIntent: CallbackAction<_WatchVolumeIntent>(
            onInvoke: (intent) {
              final focus = FocusManager.instance.primaryFocus;
              if (focus != null && focus.context?.widget is EditableText) return null;
              final currentVol = ref.read(playbackProvider).volume;
              final newVol =
                  (currentVol + intent.delta).clamp(0.0, 100.0);
              notifier.setVolume(newVol);
              _activeControls?.showVolumeHud(newVol);
              return null;
            },
          ),
          _WatchFullscreenIntent: CallbackAction<_WatchFullscreenIntent>(
            onInvoke: (_) {
              final focus = FocusManager.instance.primaryFocus;
              if (focus != null && focus.context?.widget is EditableText) return null;
              _toggleFullscreen();
              return null;
            },
          ),
          _WatchTheaterIntent: CallbackAction<_WatchTheaterIntent>(
            onInvoke: (_) {
              final focus = FocusManager.instance.primaryFocus;
              if (focus != null && focus.context?.widget is EditableText) return null;
              if (!isMobile && !isFull) {
                setState(() => _isTheaterMode = !_isTheaterMode);
              }
              return null;
            },
          ),
          _WatchMuteIntent: CallbackAction<_WatchMuteIntent>(
            onInvoke: (_) {
              final focus = FocusManager.instance.primaryFocus;
              if (focus != null && focus.context?.widget is EditableText) return null;
              final currentVol = ref.read(playbackProvider).volume;
              if (currentVol > 0) {
                _preMuteVolume = currentVol;
                notifier.setVolume(0.0);
                _activeControls?.showVolumeHud(0.0);
              } else {
                final vol = _preMuteVolume ?? 100.0;
                notifier.setVolume(vol);
                _activeControls?.showVolumeHud(vol);
              }
              return null;
            },
          ),
        },
        child: PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (isFull) {
              _toggleFullscreen(false);
            } else {
              _minimizeToMiniPlayer();
            }
          },
          child: Scaffold(
            backgroundColor: Colors.black,
            body: _isPipMode
                ? _buildPipPlayer(notifier)
                : isFull
                    ? _buildFullscreenPlayer(notifier)
                    : _buildYouTubeContent(colorScheme, isMobile, notifier),
          ),
        ),
      ),
    ),
    );
  }

  void _handleRetry() {
    if (_error != null) {
      setState(() {
        _error = null;
        _loading = true;
      });
      _resolveAndAutoPlay();
    } else {
      setState(() => _error = null);
      unawaited(ref.read(playbackProvider.notifier).retry());
    }
  }

  Widget _buildVideoOutput(
    PlaybackNotifier notifier, {
    bool showSubtitles = true,
  }) {
    final controller = notifier.videoController;
    if (controller == null) return const SizedBox.shrink();
    return RepaintBoundary(
      child: Consumer(
        builder: (context, ref, _) {
          final (subFontSize, subHasBackground) = ref.watch(
            playbackProvider.select((s) => (s.subFontSize, s.subHasBackground)),
          );
          return Video(
            controller: controller,
            controls: NoVideoControls,
            fit: _videoFit,
            subtitleViewConfiguration: SubtitleViewConfiguration(
              visible: showSubtitles,
              style: TextStyle(
                height: 1.4,
                fontSize: subFontSize,
                color: const Color(0xffffffff),
                fontWeight: FontWeight.w500,
                backgroundColor: subHasBackground
                    ? const Color(0xaa000000)
                    : Colors.transparent,
                shadows: subHasBackground
                    ? null
                    : const [
                        Shadow(
                          blurRadius: 4,
                          color: Color(0xcc000000),
                          offset: Offset(0, 1),
                        ),
                      ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildErrorOverlay(
    PlaybackNotifier notifier,
    ColorScheme colorScheme,
    String message, {
    bool isFullscreen = false,
  }) {
    return Container(
      color: Colors.black.withValues(alpha: 0.72),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (isFullscreen)
            Positioned(
              top: 12,
              left: 14,
              child: SafeArea(
                child: IconButton(
                  tooltip: 'Exit Fullscreen',
                  icon: const Icon(Icons.arrow_back, color: Colors.white),
                  onPressed: () => _toggleFullscreen(false),
                ),
              ),
            ),
          Center(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Consumer(
                builder: (context, ref, _) {
                  final (decoderMode, usingSwFallback) = ref.watch(
                    playbackProvider.select(
                      (s) => (s.decoderMode, s.usingSoftwareFallback),
                    ),
                  );
                  final showSwButton =
                      decoderMode != DecoderMode.software && !usingSwFallback;
                  return ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 18,
                      ),
                      decoration: ShapeDecoration(
                        shape: AppShape.lg,
                        color: SurfaceLevel.card
                            .colorOf(colorScheme)
                            .withValues(alpha: 0.94),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.error_outline_rounded,
                            color: colorScheme.error,
                            size: 28,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            message,
                            style: AppTextStyle.subheadline
                                .of(context)
                                .copyWith(color: colorScheme.onSurface),
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 14),
                          Wrap(
                            spacing: 10,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [
                              FilledButton.icon(
                                onPressed: _handleRetry,
                                style: FilledButton.styleFrom(
                                  shape: AppShape.full,
                                ),
                                icon: const Icon(Icons.refresh, size: 18),
                                label: const Text('Retry'),
                              ),
                              if (showSwButton)
                                OutlinedButton.icon(
                                  onPressed: () => unawaited(
                                    notifier.setDecoderMode(
                                      DecoderMode.software,
                                    ),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    shape: AppShape.full,
                                  ),
                                  icon: const Icon(
                                    Icons.memory_rounded,
                                    size: 18,
                                  ),
                                  label: const Text('Software Decoder'),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPipPlayer(PlaybackNotifier notifier) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          _buildVideoOutput(notifier, showSubtitles: false),
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            onPanStart: (_) => desktopWindow.startDragging(),
            onDoubleTap: _togglePipMode,
            child: const SizedBox.expand(),
          ),
          Consumer(
            builder: (context, ref, _) {
              final (isPlaying, position, duration) = ref.watch(
                playbackProvider.select((s) => (s.isPlaying, s.position, s.duration)),
              );
              return _PipHoverOverlay(
                isPlaying: isPlaying,
                position: position,
                duration: duration,
                onPlayPause: () => notifier.togglePlayPause(),
                onRestore: _togglePipMode,
                onClose: () {
                  _togglePipMode();
                  Navigator.of(context).maybePop();
                },
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildFullscreenPlayer(PlaybackNotifier notifier) {
    final colorScheme = Theme.of(context).colorScheme;
    final playbackError = ref.watch(playbackProvider.select((s) => s.error));
    final effectiveError = _error ?? playbackError;

    return Stack(
      fit: StackFit.expand,
      children: [
        _buildVideoOutput(notifier, showSubtitles: true),
        if (effectiveError != null)
          _buildErrorOverlay(
            notifier,
            colorScheme,
            effectiveError,
            isFullscreen: true,
          )
        else
          RepaintBoundary(
            child: _WatchPlayerControls(
              key: _fullscreenControlsKey,
              title: _activeTitle ?? widget.item.title,
              isFullscreen: true,
              isTheater: false,
              isPip: _isPipMode,
              onToggleTheater: null,
              onToggleFullscreen: () => _toggleFullscreen(false),
              onTogglePip:
                  (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
                      ? _togglePipMode
                      : null,
              onBack: () => _toggleFullscreen(false),
              onMinimize: _minimizeToMiniPlayer,
              onCycleFit: _cycleVideoFit,
            ),
          ),
        if (_isAutoNextActive && _nextEpisode != null)
          _buildAutoNextOverlay(colorScheme),
      ],
    );
  }

  Widget _buildPlayerContent(
    PlaybackNotifier notifier,
    ColorScheme colorScheme,
  ) {
    final isMobile = ViewScope.isMobileOf(context);
    final playbackError = ref.watch(playbackProvider.select((s) => s.error));
    final effectiveError = _error ?? playbackError;

    return Stack(
      fit: StackFit.expand,
      children: [
        _buildVideoOutput(notifier, showSubtitles: true),
        if (_loading)
          const Center(
            child: CircularProgressIndicator(color: Colors.white),
          )
        else if (effectiveError != null)
          _buildErrorOverlay(notifier, colorScheme, effectiveError)
        else
          RepaintBoundary(
            child: _WatchPlayerControls(
              key: _embeddedControlsKey,
              title: _activeTitle ?? widget.item.title,
              isFullscreen: false,
              isTheater: _isTheaterMode,
              isPip: _isPipMode,
              onToggleTheater: !isMobile
                  ? () => setState(() => _isTheaterMode = !_isTheaterMode)
                  : null,
              onToggleFullscreen: () => _toggleFullscreen(true),
              onTogglePip:
                  (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
                      ? _togglePipMode
                      : null,
              onBack: () => Navigator.of(context).maybePop(),
              onMinimize: _minimizeToMiniPlayer,
              onCycleFit: _cycleVideoFit,
            ),
          ),
        if (_isAutoNextActive && _nextEpisode != null)
          _buildAutoNextOverlay(colorScheme),
      ],
    );
  }

  Widget _buildAutoNextOverlay(ColorScheme colorScheme) {
    return Container(
      color: Colors.black.withValues(alpha: 0.52),
      padding: const EdgeInsets.all(24),
      child: Center(
        child: LiquidGlassBox(
          borderRadius: AppRadius.lg,
          blur: 24,
          tint: Colors.black.withValues(alpha: 0.42),
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Up next in $_autoNextSeconds s',
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 14,
                  fontFamily: 'JetBrainsMono',
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _nextEpisode!.title,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colorScheme.primary,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  OutlinedButton(
                    onPressed: _cancelAutoNext,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: Colors.white38),
                    ),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 14),
                  FilledButton.icon(
                    onPressed: () {
                      _cancelAutoNext();
                      _playStream(
                        _nextEpisode!.link,
                        _nextEpisode!.title,
                        episode: _nextEpisode,
                      );
                    },
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: const Text('Play Now'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildYouTubeContent(
    ColorScheme colorScheme,
    bool isMobile,
    PlaybackNotifier notifier,
  ) {
    final screenWidth = MediaQuery.of(context).size.width;
    final isDesktopLayout = screenWidth >= 900;
    final hasSeriesQueue =
        _playable != null && !_playable!.isMovie && _playable!.seasons.isNotEmpty;

    if (isDesktopLayout) {
      if (_isTheaterMode) {
        return Container(
          color: SurfaceLevel.page.colorOf(colorScheme),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(28, 14, 28, 36),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildDesktopBreadcrumbBar(colorScheme),
                // Theater Mode Player: Full Container Width (maxHeight 620)
                Center(
                  child: Container(
                    constraints: const BoxConstraints(maxHeight: 620),
                    decoration: ShapeDecoration(
                      shape: AppShape.md,
                      shadows: DashboardShadows.e2(context),
                    ),
                    child: ClipRSuperellipse(
                      borderRadius: AppRadius.md,
                      child: AspectRatio(
                        aspectRatio: 16 / 9,
                        child: Container(
                          color: Colors.black,
                          child: _buildPlayerContent(notifier, colorScheme),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                // 2 columns below player: Details left, Queue or Media Info + More Like This right
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 62,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _cleanDisplayTitle,
                            style: AppTextStyle.title1
                                .of(context, emphasized: true)
                                .copyWith(fontSize: 24, letterSpacing: -0.4),
                          ),
                          const SizedBox(height: 8),
                          _buildMetadataSubtitle(colorScheme),
                          const SizedBox(height: 16),
                          _buildActionPillsRow(colorScheme, notifier),
                          const SizedBox(height: 18),
                          _buildDescriptionCard(colorScheme),
                          if (hasSeriesQueue && _moreLikeThisItems.isNotEmpty) ...[
                            const SizedBox(height: 26),
                            _buildMoreLikeThisSection(colorScheme),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 24),
                    SizedBox(
                      width: 380,
                      child: _buildDesktopQueueColumn(colorScheme),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      }

      return Container(
        color: SurfaceLevel.page.colorOf(colorScheme),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Left Column (~68%): Video Player + Title + Action Pills + About
            Expanded(
              flex: 68,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(28, 18, 20, 36),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildDesktopBreadcrumbBar(colorScheme),
                    const SizedBox(height: 12),
                    // Cinema-framed 16:9 stage
                    Container(
                      decoration: ShapeDecoration(
                        shape: AppShape.md,
                        shadows: DashboardShadows.e2(context),
                      ),
                      child: ClipRSuperellipse(
                        borderRadius: AppRadius.md,
                        child: AspectRatio(
                          aspectRatio: 16 / 9,
                          child: Container(
                            color: Colors.black,
                            child: _buildPlayerContent(notifier, colorScheme),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    // Editorial Title
                    Text(
                      _cleanDisplayTitle,
                      style: AppTextStyle.title1
                          .of(context, emphasized: true)
                          .copyWith(fontSize: 23, letterSpacing: -0.4),
                    ),
                    const SizedBox(height: 6),
                    _buildMetadataSubtitle(colorScheme),
                    const SizedBox(height: 12),
                    // Tactile Action Dock
                    _buildActionPillsRow(colorScheme, notifier),
                    const SizedBox(height: 14),
                    // Clean About Card
                    _buildDescriptionCard(colorScheme),
                    if (hasSeriesQueue && _moreLikeThisItems.isNotEmpty) ...[
                      const SizedBox(height: 26),
                      _buildMoreLikeThisSection(colorScheme),
                    ],
                  ],
                ),
              ),
            ),
            // Right Column (~32%): Series Queue or Movie Details + More Like This
            SizedBox(
              width: math.min(440, math.max(340, screenWidth * 0.32)),
              child: _buildDesktopQueueColumn(colorScheme),
            ),
          ],
        ),
      );
    }

    // Mobile / Portrait Layout (< 900dp)
    return Column(
      children: [
        // Pinned Top 16:9 Cinema Stage
        SafeArea(
          bottom: false,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.black,
              boxShadow: [
                BoxShadow(
                  color: colorScheme.primary.withValues(alpha: 0.14),
                  blurRadius: 24,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: Container(
                color: Colors.black,
                child: _buildPlayerContent(notifier, colorScheme),
              ),
            ),
          ),
        ),
        // Scrollable content below
        Expanded(
          child: Container(
            color: SurfaceLevel.page.colorOf(colorScheme),
            child: CustomScrollView(
              cacheExtent: 600,
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                  sliver: SliverList.list(
                    children: [
                      if (_nextEpisode != null)
                        _buildNextEpisodeBanner(colorScheme, _nextEpisode!),
                      Text(
                        _cleanDisplayTitle,
                        style: AppTextStyle.title1
                            .of(context, emphasized: true)
                            .copyWith(
                              fontSize: 20,
                              letterSpacing: -0.35,
                              height: 1.18,
                            ),
                      ),
                      const SizedBox(height: 6),
                      _buildMetadataSubtitle(colorScheme),
                      const SizedBox(height: 12),
                      _buildActionPillsRow(colorScheme, notifier),
                      const SizedBox(height: 12),
                      _buildDescriptionCard(colorScheme),
                    ],
                  ),
                ),
                if (hasSeriesQueue) ..._buildMobileEpisodeSlivers(colorScheme),
                if (_moreLikeThisItems.isNotEmpty)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                    sliver: SliverToBoxAdapter(
                      child: _buildMoreLikeThisSection(colorScheme),
                    ),
                  ),
                const SliverToBoxAdapter(child: SizedBox(height: 32)),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildActionPillsRow(
    ColorScheme colorScheme,
    PlaybackNotifier notifier,
  ) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          Consumer(
            builder: (context, ref, _) {
              final isFavorite = ref.watch(
                favoritesProvider.select((favs) => favs.any((f) => f.id == widget.item.id)),
              );
              return _buildActionPill(
                icon: isFavorite ? Icons.favorite : Icons.favorite_border,
                label: isFavorite ? 'Saved' : 'Save',
                isSelected: isFavorite,
                onTap: () async {
                  final added =
                      await ref.read(favoritesProvider.notifier).toggle(widget.item);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(added ? 'Saved' : 'Removed'),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  }
                },
                colorScheme: colorScheme,
              );
            },
          ),
          if (widget.item.type != MediaType.live) ...[
            const SizedBox(width: 8),
            _buildDownloadActionPill(colorScheme),
          ],
          const SizedBox(width: 8),
          _buildActionPill(
            icon: Icons.audiotrack_outlined,
            label: 'Audio',
            onTap: () => showPlayerAudioTrackSheet(
              context,
              notifier,
              ref.read(playbackProvider),
            ),
            colorScheme: colorScheme,
          ),
          const SizedBox(width: 8),
          _buildActionPill(
            icon: Icons.subtitles_outlined,
            label: 'Subtitles',
            onTap: () => showPlayerSubtitleTrackSheet(
              context,
              notifier,
              ref.read(playbackProvider),
            ),
            colorScheme: colorScheme,
          ),
          if (widget.item.alternateSources.length > 1) ...[
            const SizedBox(width: 8),
            _buildActionPill(
              icon: Icons.alt_route,
              label: _effectiveSource?.manifest.name ?? 'Source',
              isSelected: true,
              onTap: _showMirrorSheet,
              colorScheme: colorScheme,
            ),
          ],
          const SizedBox(width: 8),
          Consumer(
            builder: (context, ref, _) {
              final rate = ref.watch(playbackProvider.select((s) => s.rate));
              return _buildActionPill(
                icon: Icons.speed,
                label: '${rate}x',
                onTap: () =>
                    showPlayerSpeedSheet(context, notifier, rate),
                colorScheme: colorScheme,
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildDownloadActionPill(ColorScheme colorScheme) {
    final activeEp = _activeEpisode;
    final streamUrl = _activeStreamUrl ?? '';

    return Consumer(
      builder: (context, ref, _) {
        final (isDownloaded, isDownloading, isQueued, progressPercent) = ref.watch(
          downloadsProvider.select((downloads) {
            final currentDownload = DownloadTask.findFor(
                  downloads,
                  mediaId: widget.item.id,
                  seasonNum: activeEp?.seasonNum,
                  episodeNum: activeEp?.episodeNum,
                ) ??
                DownloadTask.byUrl(downloads, streamUrl);
            return (
              currentDownload?.isCompleted ?? false,
              currentDownload?.isDownloading ?? false,
              currentDownload?.isQueued ?? false,
              ((currentDownload?.progress ?? 0.0) * 100).toInt(),
            );
          }),
        );

        final String downloadLabel;
        final IconData downloadIcon;
        final bool isSelected;

        if (isDownloaded) {
          downloadLabel = 'Downloaded';
          downloadIcon = Icons.check_circle;
          isSelected = true;
        } else if (isDownloading) {
          downloadLabel = '$progressPercent%';
          downloadIcon = Icons.downloading;
          isSelected = true;
        } else if (isQueued) {
          downloadLabel = 'Queued';
          downloadIcon = Icons.schedule_rounded;
          isSelected = true;
        } else {
          downloadLabel = 'Download';
          downloadIcon = Icons.download_outlined;
          isSelected = false;
        }

        return _buildActionPill(
          icon: downloadIcon,
          label: downloadLabel,
          isSelected: isSelected,
          onTap: () {
            if (isDownloaded) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Already downloaded'),
                  duration: Duration(seconds: 2),
                ),
              );
            } else if (isDownloading || isQueued) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    isQueued ? 'Queued' : 'Downloading ($progressPercent%)',
                  ),
                  duration: const Duration(seconds: 2),
                ),
              );
            } else if (_playable != null &&
                !_playable!.isMovie &&
                _playable!.seasons.isNotEmpty) {
              final seasons = _playable!.seasons;
              final currentSeason =
                  seasons[_selectedSeasonIndex.clamp(0, seasons.length - 1)];
              _showDownloadAllOptions(
                currentSeason: currentSeason,
                allSeasons: seasons,
                includeCurrentEpisode: true,
              );
            } else if (_activeStreamUrl != null &&
                !_activeStreamUrl!.startsWith('http')) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Playing offline file'),
                  duration: Duration(seconds: 2),
                ),
              );
            } else {
              final ep = _activeEpisode;
              final activeUrl = (ep != null && ep.link.isNotEmpty)
                  ? ep.link
                  : (_activeStreamUrl ?? _playable?.directUrl ?? widget.item.id);
              final activeTitle = _activeTitle ?? widget.item.title;
              final downloadId = '${widget.item.id}_${activeUrl.hashCode.abs()}';
              final dlHeaders = {
                ...?_effectiveSource?.manifest.headers,
                ...?_playable?.headers,
              };
              ref.read(downloadsProvider.notifier).startDownload(
                    id: downloadId,
                    mediaId: widget.item.id,
                    mediaTitle: widget.item.title,
                    mediaType: widget.item.type,
                    seasonNum: ep?.seasonNum,
                    episodeNum: ep?.episodeNum,
                    episodeTitle: ep?.title,
                    title: activeTitle,
                    url: activeUrl,
                    pluginName: _sourceName,
                    pluginId: _effectiveSource?.manifest.id,
                    posterUrl: widget.item.posterUrl,
                    bannerUrl: widget.item.bannerUrl,
                    duration: widget.item.duration,
                    headers: dlHeaders.isEmpty ? null : dlHeaders,
                  );
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('Downloading...'),
                  duration: Duration(seconds: 2),
                ),
              );
            }
          },
          colorScheme: colorScheme,
        );
      },
    );
  }

  Widget _buildActionPill({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    required ColorScheme colorScheme,
    bool isSelected = false,
  }) {
    return _TactileActionPill(
      icon: icon,
      label: label,
      onTap: onTap,
      colorScheme: colorScheme,
      isSelected: isSelected,
    );
  }

  void _downloadEpisodesList(List<PlayableEpisode> episodes) {
    if (episodes.isEmpty) return;
    final notifier = ref.read(downloadsProvider.notifier);
    final downloads = ref.read(downloadsProvider);
    int queuedCount = 0;
    for (final ep in episodes) {
      if (DownloadTask.findFor(
            downloads,
            mediaId: widget.item.id,
            seasonNum: ep.seasonNum,
            episodeNum: ep.episodeNum,
          ) !=
          null) {
        continue;
      }
      final dlUrl = ep.link;
      final epId = '${widget.item.id}_${dlUrl.hashCode.abs()}';
      final epTitle = ep.title.contains(widget.item.title)
          ? ep.title
          : '${widget.item.title} - ${ep.title}';
      final dlHeaders = {
        ...?_effectiveSource?.manifest.headers,
        ...?_playable?.headers,
      };
      notifier.startDownload(
        id: epId,
        mediaId: widget.item.id,
        mediaTitle: widget.item.title,
        mediaType: widget.item.type,
        seasonNum: ep.seasonNum,
        episodeNum: ep.episodeNum,
        episodeTitle: ep.title,
        title: epTitle,
        url: dlUrl,
        pluginName: _sourceName,
        pluginId: _effectiveSource?.manifest.id,
        posterUrl: widget.item.posterUrl,
        bannerUrl: widget.item.bannerUrl,
        duration: widget.item.duration,
        headers: dlHeaders.isEmpty ? null : dlHeaders,
      );
      queuedCount++;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'Queued $queuedCount episode${queuedCount > 1 ? "s" : ""} for download! Check Downloads tab.',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  void _showDownloadAllOptions({
    required PlayableSeason currentSeason,
    required List<PlayableSeason> allSeasons,
    bool includeCurrentEpisode = false,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final totalEpisodes = allSeasons.fold<int>(
      0,
      (sum, s) => sum + s.episodes.length,
    );

    showModalBottomSheet(
      context: context,
      shape: AppShape.top(AppCorner.xl),
      backgroundColor: SurfaceLevel.card.colorOf(colorScheme),
      isScrollControlled: true,
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 36,
                    height: 4,
                    decoration: ShapeDecoration(
                      shape: AppShape.full,
                      color:
                          colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Download Episodes',
                  style: AppTextStyle.headline.of(context, emphasized: true),
                ),
                  const SizedBox(height: 4),
                  Text(
                    widget.item.title,
                    style: AppTextStyle.subheadline.of(context).copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 16),
                  if (includeCurrentEpisode && _activeStreamUrl != null) ...[
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: CircleAvatar(
                        backgroundColor: colorScheme.surfaceContainerHighest,
                        child: Icon(Icons.download, color: colorScheme.onSurface),
                      ),
                      title: const Text('Download Current Episode'),
                      subtitle: Text(
                        _activeTitle ?? widget.item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Icon(Icons.arrow_forward_ios,
                          size: 14, color: colorScheme.onSurfaceVariant),
                      onTap: () {
                        Navigator.of(ctx).pop();
                        final ep = _activeEpisode;
                        final activeUrl = (ep != null && ep.link.isNotEmpty)
                            ? ep.link
                            : _activeStreamUrl!;
                        final activeTitle = _activeTitle ?? widget.item.title;
                        final downloads = ref.read(downloadsProvider);
                        if (DownloadTask.findFor(
                              downloads,
                              mediaId: widget.item.id,
                              seasonNum: ep?.seasonNum,
                              episodeNum: ep?.episodeNum,
                            ) !=
                            null) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                  'Already downloaded or downloading. Check Downloads tab.'),
                              duration: Duration(seconds: 2),
                            ),
                          );
                          return;
                        }
                        if (!activeUrl.startsWith('http')) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                  'Playing from local storage — nothing to download.'),
                              duration: Duration(seconds: 2),
                            ),
                          );
                          return;
                        }
                        final downloadId =
                            '${widget.item.id}_${activeUrl.hashCode.abs()}';
                        final dlHeaders = {
                          ...?_effectiveSource?.manifest.headers,
                          ...?_playable?.headers,
                        };
                        ref.read(downloadsProvider.notifier).startDownload(
                              id: downloadId,
                              mediaId: widget.item.id,
                              mediaTitle: widget.item.title,
                              mediaType: widget.item.type,
                              seasonNum: ep?.seasonNum,
                              episodeNum: ep?.episodeNum,
                              episodeTitle: ep?.title,
                              title: activeTitle,
                              url: activeUrl,
                              pluginName: _sourceName,
                              pluginId: _effectiveSource?.manifest.id,
                              posterUrl: widget.item.posterUrl,
                              bannerUrl: widget.item.bannerUrl,
                              duration: widget.item.duration,
                              headers: dlHeaders.isEmpty ? null : dlHeaders,
                            );
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('Downloading...'),
                            duration: Duration(seconds: 2),
                          ),
                        );
                      },
                    ),
                    Divider(
                      height: 1,
                      color: colorScheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                  ],
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: CircleAvatar(
                      backgroundColor: colorScheme.primaryContainer,
                      child: Icon(Icons.download,
                          color: colorScheme.onPrimaryContainer),
                    ),
                    title: Text('Download ${currentSeason.seasonName}'),
                    subtitle: Text('${currentSeason.episodes.length} episodes'),
                    trailing: Icon(Icons.arrow_forward_ios,
                        size: 14, color: colorScheme.onSurfaceVariant),
                    onTap: () {
                      Navigator.of(ctx).pop();
                      _downloadEpisodesList(currentSeason.episodes);
                    },
                  ),
                  if (allSeasons.length > 1) ...[
                    Divider(
                      height: 1,
                      color: colorScheme.outlineVariant.withValues(alpha: 0.4),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: CircleAvatar(
                        backgroundColor: colorScheme.secondaryContainer,
                        child: Icon(Icons.file_download_done,
                            color: colorScheme.onSecondaryContainer),
                      ),
                      title: const Text('Download Entire Series'),
                      subtitle: Text(
                          'All ${allSeasons.length} seasons • $totalEpisodes episodes'),
                      trailing: Icon(Icons.arrow_forward_ios,
                          size: 14, color: colorScheme.onSurfaceVariant),
                      onTap: () {
                        Navigator.of(ctx).pop();
                        final allEps =
                            allSeasons.expand((s) => s.episodes).toList();
                        _downloadEpisodesList(allEps);
                      },
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      );
    }

  Widget _buildDownloadAllButton(
    ColorScheme colorScheme,
    PlayableSeason currentSeason,
    List<PlayableSeason> seasons, {
    bool compact = false,
  }) {
    return InkWell(
      onTap: () => _showDownloadAllOptions(
        currentSeason: currentSeason,
        allSeasons: seasons,
      ),
      borderRadius: AppRadius.full,
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 10 : 12,
          vertical: compact ? 4 : 6,
        ),
        decoration: ShapeDecoration(
          shape: AppShape.full,
          color: SurfaceLevel.block.colorOf(colorScheme),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.download_for_offline_outlined,
              size: compact ? 14 : 16,
              color: colorScheme.primary,
            ),
            const SizedBox(width: 5),
            Text(
              'Download',
              style: TextStyle(
                fontSize: compact ? 11 : 12,
                fontWeight: FontWeight.w600,
                color: colorScheme.primary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  PlayableSeason? get _currentSeason {
    final seasons = _playable?.seasons ?? const <PlayableSeason>[];
    if (seasons.isEmpty) return null;
    return seasons[_selectedSeasonIndex.clamp(0, seasons.length - 1)];
  }

  Widget _buildDesktopBreadcrumbBar(ColorScheme colorScheme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          InkWell(
            customBorder: AppShape.full,
            onTap: () => Navigator.of(context).maybePop(),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: ShapeDecoration(
                shape: AppShape.full,
                color: SurfaceLevel.card.colorOf(colorScheme),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.arrow_back_rounded, size: 16),
                  const SizedBox(width: 6),
                  Text(
                    'Back',
                    style: AppTextStyle.caption1
                        .of(context, emphasized: true),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              '$_cleanDisplayTitle${_currentSeason != null ? ' • ${_currentSeason!.seasonName}' : ''}',
              style: AppTextStyle.caption1.of(context).copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMetadataSubtitle(ColorScheme colorScheme) {
    final rating = _imdbMetadata?.rating ?? widget.item.rating;
    final year = _imdbMetadata?.year ?? widget.item.year;
    final genres = _imdbMetadata?.genres.isNotEmpty == true
        ? _imdbMetadata!.genres.take(3).join(' · ')
        : widget.item.genres;
    final badgeInfo =
        MediaBadgeFormatter.parse(widget.item.quality, title: widget.item.title);

    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (rating != null && rating > 0)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: const ShapeDecoration(
              color: Color(0xFFF5C518),
              shape: AppShape.xs,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'IMDb',
                  style: TextStyle(
                    color: Colors.black,
                    fontWeight: FontWeight.w900,
                    fontSize: 9.5,
                    fontFamily: 'JetBrainsMono',
                  ),
                ),
                const SizedBox(width: 3.5),
                Text(
                  rating.toStringAsFixed(1),
                  style: const TextStyle(
                    color: Colors.black,
                    fontWeight: FontWeight.w800,
                    fontSize: 10.5,
                  ),
                ),
              ],
            ),
          ),
        if (badgeInfo.heroPill != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: ShapeDecoration(
              shape: AppShape.full,
              color: badgeInfo.resolution == '4K'
                  ? colorScheme.primary.withValues(alpha: 0.16)
                  : SurfaceLevel.block.colorOf(colorScheme),
            ),
            child: Text(
              badgeInfo.heroPill!,
              style: AppTextStyle.caption2.of(context, emphasized: true).copyWith(
                    color: badgeInfo.resolution == '4K'
                        ? colorScheme.primary
                        : colorScheme.onSurface,
                    fontSize: 10.5,
                  ),
            ),
          ),
        if (year != null && year.isNotEmpty)
          Text(
            year,
            style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontFamily: 'JetBrainsMono',
                ),
          ),
        if (widget.item.duration != null &&
            widget.item.duration!.isNotEmpty) ...[
          Text('·',
              style: TextStyle(color: colorScheme.outlineVariant, fontSize: 12)),
          Text(
            widget.item.duration!,
            style: AppTextStyle.caption1.of(context).copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontFamily: 'JetBrainsMono',
                ),
          ),
        ],
        if (genres != null && genres.isNotEmpty) ...[
          Text('·',
              style: TextStyle(color: colorScheme.outlineVariant, fontSize: 12)),
          Text(
            genres,
            style: AppTextStyle.caption1.of(context).copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
          ),
        ],
      ],
    );
  }

  Widget _buildMoreLikeThisSection(ColorScheme colorScheme) {
    if (_moreLikeThisItems.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'More Like This',
          style: AppTextStyle.title3.of(context, emphasized: true),
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 236,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: _moreLikeThisItems.length,
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (context, i) {
              final rel = _moreLikeThisItems[i];
              return SizedBox(
                width: 142,
                child: MediaCard(
                  item: rel,
                  onTap: () {
                    WatchView.push(context, rel);
                  },
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildDescriptionCard(ColorScheme colorScheme) {
    final synopsis = _imdbMetadata?.synopsis ?? widget.item.synopsis;
    final directors = _imdbMetadata?.directors ?? const <String>[];
    final cast = _imdbMetadata?.cast ?? const <String>[];
    final badgeInfo =
        MediaBadgeFormatter.parse(widget.item.quality, title: widget.item.title);
    final hasSynopsis = synopsis != null && synopsis.isNotEmpty;
    final hasSpecs =
        directors.isNotEmpty || cast.isNotEmpty || badgeInfo.audioSummary != null;

    if (!hasSynopsis && !hasSpecs) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: ShapeDecoration(
        shape: AppShape.lg,
        color: SurfaceLevel.card.colorOf(colorScheme),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'About',
            style: AppTextStyle.headline.of(context, emphasized: true),
          ),
          const SizedBox(height: 8),
          if (hasSynopsis) ...[
            InkWell(
              customBorder: AppShape.sm,
              onTap: () =>
                  setState(() => _isSynopsisExpanded = !_isSynopsisExpanded),
              child: AnimatedSize(
                duration: context.motionDuration(kMotionMedium),
                curve: kEaseOutStrong,
                alignment: Alignment.topLeft,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      synopsis,
                      maxLines: _isSynopsisExpanded ? null : 3,
                      overflow: _isSynopsisExpanded
                          ? TextOverflow.visible
                          : TextOverflow.ellipsis,
                      style: AppTextStyle.subheadline.of(context).copyWith(
                            color: colorScheme.onSurface,
                            height: 1.45,
                          ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _isSynopsisExpanded ? 'Less' : 'More',
                      style: AppTextStyle.caption1
                          .of(context, emphasized: true)
                          .copyWith(color: colorScheme.primary),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (hasSpecs) ...[
            if (hasSynopsis) const SizedBox(height: 8),
            if (badgeInfo.audioSummary != null)
              _AboutSpecRow(
                label: 'Languages',
                value: badgeInfo.audioSummary!,
                colorScheme: colorScheme,
              ),
            if (directors.isNotEmpty)
              _AboutSpecRow(
                label: 'Director',
                value: directors.join(', '),
                colorScheme: colorScheme,
              ),
            if (cast.isNotEmpty)
              _AboutSpecRow(
                label: 'Starring',
                value: cast.take(5).join(', '),
                colorScheme: colorScheme,
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildNextEpisodeBanner(
      ColorScheme colorScheme, PlayableEpisode nextEp) {
    return InkWell(
      onTap: () => _playStream(nextEp.link, nextEp.title, episode: nextEp),
      customBorder: AppShape.md,
      child: Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        decoration: ShapeDecoration(
          shape: AppShape.md,
          color: SurfaceLevel.card.colorOf(colorScheme),
        ),
        child: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: ShapeDecoration(
                shape: AppShape.circle,
                color: colorScheme.primary.withValues(alpha: 0.14),
              ),
              child: Icon(Icons.skip_next_rounded,
                  size: 18, color: colorScheme.primary),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'Next: ${nextEp.title}',
                style: AppTextStyle.caption1.of(context, emphasized: true),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Icon(Icons.play_arrow_rounded, size: 22, color: colorScheme.primary),
          ],
        ),
      ),
    );
  }

  Widget _buildDesktopQueueColumn(ColorScheme colorScheme) {
    if (_playable == null ||
        _playable!.isMovie ||
        _playable!.seasons.isEmpty) {
      final badgeInfo =
          MediaBadgeFormatter.parse(widget.item.quality, title: widget.item.title);
      final thumbUrl = widget.item.posterUrl?.trim().isNotEmpty == true
          ? widget.item.posterUrl!.trim()
          : widget.item.bannerUrl?.trim();

      return SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(0, 18, 28, 36),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: ShapeDecoration(
                shape: AppShape.lg,
                color: SurfaceLevel.card.colorOf(colorScheme),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Details',
                      style: AppTextStyle.headline.of(context, emphasized: true)),
                  const SizedBox(height: 14),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (thumbUrl != null && thumbUrl.isNotEmpty) ...[
                        ClipRSuperellipse(
                          borderRadius: AppRadius.sm,
                          child: SizedBox(
                            width: 60,
                            height: 90,
                            child: CachedThumbnailImage(
                              url: thumbUrl,
                              fit: BoxFit.cover,
                              cacheWidth: 180,
                              errorBuilder: (_) => Container(
                                color: SurfaceLevel.block.colorOf(colorScheme),
                                child: const Icon(Icons.movie_outlined),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),
                      ],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _AboutSpecRow(
                              label: 'Format',
                              value: badgeInfo.formatSummary ??
                                  widget.item.quality ??
                                  'HD Stream',
                              colorScheme: colorScheme,
                            ),
                            if (badgeInfo.audioSummary != null)
                              _AboutSpecRow(
                                label: 'Languages',
                                value: badgeInfo.audioSummary!,
                                colorScheme: colorScheme,
                              ),
                            if (widget.item.year != null &&
                                widget.item.year!.isNotEmpty)
                              _AboutSpecRow(
                                label: 'Released',
                                value: widget.item.year!,
                                colorScheme: colorScheme,
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (_moreLikeThisItems.isNotEmpty) ...[
              const SizedBox(height: 20),
              Text(
                'More Like This',
                style: AppTextStyle.headline.of(context, emphasized: true),
              ),
              const SizedBox(height: 10),
              for (final rel in _moreLikeThisItems.take(6))
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: InkWell(
                    customBorder: AppShape.md,
                    onTap: () => WatchView.push(context, rel),
                    child: Container(
                      padding: const EdgeInsets.all(10),
                      decoration: ShapeDecoration(
                        shape: AppShape.md,
                        color: SurfaceLevel.card.colorOf(colorScheme),
                      ),
                      child: Row(
                        children: [
                          ClipRSuperellipse(
                            borderRadius: AppRadius.sm,
                            child: SizedBox(
                              width: 56,
                              height: 84,
                              child: rel.posterUrl != null &&
                                      rel.posterUrl!.trim().isNotEmpty
                                  ? CachedThumbnailImage(
                                      url: rel.posterUrl!.trim(),
                                      fit: BoxFit.cover,
                                      cacheWidth: 160,
                                      errorBuilder: (_) => Container(
                                        color: SurfaceLevel.block
                                            .colorOf(colorScheme),
                                        child: const Icon(Icons.movie_outlined),
                                      ),
                                    )
                                  : Container(
                                      color: SurfaceLevel.block
                                          .colorOf(colorScheme),
                                      child: const Icon(Icons.movie_outlined),
                                    ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  rel.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppTextStyle.subheadline
                                      .of(context, emphasized: true),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  [
                                    if (rel.year != null && rel.year!.isNotEmpty)
                                      rel.year!,
                                    if (rel.rating != null && rel.rating! > 0)
                                      '★ ${rel.rating!.toStringAsFixed(1)}',
                                  ].join(' · '),
                                  style: AppTextStyle.caption2
                                      .of(context)
                                      .copyWith(
                                          color: colorScheme.onSurfaceVariant),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ],
        ),
      );
    }

    final seasons = _playable!.seasons;
    final currentSeason =
        seasons[_selectedSeasonIndex.clamp(0, seasons.length - 1)];
    final episodes = currentSeason.episodes;
    final filteredEpisodes = episodes.where((e) {
      if (_queueEpisodeFilter.isEmpty) return true;
      final q = _queueEpisodeFilter.toLowerCase();
      return e.title.toLowerCase().contains(q);
    }).toList();
    final currentEpIndex = episodes.indexWhere(_isEpisodePlaying);

    return Container(
      margin: const EdgeInsets.fromLTRB(0, 18, 28, 36),
      decoration: ShapeDecoration(
        shape: AppShape.md,
        color: SurfaceLevel.card.colorOf(colorScheme),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Playlist Header Card
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        currentSeason.seasonName,
                        style:
                            AppTextStyle.subheadline.of(context, emphasized: true),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${currentEpIndex >= 0 ? currentEpIndex + 1 : 1}/${episodes.length}',
                        style: AppTextStyle.caption2
                            .of(context)
                            .copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                _buildDownloadAllButton(
                  colorScheme,
                  currentSeason,
                  seasons,
                  compact: true,
                ),
              ],
            ),
          ),
          // Season Filter Chips
          if (seasons.length > 1)
            Container(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: List.generate(seasons.length, (idx) {
                    final selected = idx == _selectedSeasonIndex;
                    return Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: InkWell(
                        onTap: () {
                          if (!selected) {
                            setState(() => _selectedSeasonIndex = idx);
                          }
                        },
                        borderRadius: AppRadius.sm,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 6),
                          decoration: ShapeDecoration(
                            shape: AppShape.sm,
                            color: selected
                                ? colorScheme.primary
                                : colorScheme.surfaceContainerHighest,
                          ),
                          child: Text(
                            seasons[idx].seasonName,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: selected
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                              color: selected
                                  ? colorScheme.onPrimary
                                  : colorScheme.onSurface,
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ),
              ),
            ),
          // Episode Filter Input (when episodes > 8)
          if (episodes.length > 8)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
              child: SizedBox(
                height: 32,
                child: TextField(
                  onChanged: (q) =>
                      setState(() => _queueEpisodeFilter = q.trim()),
                  style: const TextStyle(fontSize: 12),
                  decoration: InputDecoration(
                    hintText: 'Filter...',
                    hintStyle: TextStyle(
                      fontSize: 11,
                      color:
                          colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
                    prefixIcon:
                        const Icon(Icons.filter_list, size: 16),
                    isDense: true,
                    contentPadding:
                        const EdgeInsets.symmetric(vertical: 6),
                    border: AppInputBorder(
                      borderRadius: AppRadius.sm,
                      borderSide:
                          BorderSide(color: colorScheme.outlineVariant),
                    ),
                  ),
                ),
              ),
            ),
          // Episode List (virtualized and stretches to bottom of viewport)
          Expanded(
            child: ListView.separated(
              shrinkWrap: false,
              padding: const EdgeInsets.all(12),
              itemCount: filteredEpisodes.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final ep = filteredEpisodes[index];
                final isPlaying = _isEpisodePlaying(ep);
                return _YouTubeEpisodeTile(
                  ep: ep,
                  index: index,
                  isPlaying: isPlaying,
                  colorScheme: colorScheme,
                  mediaId: widget.item.id,
                  imageUrl: widget.item.bannerUrl ?? widget.item.posterUrl,
                  compact: true,
                  onTap: () => _playStream(ep.link, ep.title, episode: ep),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildMobileEpisodeSlivers(ColorScheme colorScheme) {
    if (_playable == null || _playable!.isMovie) {
      return const [];
    }
    final seasons = _playable!.seasons;
    if (seasons.isEmpty) return const [];
    final currentSeason =
        seasons[_selectedSeasonIndex.clamp(0, seasons.length - 1)];

    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
        sliver: SliverList.list(
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Episodes',
                  style: AppTextStyle.headline.of(context, emphasized: true),
                ),
                _buildDownloadAllButton(
                  colorScheme,
                  currentSeason,
                  seasons,
                ),
              ],
            ),
            if (seasons.length > 1) ...[
              const SizedBox(height: 10),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: List.generate(seasons.length, (index) {
                    final season = seasons[index];
                    final selected = index == _selectedSeasonIndex;
                    return Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: InkWell(
                        onTap: () {
                          if (!selected) {
                            setState(() => _selectedSeasonIndex = index);
                          }
                        },
                        borderRadius: AppRadius.sm,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 7,
                          ),
                          decoration: ShapeDecoration(
                            shape: AppShape.sm,
                            color: selected
                                ? colorScheme.primary
                                : SurfaceLevel.card.colorOf(colorScheme),
                          ),
                          child: Text(
                            season.seasonName,
                            style: TextStyle(
                              color: selected
                                  ? colorScheme.onPrimary
                                  : colorScheme.onSurface,
                              fontWeight: selected
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                            ),
                          ),
                        ),
                      ),
                    );
                  }),
                ),
              ),
              const SizedBox(height: 2),
            ],
          ],
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList.separated(
          itemCount: currentSeason.episodes.length,
          separatorBuilder: (_, __) => const SizedBox(height: 10),
          itemBuilder: (context, i) {
            final ep = currentSeason.episodes[i];
            return _YouTubeEpisodeTile(
              key: ValueKey('ep_${ep.seasonNum}_${ep.episodeNum}_${ep.link}'),
              ep: ep,
              index: i,
              isPlaying: _isEpisodePlaying(ep),
              colorScheme: colorScheme,
              mediaId: widget.item.id,
              imageUrl: widget.item.bannerUrl ?? widget.item.posterUrl,
              compact: false,
              onTap: () => _playStream(ep.link, ep.title, episode: ep),
            );
          },
        ),
      ),
    ];
  }
}

class _YouTubeEpisodeTile extends ConsumerWidget {
  final PlayableEpisode ep;
  final int index;
  final bool isPlaying;
  final ColorScheme colorScheme;
  final String mediaId;
  final String? imageUrl;
  final VoidCallback onTap;
  final bool compact;

  const _YouTubeEpisodeTile({
    super.key,
    required this.ep,
    required this.index,
    required this.isPlaying,
    required this.colorScheme,
    required this.mediaId,
    required this.imageUrl,
    required this.onTap,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final thumbWidth = compact ? 120.0 : 138.0;
    final thumbHeight = compact ? 68.0 : 78.0;
    final epId = WatchHistoryItem.makeId(
      mediaId,
      seasonNum: ep.seasonNum,
      episodeNum: ep.episodeNum,
    );
    final epProgress = ref.watch(
      watchProgressMapProvider.select((m) => m[ep.link] ?? m[epId] ?? 0.0),
    );

    return RepaintBoundary(
      child: InkWell(
        onTap: onTap,
        borderRadius: AppRadius.xs,
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: ShapeDecoration(
            color: isPlaying
                ? colorScheme.primary.withValues(alpha: 0.12)
                : Colors.transparent,
            shape: AppShape.xs,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 16:9 Thumbnail Preview with Clean Numbering & Gradient
              ClipRSuperellipse(
                borderRadius: AppRadius.xs,
                child: SizedBox(
                  width: thumbWidth,
                  height: thumbHeight,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (imageUrl != null && imageUrl!.isNotEmpty) ...[
                        CachedThumbnailImage(
                          url: imageUrl!,
                          fit: BoxFit.cover,
                          cacheWidth: (thumbWidth * 2).toInt(),
                          errorBuilder: (_) => _thumbnailFallback(colorScheme),
                        ),
                        ColoredBox(
                          color: Colors.black
                              .withValues(alpha: isPlaying ? 0.20 : 0.55),
                        ),
                      ] else
                        _thumbnailFallback(colorScheme),
                      // Dark gradient overlay
                      const DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.transparent,
                              Colors.black87,
                            ],
                          ),
                        ),
                      ),
                      // Center Episode Badge / Play Animation
                      Center(
                        child: isPlaying
                            ? Container(
                                padding: const EdgeInsets.all(7),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: colorScheme.primary,
                                ),
                                child: const Icon(
                                  Icons.play_arrow_rounded,
                                  color: Colors.white,
                                  size: 18,
                                ),
                              )
                            : Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 8, vertical: 3),
                                decoration: ShapeDecoration(
                                  shape: AppShape.xs,
                                  color: Colors.black.withValues(alpha: 0.65),
                                ),
                                child: Text(
                                  '${index + 1}'.padLeft(2, '0'),
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                    fontFamily: 'JetBrainsMono',
                                  ),
                                ),
                              ),
                      ),
                      // Watched progress bar at bottom of thumbnail
                      if (epProgress > 0)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: SizedBox(
                            height: 2.5,
                            child: LinearProgressIndicator(
                              value: epProgress,
                              backgroundColor: Colors.white24,
                              valueColor:
                                  AlwaysStoppedAnimation(colorScheme.primary),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              // Info Column
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      ep.title.isNotEmpty ? ep.title : 'Episode ${index + 1}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyle.subheadline
                          .of(context, emphasized: isPlaying)
                          .copyWith(
                            color: isPlaying
                                ? colorScheme.primary
                                : colorScheme.onSurface,
                            fontSize: compact ? 13 : 14,
                            fontWeight: isPlaying ? FontWeight.bold : FontWeight.w600,
                          ),
                    ),
                    if (isPlaying) ...[
                      const SizedBox(height: 4),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 5, vertical: 1.5),
                        decoration: ShapeDecoration(
                          shape: AppShape.xs,
                          color: colorScheme.primary.withValues(alpha: 0.2),
                        ),
                        child: Text(
                          'PLAYING',
                          style: TextStyle(
                            color: colorScheme.primary,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w800,
                            fontFamily: 'JetBrainsMono',
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Widget _thumbnailFallback(ColorScheme colorScheme) {
    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            colorScheme.surfaceContainerHighest,
            colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Center(
        child: Icon(Icons.movie_outlined,
            color: colorScheme.onSurfaceVariant, size: 24),
      ),
    );
  }
}

class _InteractiveHudTrack extends StatelessWidget {
  static const double trackWidth = 110.0;
  static const double trackHeight = 28.0;

  const _InteractiveHudTrack({
    required this.value,
    required this.onChanged,
    required this.onInteractionStart,
    required this.onInteractionEnd,
  });

  final double value;
  final ValueChanged<double> onChanged;
  final VoidCallback onInteractionStart;
  final VoidCallback onInteractionEnd;

  void _update(Offset localPosition) {
    final ratio = (localPosition.dx / trackWidth).clamp(0.0, 1.0);
    onChanged(ratio);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) {
        onInteractionStart();
        _update(d.localPosition);
      },
      onTapUp: (_) => onInteractionEnd(),
      onTapCancel: onInteractionEnd,
      onHorizontalDragStart: (d) {
        onInteractionStart();
        _update(d.localPosition);
      },
      onHorizontalDragUpdate: (d) => _update(d.localPosition),
      onHorizontalDragEnd: (_) => onInteractionEnd(),
      onHorizontalDragCancel: onInteractionEnd,
      child: Container(
        width: trackWidth,
        height: trackHeight,
        alignment: Alignment.center,
        color: Colors.transparent,
        child: ClipRSuperellipse(
          borderRadius: AppRadius.full,
          child: SizedBox(
            width: trackWidth,
            height: 6,
            child: LinearProgressIndicator(
              value: value.clamp(0.0, 1.0),
              backgroundColor: Colors.white24,
              valueColor: const AlwaysStoppedAnimation(Colors.white),
            ),
          ),
        ),
      ),
    );
  }
}

class _PipHoverOverlay extends StatefulWidget {
  const _PipHoverOverlay({
    required this.isPlaying,
    required this.position,
    required this.duration,
    required this.onPlayPause,
    required this.onRestore,
    required this.onClose,
  });

  final bool isPlaying;
  final Duration position;
  final Duration duration;
  final VoidCallback onPlayPause;
  final VoidCallback onRestore;
  final VoidCallback onClose;

  @override
  State<_PipHoverOverlay> createState() => _PipHoverOverlayState();
}

class _PipHoverOverlayState extends State<_PipHoverOverlay> {
  bool _hovered = false;
  Timer? _hideTimer;

  void _onHover(bool hover) {
    _hideTimer?.cancel();
    if (hover) {
      if (!_hovered && mounted) setState(() => _hovered = true);
      _hideTimer = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => _hovered = false);
      });
    } else {
      if (_hovered && mounted) setState(() => _hovered = false);
    }
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => _onHover(true),
      onHover: (_) => _onHover(true),
      onExit: (_) => _onHover(false),
      child: AnimatedOpacity(
        opacity: _hovered ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 180),
        child: Container(
          color: Colors.black.withValues(alpha: 0.45),
          padding: const EdgeInsets.all(8),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // Top Action Row
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: const ShapeDecoration(
                      color: Colors.black54,
                      shape: AppShape.xs,
                    ),
                    child: const Text(
                      'PiP',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'JetBrainsMono',
                      ),
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: 'Restore window',
                        icon: const Icon(Icons.open_in_full,
                            color: Colors.white, size: 16),
                        padding: const EdgeInsets.all(4),
                        constraints: const BoxConstraints(),
                        onPressed: widget.onRestore,
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        tooltip: 'Close PiP',
                        icon: const Icon(Icons.close,
                            color: Colors.white, size: 16),
                        padding: const EdgeInsets.all(4),
                        constraints: const BoxConstraints(),
                        onPressed: widget.onClose,
                      ),
                    ],
                  ),
                ],
              ),
              // Center Play/Pause button
              Center(
                child: IconButton(
                  icon: Icon(
                    widget.isPlaying
                        ? Icons.pause_circle_filled
                        : Icons.play_circle_fill,
                    color: Colors.white,
                    size: 38,
                  ),
                  onPressed: widget.onPlayPause,
                ),
              ),
              // Bottom Progress Bar
              ClipRSuperellipse(
                borderRadius: AppRadius.full,
                child: SizedBox(
                  height: 3,
                  child: LinearProgressIndicator(
                    value: widget.duration.inMilliseconds > 0
                        ? (widget.position.inMilliseconds /
                                widget.duration.inMilliseconds)
                            .clamp(0.0, 1.0)
                        : 0.0,
                    backgroundColor: Colors.white24,
                    valueColor: const AlwaysStoppedAnimation(Colors.white),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> showPlayerSpeedSheet(
    BuildContext context, PlaybackNotifier notifier, double currentRate) {
  const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
  return showModalBottomSheet(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (ctx) {
      final maxHeight = MediaQuery.sizeOf(ctx).height * 0.75;
      final colorScheme = Theme.of(ctx).colorScheme;
      return Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        padding: const EdgeInsets.symmetric(vertical: 16),
        decoration: ShapeDecoration(
          shape: AppShape.top(AppCorner.xl),
          color: SurfaceLevel.card.colorOf(colorScheme),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: ShapeDecoration(
                    shape: AppShape.full,
                    color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Text('Speed',
                    style: AppTextStyle.headline.of(ctx, emphasized: true)),
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final s in speeds)
                        ListTile(
                          title: Text('${s}x'),
                          trailing: s == currentRate
                              ? Icon(Icons.check, color: colorScheme.primary)
                              : null,
                          onTap: () {
                            notifier.setRate(s);
                            Navigator.of(ctx).pop();
                          },
                        ),
                      const Divider(height: 20),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                        child: Consumer(
                          builder: (context, ref, _) {
                            final (decoderMode, usingSwFallback) = ref.watch(
                              playbackProvider.select(
                                (s) => (s.decoderMode, s.usingSoftwareFallback),
                              ),
                            );
                            final isSw = decoderMode == DecoderMode.software;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Video Decoder',
                                  style: AppTextStyle.subheadline
                                      .of(context, emphasized: true),
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    Expanded(
                                      child: _DecoderModeChip(
                                        label: usingSwFallback && !isSw
                                            ? 'Auto (SW fallback)'
                                            : 'Auto (HW)',
                                        selected: !isSw,
                                        colorScheme: colorScheme,
                                        onTap: () {
                                          unawaited(
                                            notifier.setDecoderMode(
                                              DecoderMode.auto,
                                            ),
                                          );
                                          Navigator.of(ctx).pop();
                                        },
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: _DecoderModeChip(
                                        label: 'Software (SW)',
                                        selected: isSw,
                                        colorScheme: colorScheme,
                                        onTap: () {
                                          unawaited(
                                            notifier.setDecoderMode(
                                              DecoderMode.software,
                                            ),
                                          );
                                          Navigator.of(ctx).pop();
                                        },
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _DecoderModeChip extends StatelessWidget {
  const _DecoderModeChip({
    required this.label,
    required this.selected,
    required this.colorScheme,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final ColorScheme colorScheme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? colorScheme.primaryContainer
          : SurfaceLevel.block.colorOf(colorScheme),
      shape: AppShape.full,
      child: InkWell(
        onTap: onTap,
        customBorder: AppShape.full,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Center(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.caption1.of(context, emphasized: selected).copyWith(
                    color: selected
                        ? colorScheme.onPrimaryContainer
                        : colorScheme.onSurface,
                  ),
            ),
          ),
        ),
      ),
    );
  }
}

String _formatAudioTrackTitle(AudioTrack track) {
  const isoNames = <String, String>{
    'hin': 'Hindi',
    'hi': 'Hindi',
    'eng': 'English',
    'en': 'English',
    'ben': 'Bengali',
    'bn': 'Bengali',
    'tam': 'Tamil',
    'ta': 'Tamil',
    'tel': 'Telugu',
    'te': 'Telugu',
    'mal': 'Malayalam',
    'ml': 'Malayalam',
    'kan': 'Kannada',
    'kn': 'Kannada',
    'mar': 'Marathi',
    'pan': 'Punjabi',
    'urd': 'Urdu',
    'jpn': 'Japanese',
    'ja': 'Japanese',
    'kor': 'Korean',
    'ko': 'Korean',
    'spa': 'Spanish',
    'es': 'Spanish',
    'fra': 'French',
    'fr': 'French',
    'deu': 'German',
    'ger': 'German',
    'por': 'Portuguese',
    'pt': 'Portuguese',
    'rus': 'Russian',
    'ara': 'Arabic',
    'zho': 'Chinese',
    'chi': 'Chinese',
    'ind': 'Indonesian',
    'tgl': 'Filipino',
    'fil': 'Filipino',
  };
  final rawTitle = track.title?.trim();
  final rawLang = track.language?.trim();
  if (rawTitle != null && rawTitle.isNotEmpty) {
    final mapped = isoNames[rawTitle.toLowerCase()];
    if (mapped != null) return '$mapped ($rawTitle)';
    return rawTitle;
  }
  if (rawLang != null && rawLang.isNotEmpty) {
    final mapped = isoNames[rawLang.toLowerCase()];
    if (mapped != null) return '$mapped ($rawLang)';
    return rawLang;
  }
  if (track.id == 'auto') return 'Auto';
  return 'Track ${track.id}';
}

Future<void> showPlayerAudioTrackSheet(
  BuildContext context,
  PlaybackNotifier notifier,
  PlaybackState playback,
) {
  final realTracks = playback.tracks.audio
      .where((t) => t.id != 'auto' && t.id != 'no')
      .toList();
  final audioTracks = realTracks.isNotEmpty
      ? realTracks
      : playback.tracks.audio.where((t) => t.id != 'no').toList();
  final active = playback.track.audio;
  final colorScheme = Theme.of(context).colorScheme;

  return showModalBottomSheet(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (ctx) {
      final maxHeight = MediaQuery.sizeOf(ctx).height * 0.75;
      return Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        padding: const EdgeInsets.symmetric(vertical: 16),
        decoration: ShapeDecoration(
          shape: AppShape.top(AppCorner.xl),
          color: SurfaceLevel.card.colorOf(colorScheme),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: ShapeDecoration(
                    shape: AppShape.full,
                    color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Text('Audio Tracks',
                    style: AppTextStyle.headline.of(ctx, emphasized: true)),
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (audioTracks.isNotEmpty) ...[
                        for (final track in audioTracks)
                          ListTile(
                            title: Text(_formatAudioTrackTitle(track)),
                            subtitle: track.channels != null
                                ? Text(
                                    '${track.channels} channels • ${track.codec ?? ""}')
                                : null,
                            trailing: (track.id == active.id ||
                                    (active.id == 'auto' &&
                                        audioTracks.length == 1 &&
                                        track == audioTracks.first))
                                ? Icon(Icons.check,
                                    color: colorScheme.primary)
                                : null,
                            onTap: () {
                              notifier.setAudioTrack(track);
                              Navigator.of(ctx).pop();
                            },
                          ),
                      ] else ...[
                        const ListTile(
                          title: Text('Auto'),
                          trailing: Icon(Icons.check),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

Future<void> showPlayerSubtitleTrackSheet(
  BuildContext context,
  PlaybackNotifier notifier,
  PlaybackState playback,
) {
  final subtitleTracks = playback.tracks.subtitle;
  final active = playback.track.subtitle;

  return showModalBottomSheet(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (ctx) {
      final maxHeight = MediaQuery.sizeOf(ctx).height * 0.75;
      final colorScheme = Theme.of(ctx).colorScheme;
      return Container(
        constraints: BoxConstraints(maxHeight: maxHeight),
        padding: const EdgeInsets.symmetric(vertical: 16),
        decoration: ShapeDecoration(
          shape: AppShape.top(AppCorner.xl),
          color: SurfaceLevel.card.colorOf(colorScheme),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: ShapeDecoration(
                    shape: AppShape.full,
                    color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('Subtitles',
                        style: AppTextStyle.headline.of(ctx, emphasized: true)),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        if (context.mounted) {
                          SubtitleSettingsSheet.show(context);
                        }
                      },
                      icon: const Icon(Icons.tune, size: 16),
                      label: const Text('Settings'),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ListTile(
                        title: const Text('Off'),
                        trailing: active.id == 'no'
                            ? Icon(Icons.check,
                                color: Theme.of(ctx).colorScheme.primary)
                            : null,
                        onTap: () {
                          notifier.setSubtitleTrack(SubtitleTrack.no());
                          Navigator.of(ctx).pop();
                        },
                      ),
                      for (final track in subtitleTracks)
                        if (track.id != 'no')
                          ListTile(
                            title: Text(track.title ??
                                track.language ??
                                'Subtitle ${track.id}'),
                            trailing: track.id == active.id
                              ? Icon(Icons.check,
                                  color: Theme.of(ctx).colorScheme.primary)
                              : null,
                            onTap: () {
                              notifier.setSubtitleTrack(track);
                              Navigator.of(ctx).pop();
                            },
                          ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _WatchPlayerTimelineBar extends ConsumerStatefulWidget {
  final bool canSeek;
  final VoidCallback onScrubStart;
  final VoidCallback onScrubEnd;
  final String Function(Duration) formatDuration;

  const _WatchPlayerTimelineBar({
    required this.canSeek,
    required this.onScrubStart,
    required this.onScrubEnd,
    required this.formatDuration,
  });

  @override
  ConsumerState<_WatchPlayerTimelineBar> createState() =>
      _WatchPlayerTimelineBarState();
}

class _WatchPlayerTimelineBarState
    extends ConsumerState<_WatchPlayerTimelineBar> {
  double? _scrubbingValue;
  Timer? _scrubDebounceTimer;

  @override
  void dispose() {
    _scrubDebounceTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (pos, dur, buf) = ref.watch(
      playbackProvider.select((s) => (s.position, s.duration, s.buffer)),
    );
    final notifier = ref.read(playbackProvider.notifier);
    final canSeek = widget.canSeek && dur > Duration.zero;

    final playedProgress = canSeek && dur.inMilliseconds > 0
        ? (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0)
        : 0.0;
    final bufferEndMs =
        buf >= pos ? buf.inMilliseconds : (pos + buf).inMilliseconds;
    final bufferProgress =
        canSeek && dur.inMilliseconds > 0 && buf > Duration.zero
            ? (bufferEndMs / dur.inMilliseconds).clamp(0.0, 1.0)
            : 0.0;

    return Container(
      decoration: ShapeDecoration(
        shape: AppShape.full,
        color: Colors.black.withValues(alpha: 0.65),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      child: Row(
        children: [
          Text(
            widget.formatDuration(pos),
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 11,
              fontFamily: 'JetBrainsMono',
            ),
          ),
          Expanded(
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                // 1. Base track (dark gray)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Container(
                    height: 3,
                    width: double.infinity,
                    decoration: const ShapeDecoration(
                      color: Colors.white24,
                      shape: AppShape.full,
                    ),
                  ),
                ),
                // 2. Buffered track
                if (canSeek && bufferProgress > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        return SizedBox(
                          width: constraints.maxWidth * bufferProgress,
                          height: 3,
                          child: DecoratedBox(
                            decoration: ShapeDecoration(
                              color: Colors.white.withValues(alpha: 0.45),
                              shape: AppShape.full,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                // 3. Played track with interactive thumb
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                    activeTrackColor: Theme.of(context).colorScheme.primary,
                    inactiveTrackColor: Colors.transparent,
                    thumbColor: Colors.white,
                  ),
                  child: Slider(
                    value: _scrubbingValue ?? playedProgress,
                    onChangeStart: canSeek
                        ? (_) {
                            widget.onScrubStart();
                            setState(() {
                              _scrubbingValue = playedProgress;
                            });
                          }
                        : null,
                    onChanged: canSeek
                        ? (val) {
                            setState(() => _scrubbingValue = val);
                            _scrubDebounceTimer?.cancel();
                            _scrubDebounceTimer = Timer(
                                const Duration(milliseconds: 150), () {
                              final targetMs =
                                  (val * dur.inMilliseconds).toInt();
                              notifier.seek(
                                Duration(milliseconds: targetMs),
                                recordHistory: false,
                              );
                            });
                          }
                        : null,
                    onChangeEnd: canSeek
                        ? (val) {
                            _scrubDebounceTimer?.cancel();
                            final targetMs =
                                (val * dur.inMilliseconds).toInt();
                            notifier.seek(
                              Duration(milliseconds: targetMs),
                              recordHistory: true,
                            );
                            setState(() => _scrubbingValue = null);
                            widget.onScrubEnd();
                          }
                        : null,
                  ),
                ),
              ],
            ),
          ),
          Text(
            widget.formatDuration(dur),
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 11,
              fontFamily: 'JetBrainsMono',
            ),
          ),
        ],
      ),
    );
  }
}

class _WatchPlayerControls extends ConsumerStatefulWidget {
  const _WatchPlayerControls({
    super.key,
    required this.title,
    required this.isFullscreen,
    this.isTheater = false,
    this.isPip = false,
    this.onToggleTheater,
    required this.onToggleFullscreen,
    this.onTogglePip,
    required this.onBack,
    required this.onMinimize,
    this.onCycleFit,
  });

  final String title;
  final bool isFullscreen;
  final bool isTheater;
  final bool isPip;
  final VoidCallback? onToggleTheater;
  final VoidCallback onToggleFullscreen;
  final VoidCallback? onTogglePip;
  final VoidCallback onBack;
  final VoidCallback onMinimize;
  final VoidCallback? onCycleFit;

  @override
  ConsumerState<_WatchPlayerControls> createState() => _WatchPlayerControlsState();
}

class _WatchPlayerControlsState extends ConsumerState<_WatchPlayerControls> {
  bool _visible = true;
  Timer? _hideTimer;
  bool _isLocked = false;
  int? _seekRippleDelta;
  Timer? _rippleTimer;
  double _volumeHudValue = -1.0;
  Timer? _volumeHudTimer;
  double _brightness = 1.0;
  double _brightnessHudValue = -1.0;
  Timer? _brightnessHudTimer;
  double _cumulativeVerticalDrag = 0.0;
  double _dragStartY = 0.0;
  bool _isEdgeMinimizeSwipe = false;
  bool _isScrubbing = false;
  Duration _scrubStartPosition = Duration.zero;
  Duration _scrubTargetPosition = Duration.zero;
  Timer? _scrubDebounceTimer;
  IconData? _centerFeedbackIcon;
  Timer? _centerFeedbackTimer;

  void showVolumeHud(double val) => _showVolumeHud(val);
  void triggerSeekRipple(int delta) => _triggerSeekRipple(delta);
  void triggerPlayPauseFeedback() {
    _centerFeedbackTimer?.cancel();
    final isPlaying = ref.read(playbackProvider).isPlaying;
    setState(() => _centerFeedbackIcon =
        isPlaying ? Icons.pause : Icons.play_arrow);
    _centerFeedbackTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _centerFeedbackIcon = null);
    });
  }

  @override
  void initState() {
    super.initState();
    _startHideTimer();
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _visible = false);
    });
  }

  void _toggleVisibility() {
    setState(() => _visible = !_visible);
    if (_visible) {
      _startHideTimer();
    } else {
      _hideTimer?.cancel();
    }
  }

  void _triggerSeekRipple(int delta) {
    _rippleTimer?.cancel();
    setState(() => _seekRippleDelta = delta);
    _rippleTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) setState(() => _seekRippleDelta = null);
    });
  }

  void _showVolumeHud(double val) {
    _volumeHudTimer?.cancel();
    setState(() => _volumeHudValue = val.clamp(0.0, 100.0));
    _volumeHudTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _volumeHudValue = -1.0);
    });
  }

  void _showBrightnessHud(double val) {
    _brightnessHudTimer?.cancel();
    setState(() => _brightnessHudValue = val.clamp(0.15, 1.0));
    _brightnessHudTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _brightnessHudValue = -1.0);
    });
  }

  String _formatDuration(Duration d) {
    final hours = d.inHours;
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (hours > 0) return '$hours:$minutes:$seconds';
    return '$minutes:$seconds';
  }

  void _showSpeedSheet(
          BuildContext context, PlaybackNotifier notifier, double currentRate) {
    _hideTimer?.cancel();
    showPlayerSpeedSheet(context, notifier, currentRate).whenComplete(() {
      if (mounted) _startHideTimer();
    });
  }

  void _showAudioTrackSheet(BuildContext context, PlaybackNotifier notifier,
          PlaybackState playback) {
    _hideTimer?.cancel();
    showPlayerAudioTrackSheet(
      context,
      notifier,
      playback,
    ).whenComplete(() {
      if (mounted) _startHideTimer();
    });
  }

  void _showSubtitleTrackSheet(BuildContext context, PlaybackNotifier notifier,
          PlaybackState playback) {
    _hideTimer?.cancel();
    showPlayerSubtitleTrackSheet(
      context,
      notifier,
      playback,
    ).whenComplete(() {
      if (mounted) _startHideTimer();
    });
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _rippleTimer?.cancel();
    _volumeHudTimer?.cancel();
    _brightnessHudTimer?.cancel();
    _scrubDebounceTimer?.cancel();
    _centerFeedbackTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isPlaying = ref.watch(playbackProvider.select((s) => s.isPlaying));
    final isBuffering = ref.watch(playbackProvider.select((s) => s.isBuffering));
    final volume = ref.watch(playbackProvider.select((s) => s.volume));
    final canSeek = ref.watch(playbackProvider.select((s) => s.duration.inMilliseconds > 0));
    final notifier = ref.read(playbackProvider.notifier);

    return Stack(
      fit: StackFit.expand,
      children: [
        // Software Brightness Dimmer Overlay
        if (_brightness < 1.0)
          Positioned.fill(
            child: IgnorePointer(
              child: Container(
                color: Colors.black.withValues(
                  alpha: (1.0 - _brightness).clamp(0.0, 0.85),
                ),
              ),
            ),
          ),

        // Gesture Layer: Double-tap seek, Vertical drag (Brightness/Volume), Horizontal drag (Scrub)
        if (!_isLocked)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleVisibility,
              onDoubleTapDown: (details) {
                final width = context.size?.width ?? 400;
                final tapX = details.localPosition.dx;
                if (tapX < width * 0.35) {
                  _triggerSeekRipple(-10);
                  notifier.seekBy(const Duration(seconds: -10));
                } else if (tapX > width * 0.65) {
                  _triggerSeekRipple(10);
                  notifier.seekBy(const Duration(seconds: 10));
                } else {
                  notifier.togglePlayPause();
                }
              },
              onVerticalDragStart: (details) {
                _cumulativeVerticalDrag = 0.0;
                _dragStartY = details.localPosition.dy;
                final isMobile = Platform.isAndroid || Platform.isIOS;
                _isEdgeMinimizeSwipe = isMobile && _dragStartY < 48.0;
              },
              onVerticalDragUpdate: (details) {
                _cumulativeVerticalDrag += details.primaryDelta ?? 0.0;
                if (_isEdgeMinimizeSwipe) return;
                final width = context.size?.width ?? 400;
                final touchX = details.localPosition.dx;
                // Left half of screen: adjust brightness (mobile only; desktop uses hardware display settings)
                if (touchX <= width * 0.5) {
                  final isDesktop = Platform.isWindows ||
                      Platform.isMacOS ||
                      Platform.isLinux;
                  if (isDesktop) return;
                  final delta = -details.primaryDelta! * 0.005;
                  final newBri = (_brightness + delta).clamp(0.15, 1.0);
                  setState(() => _brightness = newBri);
                  _showBrightnessHud(newBri);
                } else {
                  // Right half of screen: adjust volume
                  final delta = -details.primaryDelta! * 0.5;
                  final newVol = (volume + delta).clamp(0.0, 100.0);
                  notifier.setVolume(newVol);
                  _showVolumeHud(newVol);
                }
              },
              onVerticalDragEnd: (details) {
                if (!widget.isFullscreen &&
                    _isEdgeMinimizeSwipe &&
                    (details.velocity.pixelsPerSecond.dy > 200 ||
                        _cumulativeVerticalDrag > 60)) {
                  widget.onMinimize();
                }
              },
              onHorizontalDragStart: canSeek
                  ? (details) {
                      _hideTimer?.cancel();
                      final currentPos = ref.read(playbackProvider).position;
                      setState(() {
                        _isScrubbing = true;
                        _scrubStartPosition = currentPos;
                        _scrubTargetPosition = currentPos;
                      });
                    }
                  : null,
              onHorizontalDragUpdate: canSeek && _isScrubbing
                  ? (details) {
                      final width = context.size?.width ?? 400;
                      final deltaSeconds =
                          (details.primaryDelta! / width * 120.0).round();
                      final totalMs = ref.read(playbackProvider).duration.inMilliseconds;
                      final targetMs = (_scrubTargetPosition.inMilliseconds +
                              deltaSeconds * 1000)
                          .clamp(0, totalMs);
                      final newTarget = Duration(milliseconds: targetMs);
                      setState(() => _scrubTargetPosition = newTarget);

                      _scrubDebounceTimer?.cancel();
                      _scrubDebounceTimer =
                          Timer(const Duration(milliseconds: 150), () {
                        notifier.seek(_scrubTargetPosition, recordHistory: false);
                      });
                    }
                  : null,
              onHorizontalDragEnd: canSeek && _isScrubbing
                  ? (details) {
                      _scrubDebounceTimer?.cancel();
                      notifier.seek(_scrubTargetPosition, recordHistory: true);
                      setState(() => _isScrubbing = false);
                      _startHideTimer();
                    }
                  : null,
            ),
          ),

          // Seek Ripple Overlay
        if (_seekRippleDelta != null)
          Align(
            alignment: _seekRippleDelta! < 0 ? Alignment.centerLeft : Alignment.centerRight,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 48),
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: const BoxDecoration(
                  color: Colors.black54,
                  shape: BoxShape.circle,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _seekRippleDelta! < 0 ? Icons.fast_rewind : Icons.fast_forward,
                      color: Colors.white,
                      size: 32,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${_seekRippleDelta! > 0 ? "+" : ""}$_seekRippleDelta s',
                      style: const TextStyle(color: Colors.white, fontSize: 12, fontFamily: 'JetBrainsMono'),
                    ),
                  ],
                ),
              ),
            ),
          ),

        // Brightness HUD Overlay
        Align(
          alignment: const Alignment(-0.6, 0.0),
          child: AnimatedSwitcher(
            duration: context.motionDuration(kMotionFast),
            switchInCurve: kEaseOutStrong,
            switchOutCurve: kEaseInFast,
            child: _brightnessHudValue >= 0
                ? LiquidGlassBox(
                    key: const ValueKey('brightness-hud'),
                    borderRadius: AppRadius.md,
                    blur: 22,
                    tint: Colors.black.withValues(alpha: 0.38),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _brightnessHudValue < 0.4
                              ? Icons.brightness_low
                              : (_brightnessHudValue < 0.7
                                  ? Icons.brightness_medium
                                  : Icons.brightness_high),
                          color: Colors.white,
                          size: 22,
                        ),
                        const SizedBox(width: 8),
                        _InteractiveHudTrack(
                          value: _brightnessHudValue,
                          onInteractionStart: () =>
                              _brightnessHudTimer?.cancel(),
                          onInteractionEnd: () {
                            _brightnessHudTimer?.cancel();
                            _brightnessHudTimer = Timer(
                              const Duration(seconds: 2),
                              () {
                                if (mounted) {
                                  setState(() => _brightnessHudValue = -1.0);
                                }
                              },
                            );
                          },
                          onChanged: (ratio) {
                            final newBri = ratio.clamp(0.15, 1.0);
                            setState(() {
                              _brightness = newBri;
                              _brightnessHudValue = newBri;
                            });
                          },
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '${(_brightnessHudValue * 100).toInt()}%',
                          style: const TextStyle(
                            color: Colors.white,
                            fontFamily: 'JetBrainsMono',
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey('brightness-hud-off')),
          ),
        ),

        // Volume HUD Overlay
        Align(
          alignment: const Alignment(0.6, 0.0),
          child: AnimatedSwitcher(
            duration: context.motionDuration(kMotionFast),
            switchInCurve: kEaseOutStrong,
            switchOutCurve: kEaseInFast,
            child: _volumeHudValue >= 0
                ? LiquidGlassBox(
                    key: const ValueKey('volume-hud'),
                    borderRadius: AppRadius.md,
                    blur: 22,
                    tint: Colors.black.withValues(alpha: 0.38),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _volumeHudValue == 0
                              ? Icons.volume_off
                              : Icons.volume_up,
                          color: Colors.white,
                          size: 22,
                        ),
                        const SizedBox(width: 8),
                        _InteractiveHudTrack(
                          value: _volumeHudValue / 100.0,
                          onInteractionStart: () => _volumeHudTimer?.cancel(),
                          onInteractionEnd: () {
                            _volumeHudTimer?.cancel();
                            _volumeHudTimer = Timer(
                              const Duration(seconds: 2),
                              () {
                                if (mounted) {
                                  setState(() => _volumeHudValue = -1.0);
                                }
                              },
                            );
                          },
                          onChanged: (ratio) {
                            final newVol = (ratio * 100.0).clamp(0.0, 100.0);
                            notifier.setVolume(newVol);
                            setState(() {
                              _volumeHudValue = newVol;
                            });
                          },
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '${_volumeHudValue.toInt()}%',
                          style: const TextStyle(
                            color: Colors.white,
                            fontFamily: 'JetBrainsMono',
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey('volume-hud-off')),
          ),
        ),

        // Horizontal Scrubbing HUD
        Center(
          child: AnimatedSwitcher(
            duration: context.motionDuration(kMotionFast),
            switchInCurve: kEaseOutStrong,
            switchOutCurve: kEaseInFast,
            child: _isScrubbing
                ? LiquidGlassBox(
                    key: const ValueKey('scrub-hud'),
                    borderRadius: AppRadius.md,
                    blur: 22,
                    tint: Colors.black.withValues(alpha: 0.38),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 16,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _scrubTargetPosition >= _scrubStartPosition
                              ? Icons.fast_forward
                              : Icons.fast_rewind,
                          color: Colors.white,
                          size: 36,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '${_formatDuration(_scrubTargetPosition)} / ${_formatDuration(ref.read(playbackProvider).duration)}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            fontFamily: 'JetBrainsMono',
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          () {
                            final diff = _scrubTargetPosition.inSeconds -
                                _scrubStartPosition.inSeconds;
                            final sign = diff >= 0 ? '+' : '';
                            return '[$sign${diff}s]';
                          }(),
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.primary,
                            fontSize: 13,
                            fontFamily: 'JetBrainsMono',
                          ),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey('scrub-hud-off')),
          ),
        ),

        // Center Play/Pause Feedback Ripple
        IgnorePointer(
          child: Center(
            child: AnimatedSwitcher(
              duration: context.motionDuration(kMotionFast),
              switchInCurve: kEaseOutStrong,
              switchOutCurve: kEaseInFast,
              child: _centerFeedbackIcon != null
                  ? Container(
                      key: const ValueKey('center-feedback'),
                      padding: const EdgeInsets.all(20),
                      decoration: const BoxDecoration(
                        color: Colors.black54,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        _centerFeedbackIcon,
                        color: Colors.white,
                        size: 48,
                      ),
                    )
                  : const SizedBox.shrink(key: ValueKey('center-feedback-off')),
            ),
          ),
        ),

        // Screen Lock Indicator & Toggle
        if (_isLocked)
          Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.only(left: 20),
              child: Container(
                decoration: const BoxDecoration(color: Colors.black54, shape: BoxShape.circle),
                child: IconButton(
                  icon: const Icon(Icons.lock, color: Colors.white, size: 24),
                  tooltip: 'Unlock Controls',
                  onPressed: () => setState(() => _isLocked = false),
                ),
              ),
            ),
          ),

        // Controls HUD Layer
        if (!_isLocked)
          IgnorePointer(
            ignoring: !_visible,
            child: AnimatedOpacity(
              opacity: _visible ? 1.0 : 0.0,
              duration: context.motionDuration(kMotionFast),
              curve: kEaseOutStrong,
              child: Visibility(
                visible: _visible,
                maintainState: true,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    IgnorePointer(
                      child: Container(
                        color: Colors.black.withValues(alpha: 0.24),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 12),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                      // Top Bar
                      LiquidGlassBox(
                        borderRadius: AppRadius.full,
                        blur: 20,
                        tint: Colors.black.withValues(alpha: 0.34),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 2),
                        child: Row(
                          children: [
                            IconButton(
                              tooltip:
                                  widget.isFullscreen ? 'Exit Fullscreen' : 'Back',
                              icon: const Icon(Icons.arrow_back,
                                  color: Colors.white, size: 24),
                              onPressed: widget.onBack,
                            ),
                            const SizedBox(width: 4),
                            if (!widget.isFullscreen) ...[
                              IconButton(
                                tooltip: 'Minimize to Dock',
                                icon: const Icon(Icons.keyboard_arrow_down,
                                    color: Colors.white, size: 28),
                                onPressed: widget.onMinimize,
                              ),
                              const SizedBox(width: 4),
                            ],
                            Expanded(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTextStyle.subheadline.of(context, emphasized: true).copyWith(
                                      color: Colors.white,
                                    ),
                              ),
                            ),
                            if (!widget.isFullscreen &&
                                MediaQuery.of(context).size.width < 540) ...[
                              PopupMenuButton<String>(
                                icon: const Icon(Icons.more_vert,
                                    color: Colors.white, size: 20),
                                tooltip: 'Playback Settings',
                                onSelected: (val) {
                                  if (val == 'audio') {
                                    _showAudioTrackSheet(
                                        context, notifier, ref.read(playbackProvider));
                                  } else if (val == 'subs') {
                                    _showSubtitleTrackSheet(
                                        context, notifier, ref.read(playbackProvider));
                                  } else if (val == 'speed') {
                                    _showSpeedSheet(
                                        context, notifier, ref.read(playbackProvider).rate);
                                  } else if (val == 'fit' &&
                                      widget.onCycleFit != null) {
                                    widget.onCycleFit!();
                                  } else if (val == 'decoder') {
                                    final currentMode =
                                        ref.read(playbackProvider).decoderMode;
                                    final nextMode =
                                        currentMode == DecoderMode.software
                                            ? DecoderMode.auto
                                            : DecoderMode.software;
                                    unawaited(notifier.setDecoderMode(nextMode));
                                  }
                                },
                                itemBuilder: (_) => [
                                  const PopupMenuItem(
                                    value: 'audio',
                                    child: ListTile(
                                      dense: true,
                                      leading: Icon(Icons.audiotrack_outlined),
                                      title: Text('Audio Track'),
                                    ),
                                  ),
                                  const PopupMenuItem(
                                    value: 'subs',
                                    child: ListTile(
                                      dense: true,
                                      leading: Icon(Icons.subtitles_outlined),
                                      title: Text('Subtitles'),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: 'speed',
                                    child: ListTile(
                                      dense: true,
                                      leading: const Icon(Icons.speed),
                                      title: Text('Speed (${ref.read(playbackProvider).rate}x)'),
                                    ),
                                  ),
                                  PopupMenuItem(
                                    value: 'decoder',
                                    child: ListTile(
                                      dense: true,
                                      leading: const Icon(Icons.memory_rounded),
                                      title: Text(
                                        ref.read(playbackProvider).decoderMode ==
                                                DecoderMode.software
                                            ? 'Decoder (SW)'
                                            : 'Decoder (Auto)',
                                      ),
                                    ),
                                  ),
                                if (widget.onCycleFit != null)
                                  const PopupMenuItem(
                                    value: 'fit',
                                    child: ListTile(
                                      dense: true,
                                      leading: Icon(Icons.aspect_ratio),
                                      title: Text('Aspect Ratio'),
                                    ),
                                  ),
                              ],
                            ),
                            IconButton(
                              tooltip: 'Fullscreen',
                              icon: const Icon(
                                Icons.fullscreen,
                                color: Colors.white,
                                size: 24,
                              ),
                              onPressed: widget.onToggleFullscreen,
                            ),
                          ] else ...[
                            IconButton(
                              tooltip: 'Audio Track',
                              icon: const Icon(Icons.audiotrack_outlined,
                                  color: Colors.white, size: 20),
                              onPressed: () => _showAudioTrackSheet(
                                  context, notifier, ref.read(playbackProvider)),
                            ),
                            IconButton(
                              tooltip: 'Subtitles',
                              icon: const Icon(Icons.subtitles_outlined,
                                  color: Colors.white, size: 20),
                              onPressed: () => _showSubtitleTrackSheet(
                                  context, notifier, ref.read(playbackProvider)),
                            ),
                            if (widget.onTogglePip != null)
                              IconButton(
                                tooltip: widget.isPip
                                    ? 'Exit Picture in Picture'
                                    : 'Picture in Picture (PiP)',
                                icon: Icon(
                                  widget.isPip
                                      ? Icons.picture_in_picture_alt
                                      : Icons.picture_in_picture,
                                  color: widget.isPip
                                      ? Theme.of(context).colorScheme.primary
                                      : Colors.white,
                                  size: 20,
                                ),
                                onPressed: widget.onTogglePip,
                              ),
                            Consumer(
                              builder: (context, ref, _) {
                                final speedRate = ref.watch(
                                  playbackProvider.select((s) => s.rate),
                                );
                                return IconButton(
                                  tooltip: 'Speed',
                                  icon: Text(
                                    '${speedRate}x',
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.bold,
                                        fontSize: 12),
                                  ),
                                  onPressed: () => _showSpeedSheet(
                                      context, notifier, speedRate),
                                );
                              },
                            ),
                            if (widget.onCycleFit != null)
                              IconButton(
                                tooltip: 'Aspect Ratio',
                                icon: const Icon(Icons.aspect_ratio,
                                    color: Colors.white, size: 20),
                                onPressed: widget.onCycleFit,
                              ),
                            IconButton(
                              tooltip: 'Lock Screen',
                              icon: const Icon(Icons.lock_open,
                                  color: Colors.white, size: 20),
                              onPressed: () => setState(() {
                                _isLocked = true;
                                _visible = false;
                              }),
                            ),
                            if (!widget.isFullscreen &&
                                widget.onToggleTheater != null)
                              IconButton(
                                tooltip: widget.isTheater
                                    ? 'Default view (t)'
                                    : 'Theater mode (t)',
                                icon: Icon(
                                  widget.isTheater
                                      ? Icons.view_sidebar
                                      : Icons.crop_16_9,
                                  color: Colors.white,
                                  size: 22,
                                ),
                                onPressed: widget.onToggleTheater,
                              ),
                            IconButton(
                              tooltip: widget.isFullscreen
                                  ? 'Exit Fullscreen'
                                  : 'Fullscreen',
                              icon: Icon(
                                widget.isFullscreen
                                    ? Icons.fullscreen_exit
                                    : Icons.fullscreen,
                                color: Colors.white,
                                size: 24,
                              ),
                              onPressed: widget.onToggleFullscreen,
                            ),
                          ],
                        ],
                      ),
                    ),

                    // Center Controls
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          iconSize: 32,
                          color: Colors.white,
                          icon: const Icon(Icons.replay_10),
                          onPressed: canSeek
                              ? () {
                                  _startHideTimer();
                                  _triggerSeekRipple(-10);
                                  notifier.seekBy(const Duration(seconds: -10));
                                }
                              : null,
                        ),
                        const SizedBox(width: 24),
                        if (isBuffering)
                          const SizedBox(
                            width: 52,
                            height: 52,
                            child: CircularProgressIndicator(color: Colors.white, strokeWidth: 3),
                          )
                        else
                          Container(
                            width: 52,
                            height: 52,
                            decoration: const BoxDecoration(
                              color: Colors.white24,
                              shape: BoxShape.circle,
                            ),
                            child: IconButton(
                              iconSize: 32,
                              color: Colors.white,
                              icon: Icon(isPlaying ? Icons.pause : Icons.play_arrow),
                              onPressed: () {
                                _startHideTimer();
                                notifier.togglePlayPause();
                              },
                            ),
                          ),
                        const SizedBox(width: 24),
                        IconButton(
                          iconSize: 32,
                          color: Colors.white,
                          icon: const Icon(Icons.forward_10),
                          onPressed: canSeek
                              ? () {
                                  _startHideTimer();
                                  _triggerSeekRipple(10);
                                  notifier.seekBy(const Duration(seconds: 10));
                                }
                              : null,
                        ),
                      ],
                    ),

                    // Bottom Bar (isolated from 10Hz position ticks)
                    _WatchPlayerTimelineBar(
                      canSeek: canSeek,
                      onScrubStart: () => _hideTimer?.cancel(),
                      onScrubEnd: _startHideTimer,
                      formatDuration: _formatDuration,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  ],
);
  }
}

class _TactileActionPill extends StatefulWidget {
  const _TactileActionPill({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.colorScheme,
    this.isSelected = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final ColorScheme colorScheme;
  final bool isSelected;

  @override
  State<_TactileActionPill> createState() => _TactileActionPillState();
}

class _TactileActionPillState extends State<_TactileActionPill> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = widget.colorScheme;
    final selected = widget.isSelected;
    return Listener(
      onPointerDown: (_) {
        if (!_pressed) setState(() => _pressed = true);
      },
      onPointerUp: (_) {
        if (_pressed) setState(() => _pressed = false);
      },
      onPointerCancel: (_) {
        if (_pressed) setState(() => _pressed = false);
      },
      child: AnimatedScale(
        scale: _pressed ? 0.95 : 1.0,
        duration: context.motionDuration(kMotionFast),
        curve: kEaseOutStrong,
        child: Material(
          color: Colors.transparent,
          shape: AppShape.full,
          child: InkWell(
            onTap: widget.onTap,
            customBorder: AppShape.full,
            child: AnimatedContainer(
              duration: context.motionDuration(kMotionFast),
              curve: kEaseOutStrong,
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 15),
              decoration: ShapeDecoration(
                shape: AppShape.full,
                color: selected
                    ? colorScheme.primary.withValues(alpha: 0.16)
                    : SurfaceLevel.card.colorOf(colorScheme),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    widget.icon,
                    size: 17,
                    color: selected
                        ? colorScheme.primary
                        : colorScheme.onSurface,
                  ),
                  const SizedBox(width: 7),
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: selected
                          ? colorScheme.primary
                          : colorScheme.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AboutSpecRow extends StatelessWidget {
  const _AboutSpecRow({
    required this.label,
    required this.value,
    required this.colorScheme,
  });

  final String label;
  final String value;
  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: AppTextStyle.caption2.of(context, emphasized: true).copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.caption1.of(context).copyWith(
                    color: colorScheme.onSurface,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}
