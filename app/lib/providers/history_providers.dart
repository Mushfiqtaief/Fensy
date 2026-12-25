import 'dart:async';
import 'dart:convert';
import 'package:fensy/catalog/media_dedupe.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class WatchHistoryItem {
  final String id;
  final String mediaId;
  final MediaType mediaType;
  final String title;
  final String? posterUrl;
  final String? bannerUrl;
  final String streamUrl;
  final int positionMs;
  final int durationMs;
  final DateTime lastWatchedAt;
  final bool isCompleted;
  final int? seasonNum;
  final int? episodeNum;
  final String? episodeTitle;
  final bool hiddenFromContinue;
  final String? pluginId;

  const WatchHistoryItem({
    required this.id,
    String? mediaId,
    this.mediaType = MediaType.movie,
    required this.title,
    this.posterUrl,
    this.bannerUrl,
    required this.streamUrl,
    required this.positionMs,
    required this.durationMs,
    required this.lastWatchedAt,
    this.isCompleted = false,
    this.seasonNum,
    this.episodeNum,
    this.episodeTitle,
    this.hiddenFromContinue = false,
    this.pluginId,
  }) : mediaId = mediaId ?? id;

  /// Helper to generate a unique compound ID for episodes or movies
  static String makeId(String mediaId, {int? seasonNum, int? episodeNum}) {
    if (seasonNum != null && episodeNum != null) {
      return '${mediaId}_s${seasonNum}e$episodeNum';
    }
    return mediaId;
  }

  /// Extracts the clean base media ID, stripping trailing compound episode (_s1e2)
  /// or download hash (_498273948) suffixes without corrupting IDs with underscores.
  static String extractBaseMediaId(String id) {
    var clean = id;
    if (clean.contains(RegExp(r'_s\d+e\d+$'))) {
      clean = clean.replaceFirst(RegExp(r'_s\d+e\d+$'), '');
    } else if (clean.contains(RegExp(r'_\d{5,}$'))) {
      clean = clean.replaceFirst(RegExp(r'_\d{5,}$'), '');
    }
    return clean;
  }

  double get progress => durationMs > 0
      ? (positionMs / durationMs).clamp(0.0, 1.0)
      : 0.0;

  String get remainingText {
    if (isCompleted) return 'Completed';
    if (durationMs <= 0) return '';
    final remMs = durationMs - positionMs;
    if (remMs <= 0) return 'Completed';
    final remMins = (remMs / 60000).ceil();
    if (remMins < 60) return '$remMins min left';
    final hours = remMins ~/ 60;
    final mins = remMins % 60;
    return '${hours}h ${mins}m left';
  }

  WatchHistoryItem copyWith({
    String? id,
    String? mediaId,
    MediaType? mediaType,
    String? title,
    String? posterUrl,
    String? bannerUrl,
    String? streamUrl,
    int? positionMs,
    int? durationMs,
    DateTime? lastWatchedAt,
    bool? isCompleted,
    int? seasonNum,
    int? episodeNum,
    String? episodeTitle,
    bool? hiddenFromContinue,
    String? pluginId,
  }) {
    return WatchHistoryItem(
      id: id ?? this.id,
      mediaId: mediaId ?? this.mediaId,
      mediaType: mediaType ?? this.mediaType,
      title: title ?? this.title,
      posterUrl: posterUrl ?? this.posterUrl,
      bannerUrl: bannerUrl ?? this.bannerUrl,
      streamUrl: streamUrl ?? this.streamUrl,
      positionMs: positionMs ?? this.positionMs,
      durationMs: durationMs ?? this.durationMs,
      lastWatchedAt: lastWatchedAt ?? this.lastWatchedAt,
      isCompleted: isCompleted ?? this.isCompleted,
      seasonNum: seasonNum ?? this.seasonNum,
      episodeNum: episodeNum ?? this.episodeNum,
      episodeTitle: episodeTitle ?? this.episodeTitle,
      hiddenFromContinue: hiddenFromContinue ?? this.hiddenFromContinue,
      pluginId: pluginId ?? this.pluginId,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'mediaId': mediaId,
      'mediaType': mediaType.name,
      'title': title,
      'posterUrl': posterUrl,
      'bannerUrl': bannerUrl,
      'streamUrl': streamUrl,
      'positionMs': positionMs,
      'durationMs': durationMs,
      'lastWatchedAt': lastWatchedAt.toIso8601String(),
      'isCompleted': isCompleted,
      'seasonNum': seasonNum,
      'episodeNum': episodeNum,
      'episodeTitle': episodeTitle,
      'hiddenFromContinue': hiddenFromContinue,
      if (pluginId != null) 'pluginId': pluginId,
    };
  }

  factory WatchHistoryItem.fromJson(Map<String, dynamic> json) {
    final rawId = json['id']?.toString() ?? '';
    final rawMediaId = json['mediaId']?.toString();
    final rawType = json['mediaType']?.toString();

    final rawPos = json['positionMs'];
    final positionMs = rawPos is num
        ? rawPos.toInt()
        : (int.tryParse(rawPos?.toString() ?? '') ?? 0);

    final rawDur = json['durationMs'];
    final durationMs = rawDur is num
        ? rawDur.toInt()
        : (int.tryParse(rawDur?.toString() ?? '') ?? 0);

    final rawSeason = json['seasonNum'];
    final seasonNum = rawSeason is num
        ? rawSeason.toInt()
        : int.tryParse(rawSeason?.toString() ?? '');

    final rawEpisode = json['episodeNum'];
    final episodeNum = rawEpisode is num
        ? rawEpisode.toInt()
        : int.tryParse(rawEpisode?.toString() ?? '');

    return WatchHistoryItem(
      id: rawId,
      mediaId:
          (rawMediaId != null && rawMediaId.isNotEmpty) ? rawMediaId : rawId,
      mediaType:
          rawType != null ? MediaItem.parseType(rawType) : MediaType.movie,
      title: json['title']?.toString() ?? '',
      posterUrl: json['posterUrl']?.toString(),
      bannerUrl: json['bannerUrl']?.toString(),
      streamUrl: json['streamUrl']?.toString() ?? '',
      positionMs: positionMs,
      durationMs: durationMs,
      lastWatchedAt:
          DateTime.tryParse(json['lastWatchedAt']?.toString() ?? '') ??
              DateTime.now(),
      isCompleted: json['isCompleted'] == true,
      hiddenFromContinue: json['hiddenFromContinue'] == true,
      seasonNum: seasonNum,
      episodeNum: episodeNum,
      episodeTitle: json['episodeTitle']?.toString(),
      pluginId: json['pluginId']?.toString(),
    );
  }
}

class WatchHistoryNotifier extends StateNotifier<List<WatchHistoryItem>> {
  WatchHistoryNotifier() : super([]) {
    _initFuture = _loadFromPrefs();
  }

  static const _key = 'fensy_watch_history';
  Future<void>? _initFuture;

  Future<void> ensureLoaded() => _initFuture ?? Future.value();
  Future<void> _saveLock = Future.value();

  Future<void> _loadFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          final list = <WatchHistoryItem>[];
          for (final item in decoded) {
            try {
              if (item is Map) {
                final casted = Map<String, dynamic>.from(item);
                var parsed = WatchHistoryItem.fromJson(casted);
                if (parsed.pluginId == null || parsed.pluginId!.isEmpty) {
                  final legacyActive = prefs.getString('fensy_active_plugin_id') ?? 'bdix.circleftp';
                  parsed = parsed.copyWith(pluginId: legacyActive);
                }
                if (parsed.id.isNotEmpty) list.add(parsed);
              }
            } catch (_) {}
          }
          state = list;
        }
      }
    } catch (e, st) {
      AppLogger.error('Library', 'Failed to load persisted data, starting empty: $e', e, st);
    }
  }

  Future<void> updateProgress({
    required String id,
    String? mediaId,
    MediaType mediaType = MediaType.movie,
    required String title,
    String? posterUrl,
    String? bannerUrl,
    required String streamUrl,
    required Duration position,
    required Duration duration,
    int? seasonNum,
    int? episodeNum,
    String? episodeTitle,
    bool? isCompletedOverride,
    bool allowProgressRegression = false,
    String? pluginId,
  }) async {
    if (_initFuture != null) {
      await _initFuture;
    }

    final resolvedMediaId = (mediaId != null && mediaId.isNotEmpty)
        ? WatchHistoryItem.extractBaseMediaId(mediaId)
        : WatchHistoryItem.extractBaseMediaId(id);
    final resolvedId = WatchHistoryItem.makeId(
      resolvedMediaId,
      seasonNum: seasonNum,
      episodeNum: episodeNum,
    );

    // Movies whose titles contain a delimiter ("Film - Part 2") share a base
    // title, so pure-title matching merged unrelated entries. Restrict it to
    // legacy rows saved before mediaId existed (mediaId empty).
    final baseTitleA = title.toLowerCase().split(' - ').first.trim();

    bool matchesForDedupe(WatchHistoryItem item) {
      if (pluginId != null &&
          pluginId.isNotEmpty &&
          item.pluginId != null &&
          item.pluginId!.isNotEmpty &&
          item.pluginId != pluginId) {
        return false;
      }
      if (item.id == resolvedId || item.id == id) return true;
      final itemMediaId = WatchHistoryItem.extractBaseMediaId(
          item.mediaId.isNotEmpty ? item.mediaId : item.id);
      if (itemMediaId == resolvedMediaId &&
          item.seasonNum == seasonNum &&
          item.episodeNum == episodeNum) {
        return true;
      }
      if (item.mediaId.isEmpty &&
          baseTitleA.isNotEmpty &&
          baseTitleA == item.title.toLowerCase().split(' - ').first.trim() &&
          item.seasonNum == seasonNum &&
          item.episodeNum == episodeNum) {
        return true;
      }
      return false;
    }

    final existing = state.where(matchesForDedupe).firstOrNull;

    // Progress must be monotonic. A transient position event (buffering
    // restart at 0:00 after a resume, or the first tick before mpv seeks)
    // must not destroy minutes of stored progress. Deliberate restarts opt in
    // via allowProgressRegression ("Start Over").
    var effectivePositionMs = position.inMilliseconds;
    if (existing != null &&
        !allowProgressRegression &&
        existing.positionMs >= 15000 &&
        effectivePositionMs < existing.positionMs &&
        effectivePositionMs < 15000) {
      effectivePositionMs = existing.positionMs;
    }

    final progressRatio = duration.inMilliseconds > 0
        ? (effectivePositionMs / duration.inMilliseconds)
        : 0.0;
    final isCompleted = isCompletedOverride == true ||
        (duration.inMilliseconds > 0 && progressRatio >= 0.90);

    final updated = WatchHistoryItem(
      id: resolvedId,
      mediaId: resolvedMediaId,
      mediaType: mediaType,
      title: title,
      posterUrl: posterUrl ?? existing?.posterUrl,
      bannerUrl: bannerUrl ?? existing?.bannerUrl,
      streamUrl: streamUrl,
      positionMs: effectivePositionMs,
      durationMs: duration.inMilliseconds,
      lastWatchedAt: DateTime.now(),
      isCompleted: isCompleted,
      seasonNum: seasonNum ?? existing?.seasonNum,
      episodeNum: episodeNum ?? existing?.episodeNum,
      episodeTitle: episodeTitle ?? existing?.episodeTitle,
      // Resuming playback re-surfaces the entry in Continue Watching.
      hiddenFromContinue: false,
      pluginId: pluginId ?? existing?.pluginId,
    );

    final filtered = state.where((item) => !matchesForDedupe(item)).toList();
    final next = [updated, ...filtered];
    state = next.take(100).toList();

    await _saveToPrefs();
  }

  Future<void> removeItem(String id) async {
    if (_initFuture != null) {
      await _initFuture;
    }
    state = state.where((item) => item.id != id).toList();
    await _saveToPrefs();
  }

  /// Removes an entry from the Continue Watching rail only. The record stays
  /// in watch history so the offline recommendation engine keeps its signal;
  /// resuming playback later re-surfaces it in Continue Watching.
  Future<void> removeFromContinueWatching(String id) async {
    if (_initFuture != null) {
      await _initFuture;
    }
    state = [
      for (final item in state)
        if (item.id == id) item.copyWith(hiddenFromContinue: true) else item,
    ];
    await _saveToPrefs();
  }

  Future<void> clearHistory() async {
    state = const [];
    await _saveToPrefs();
  }

  Future<void> flush() async {
    await _saveToPrefs();
  }

  WatchHistoryItem? getItem(String id, {String? pluginId}) {
    if (pluginId != null && pluginId.isNotEmpty) {
      return state
              .where((item) => item.id == id && item.pluginId == pluginId)
              .firstOrNull ??
          state
              .where((item) => item.id == id && item.pluginId == null)
              .firstOrNull;
    }
    return state.where((item) => item.id == id).firstOrNull;
  }

  /// Test seam: seeds state directly (e.g. legacy rows with no mediaId).
  @visibleForTesting
  Future<void> restoreForTest(List<WatchHistoryItem> items) async {
    if (_initFuture != null) {
      await _initFuture;
    }
    state = items;
  }

  Future<void> _saveToPrefs() {
    _saveLock = _saveLock.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final data = jsonEncode(state.map((item) => item.toJson()).toList());
        await prefs.setString(_key, data);
      } catch (_) {}
    });
    return _saveLock;
  }
}

final watchHistoryProvider =
    StateNotifierProvider<WatchHistoryNotifier, List<WatchHistoryItem>>((ref) {
  return WatchHistoryNotifier();
});

/// Pre-indexed normalized watch progress map (`0.0..1.0`) keyed by stream URL
/// and `episodeId` so episode tiles read progress in O(1).
final watchProgressMapProvider = Provider<Map<String, double>>((ref) {
  final history = ref.watch(watchHistoryProvider);
  final map = <String, double>{};
  for (final h in history) {
    final ratio =
        h.durationMs > 0 ? (h.positionMs / h.durationMs).clamp(0.0, 1.0) : 0.0;
    if (h.streamUrl.isNotEmpty) {
      map.putIfAbsent(h.streamUrl, () => ratio);
    }
    if (h.id.isNotEmpty) {
      map.putIfAbsent(h.id, () => ratio);
    }
  }
  return map;
});

final continueWatchingProvider = Provider<List<WatchHistoryItem>>((ref) {
  final history = ref.watch(watchHistoryProvider);
  final activeSource = ref.watch(activeSourceProvider);
  final activePluginId = activeSource?.manifest.id;
  final enabledIds = ref.watch(enabledPluginIdsProvider);
  final seenMediaKeys = <String>{};
  final seenTitles = <String>{};
  final inProgress = <WatchHistoryItem>[];

  for (final item in history) {
    if (enabledIds.isNotEmpty) {
      if (item.pluginId != null && !enabledIds.contains(item.pluginId)) {
        continue;
      }
    } else if (activePluginId != null &&
        item.pluginId != null &&
        item.pluginId != activePluginId) {
      continue;
    }

    final rawMId = item.mediaId.isNotEmpty ? item.mediaId : item.id;
    final mId = WatchHistoryItem.extractBaseMediaId(rawMId);
    final dedupeMediaKey = '${item.pluginId ?? ''}:$mId';

    final cleanTitle = MediaTitleNormalizer.cleanTitle(item.title);
    final season = MediaTitleNormalizer.extractSeasonTag(item.title);
    final dedupeTitleKey =
        '${item.pluginId ?? ''}:${item.mediaType.name}:$cleanTitle:$season';

    if (seenMediaKeys.contains(dedupeMediaKey) ||
        seenTitles.contains(dedupeTitleKey)) {
      continue;
    }

    if (!item.isCompleted &&
        item.positionMs >= 15000 &&
        item.progress > 0.0 &&
        item.progress < 0.90 &&
        !item.hiddenFromContinue) {
      seenMediaKeys.add(dedupeMediaKey);
      seenTitles.add(dedupeTitleKey);
      inProgress.add(item);
    }
  }

  return inProgress.take(5).toList();
});

class FavoritesNotifier extends StateNotifier<List<MediaItem>> {
  FavoritesNotifier() : super(const []) {
    _initFuture = _loadFromPrefs();
  }

  Future<void>? _initFuture;
  static const _key = 'fensy_favorites_list';

  Future<void> ensureLoaded() => _initFuture ?? Future.value();

  Future<void> _loadFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw != null && raw.isNotEmpty) {
        final list = (jsonDecode(raw) as List)
            .map((item) => MediaItem(
                  id: item['id'] as String? ?? '',
                  title: item['title'] as String? ?? '',
                  type: MediaItem.parseType(item['type'] as String?),
                  posterUrl: item['posterUrl'] as String?,
                  bannerUrl: item['bannerUrl'] as String?,
                  year: item['year'] as String?,
                  quality: item['quality'] as String?,
                  duration: item['duration'] as String?,
                  synopsis: item['synopsis'] as String?,
                  pluginId: item['pluginId']?.toString(),
                ))
            .where((item) => item.id.isNotEmpty)
            .toList();
        state = list;
      }
    } catch (e, st) {
      AppLogger.error('Library', 'Failed to load persisted data, starting empty: $e', e, st);
    }
  }

  Future<void> _saveToPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final data = jsonEncode(state
          .map((item) => {
                'id': item.id,
                'title': item.title,
                'type': item.type.name,
                'posterUrl': item.posterUrl,
                'bannerUrl': item.bannerUrl,
                'year': item.year,
                'quality': item.quality,
                'duration': item.duration,
                'synopsis': item.synopsis,
                'pluginId': item.pluginId,
              })
          .toList());
      await prefs.setString(_key, data);
    } catch (_) {}
  }

  bool isFavorite(String id, {MediaItem? item}) {
    if (state.any((m) => m.id == id)) return true;
    if (item != null) {
      for (final alt in item.alternateSources) {
        if (state.any((m) => m.id == alt.id)) return true;
      }
      if (state.any((m) => MediaTitleNormalizer.isMatch(m, item))) return true;
    }
    return false;
  }

  Future<bool> toggle(MediaItem item) async {
    if (_initFuture != null) {
      await _initFuture;
    }
    final exists = isFavorite(item.id, item: item);
    if (exists) {
      final altIds = item.alternateSources.map((s) => s.id).toSet();
      state = state
          .where((m) =>
              m.id != item.id &&
              !altIds.contains(m.id) &&
              !MediaTitleNormalizer.isMatch(m, item))
          .toList();
    } else {
      state = [item, ...state];
    }
    await _saveToPrefs();
    return !exists;
  }

  String exportToJson() {
    return const JsonEncoder.withIndent('  ').convert(
      state
          .map((item) => {
                'id': item.id,
                'title': item.title,
                'type': item.type.name,
                'posterUrl': item.posterUrl,
                'bannerUrl': item.bannerUrl,
                'year': item.year,
                'quality': item.quality,
                'duration': item.duration,
                'synopsis': item.synopsis,
                'pluginId': item.pluginId,
              })
          .toList(),
    );
  }

  Future<int> importFromJson(String jsonString) async {
    try {
      final decoded = jsonDecode(jsonString);
      if (decoded is! List) return 0;
      final imported = decoded
          .map((item) {
            if (item is! Map) return null;
            final id = item['id']?.toString() ?? '';
            final title = item['title']?.toString() ?? '';
            if (id.isEmpty || title.isEmpty) return null;
            return MediaItem(
              id: id,
              title: title,
              type: MediaItem.parseType(item['type']?.toString()),
              posterUrl: item['posterUrl']?.toString(),
              bannerUrl: item['bannerUrl']?.toString(),
              year: item['year']?.toString(),
              quality: item['quality']?.toString(),
              duration: item['duration']?.toString(),
              synopsis: item['synopsis']?.toString(),
              pluginId: item['pluginId']?.toString(),
            );
          })
          .whereType<MediaItem>()
          .toList();

      if (imported.isEmpty) return 0;

      final existingIds = state.map((m) => m.id).toSet();
      final newItems =
          imported.where((m) => !existingIds.contains(m.id)).toList();
      state = [...newItems, ...state];
      await _saveToPrefs();
      return newItems.length;
    } catch (_) {
      return 0;
    }
  }

  Future<void> clear() async {
    state = const [];
    await _saveToPrefs();
  }
}

final favoritesProvider =
    StateNotifierProvider<FavoritesNotifier, List<MediaItem>>((ref) {
  return FavoritesNotifier();
});
