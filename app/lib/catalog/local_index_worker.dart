import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fensy/catalog/category_classifier.dart';
import 'package:fensy/catalog/media_dedupe.dart';
import 'package:fensy/catalog/media_filter.dart';
import 'package:fensy/catalog/ml/feed_bandit.dart';
import 'package:fensy/catalog/ml/feed_generator.dart';
import 'package:fensy/catalog/ml/user_taste_profile.dart';
import 'package:fensy/catalog/ml/vector_math.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/security/encrypted_db_vault.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:sqlite3/sqlite3.dart';

/// Shared pure-Dart SQLite query kernels used both inside [LocalIndexWorker]
/// (background isolate for real/encrypted files) and directly on in-memory
/// test databases inside `LocalIndexService`.
abstract final class LocalIndexQueries {
  static List<String> _parseCsvNames(Object? raw) {
    final s = raw?.toString().trim() ?? '';
    if (s.isEmpty) return const [];
    return s
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  static MediaItem rowToMediaItem(Row row, {String? pluginId}) {
    double? rating;
    try {
      final rawRating = row['rating'];
      if (rawRating is num) {
        rating = rawRating.toDouble();
      } else if (rawRating is String) {
        rating = double.tryParse(rawRating);
      }
    } catch (_) {}

    String? genres;
    try {
      genres = row['genres']?.toString();
    } catch (_) {}

    String? imdbId;
    try {
      imdbId = row['imdb_id']?.toString();
    } catch (_) {}

    int? tmdbId;
    try {
      final rawTmdb = row['tmdb_id'];
      if (rawTmdb is int) {
        tmdbId = rawTmdb;
      } else if (rawTmdb != null) {
        tmdbId = int.tryParse(rawTmdb.toString());
      }
    } catch (_) {}

    List<String> directors = const [];
    try {
      directors = _parseCsvNames(row['directors']);
    } catch (_) {}

    List<String> cast = const [];
    try {
      cast = _parseCsvNames(row['cast_names']);
    } catch (_) {}

    final title = row['title']?.toString() ?? '';
    final synopsis = row['synopsis']?.toString();

    return MediaItem(
      id: row['id']?.toString() ?? '',
      title: title,
      type: MediaItem.parseType(
        row['type']?.toString(),
        title: title,
        synopsis: synopsis,
      ),
      posterUrl: row['poster_url']?.toString(),
      bannerUrl: row['banner_url']?.toString(),
      year: row['year']?.toString(),
      quality: row['quality']?.toString(),
      duration: row['duration_text']?.toString(),
      synopsis: synopsis,
      rating: rating,
      genres: genres,
      pluginId: pluginId,
      imdbId: imdbId,
      tmdbId: tmdbId,
      directors: directors,
      cast: cast,
    );
  }

  static String universalCategoryWhereClause(UniversalCategory category) {
    final recentCutoffSec =
        DateTime.now().subtract(const Duration(days: 365)).millisecondsSinceEpoch ~/
            1000;
    return switch (category) {
      UniversalCategory.movies => "m.type = 'movie'",
      UniversalCategory.tvShows => "m.type = 'series'",
      UniversalCategory.trending => "m.rating >= 7.8",
      UniversalCategory.newReleases =>
        "(m.year >= '2024' OR m.created_at > $recentCutoffSec)",
      UniversalCategory.anime =>
        "(m.genres LIKE '%Animation%' OR m.genres LIKE '%Anime%')",
      UniversalCategory.action =>
        "(m.genres LIKE '%Action%' OR m.genres LIKE '%Sci-Fi%' OR m.genres LIKE '%Science Fiction%')",
      UniversalCategory.drama =>
        "(m.genres LIKE '%Drama%' OR m.genres LIKE '%Romance%')",
      UniversalCategory.thriller =>
        "(m.genres LIKE '%Thriller%' OR m.genres LIKE '%Crime%' OR m.genres LIKE '%Mystery%')",
      UniversalCategory.comedy => "m.genres LIKE '%Comedy%'",
      UniversalCategory.horror => "m.genres LIKE '%Horror%'",
      UniversalCategory.indian =>
        "(m.genres LIKE '%Hindi%' OR m.title LIKE '%[Hindi]%' OR m.title LIKE '%[Tamil]%' OR m.title LIKE '%[Telugu]%')",
      UniversalCategory.forYou => "1=1",
    };
  }

  static List<MapEntry<String, Database>> filterActiveEntries(
    Map<String, Database> dbs,
    Set<String>? pluginIds,
  ) {
    if (pluginIds == null || pluginIds.isEmpty) return dbs.entries.toList();
    return dbs.entries.where((e) => pluginIds.contains(e.key)).toList();
  }

  static List<MediaItem> interleaveRoundRobin(List<List<MediaItem>> sources) {
    final result = <MediaItem>[];
    var maxLen = 0;
    for (final s in sources) {
      if (s.length > maxLen) maxLen = s.length;
    }
    for (var i = 0; i < maxLen; i++) {
      for (final s in sources) {
        if (i < s.length) {
          result.add(s[i]);
        }
      }
    }
    return result;
  }

  static List<CategoryItem> getUniversalCategories(
    Map<String, Database> dbs, {
    Set<String>? pluginIds,
  }) {
    if (dbs.isEmpty) return const [];
    final activeEntries = filterActiveEntries(dbs, pluginIds);
    if (activeEntries.isEmpty) return const [];

    final checkCats = UniversalCategory.values
        .where((c) => c != UniversalCategory.forYou)
        .toList();
    final foundIds = <UniversalCategory>{};

    // Execute a single combined EXISTS select per DB rather than 11 table scans
    for (final entry in activeEntries) {
      if (foundIds.length == checkCats.length) break;
      final missingCats =
          checkCats.where((c) => !foundIds.contains(c)).toList();
      final cols = [
        for (var i = 0; i < missingCats.length; i++)
          'EXISTS(SELECT 1 FROM media_items m WHERE ${universalCategoryWhereClause(missingCats[i])}) AS c$i',
      ].join(', ');
      try {
        final rows = entry.value.select('SELECT $cols');
        if (rows.isNotEmpty) {
          final r = rows.first;
          for (var i = 0; i < missingCats.length; i++) {
            final v = r['c$i'];
            if (v == 1 || v == true) {
              foundIds.add(missingCats[i]);
            }
          }
          continue;
        }
      } catch (_) {}

      // Safe per-category fallback when a minimal test schema omits columns
      for (final cat in missingCats) {
        try {
          final rows = entry.value.select(
            'SELECT 1 FROM media_items m WHERE ${universalCategoryWhereClause(cat)} LIMIT 1',
          );
          if (rows.isNotEmpty) foundIds.add(cat);
        } catch (_) {}
      }
    }

    final available = <CategoryItem>[];
    for (final cat in UniversalCategory.values) {
      if (cat == UniversalCategory.forYou || foundIds.contains(cat)) {
        available.add(CategoryItem(id: cat.id, name: cat.label));
      }
    }
    return available;
  }

  static List<MediaItem> searchAll(
    Map<String, Database> dbs,
    String query, {
    Set<String>? pluginIds,
    int limit = 50,
  }) {
    final trimmed = query.trim();
    if (trimmed.isEmpty || dbs.isEmpty) return const [];
    final activeEntries = filterActiveEntries(dbs, pluginIds);
    if (activeEntries.isEmpty) return const [];

    final all = <MediaItem>[];
    for (final entry in activeEntries) {
      all.addAll(
        _searchSingleDb(entry.value, trimmed, pluginId: entry.key, limit: limit),
      );
    }
    return MediaTitleNormalizer.deduplicate(all);
  }

  static List<MediaItem> _searchSingleDb(
    Database db,
    String query, {
    required String pluginId,
    int limit = 50,
  }) {
    try {
      final terms = query
          .split(RegExp(r'\s+'))
          .where((t) => t.isNotEmpty)
          .map((t) => '"${t.replaceAll('"', '""')}"*')
          .join(' ');

      if (terms.isNotEmpty) {
        try {
          final ftsRows = db.select('''
            SELECT m.*
            FROM media_fts f
            JOIN media_items m ON m.rowid = f.rowid
            WHERE media_fts MATCH ?
            ORDER BY bm25(media_fts, 5.0, 1.0, 2.0) ASC
            LIMIT ?
          ''', [terms, limit]);

          final results = ftsRows
              .map((r) => rowToMediaItem(r, pluginId: pluginId))
              .where((item) =>
                  !MediaFilter.isNonVideoMedia(item.title, item.synopsis))
              .toList();
          if (results.isNotEmpty) return results;
        } catch (_) {}
      }

      final likePattern = '%$query%';
      final likeRows = db.select('''
        SELECT m.*
        FROM media_items m
        WHERE (m.title LIKE ? OR m.synopsis LIKE ?)
        ORDER BY m.created_at DESC
        LIMIT ?
      ''', [likePattern, likePattern, limit]);

      return likeRows
          .map((r) => rowToMediaItem(r, pluginId: pluginId))
          .where(
              (item) => !MediaFilter.isNonVideoMedia(item.title, item.synopsis))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  static List<MediaItem> getCatalogByUniversalCategory(
    Map<String, Database> dbs,
    UniversalCategory category, {
    Set<String>? pluginIds,
    int page = 1,
    int limit = 20,
  }) {
    if (dbs.isEmpty) return const [];
    final activeEntries = filterActiveEntries(dbs, pluginIds);
    if (activeEntries.isEmpty) return const [];

    final offset = (page - 1) * limit;
    final whereClause = universalCategoryWhereClause(category);
    final orderBy = category == UniversalCategory.trending
        ? 'm.rating DESC, m.created_at DESC'
        : 'm.created_at DESC';

    final nested = <List<MediaItem>>[];
    for (final entry in activeEntries) {
      final pid = entry.key;
      try {
        final rows = entry.value.select('''
          SELECT m.*
          FROM media_items m
          WHERE $whereClause
          ORDER BY $orderBy
          LIMIT ? OFFSET ?
        ''', [limit, offset]);
        nested.add(
          rows
              .map((r) => rowToMediaItem(r, pluginId: pid))
              .where((item) =>
                  !MediaFilter.isNonVideoMedia(item.title, item.synopsis))
              .toList(),
        );
      } catch (_) {
        nested.add(const []);
      }
    }

    final interleaved = interleaveRoundRobin(nested);
    return MediaTitleNormalizer.deduplicate(interleaved);
  }

  static List<MediaItem> getCatalogByCategory(
    Map<String, Database> dbs,
    String categoryId, {
    String? pluginId,
    int page = 1,
    int limit = 20,
  }) {
    final cat = UniversalCategory.fromId(categoryId);
    if (cat != null) {
      return getCatalogByUniversalCategory(dbs, cat, page: page, limit: limit);
    }

    final targetDbs = pluginId != null
        ? (dbs.containsKey(pluginId)
            ? [MapEntry(pluginId, dbs[pluginId]!)]
            : const <MapEntry<String, Database>>[])
        : dbs.entries.toList();

    if (targetDbs.isEmpty) return const [];
    final offset = (page - 1) * limit;

    final flattened = <MediaItem>[];
    for (final entry in targetDbs) {
      final pid = entry.key;
      try {
        final rows = entry.value.select('''
          SELECT m.*
          FROM media_items m
          WHERE (m.category_id = ? OR m.sub_category_id = ?)
          ORDER BY m.created_at DESC
          LIMIT ? OFFSET ?
        ''', [categoryId, categoryId, limit, offset]);
        flattened.addAll(
          rows
              .map((r) => rowToMediaItem(r, pluginId: pid))
              .where((item) =>
                  !MediaFilter.isNonVideoMedia(item.title, item.synopsis)),
        );
      } catch (_) {}
    }
    return MediaTitleNormalizer.deduplicate(flattened);
  }

  static List<CategoryItem> getCategories(
    Map<String, Database> dbs, {
    String? pluginId,
    String? lastMountedPluginId,
  }) {
    final targetDbs = pluginId != null
        ? (dbs.containsKey(pluginId) ? [dbs[pluginId]!] : const <Database>[])
        : (lastMountedPluginId != null && dbs.containsKey(lastMountedPluginId)
            ? [dbs[lastMountedPluginId]!]
            : dbs.values.toList());

    for (final db in targetDbs) {
      try {
        final rows = db.select('''
          SELECT id, name, parent_id
          FROM categories
          ORDER BY name ASC
        ''');
        if (rows.isNotEmpty) {
          final parentCategories = <CategoryItem>[];
          final childrenMap = <String, List<CategoryItem>>{};

          for (final r in rows) {
            final id = r['id']?.toString() ?? '';
            final name = r['name']?.toString() ?? '';
            final parentId = r['parent_id']?.toString();
            final isParent = parentId == null || parentId.isEmpty;

            if (MediaFilter.isBlockedCategoryId(id) ||
                MediaFilter.isNonVideoCategory(name)) {
              continue;
            }

            if (isParent) {
              parentCategories.add(CategoryItem(
                id: id,
                name: name,
                parentId: null,
                children: const [],
              ));
            } else {
              childrenMap.putIfAbsent(parentId, () => []).add(
                    CategoryItem(
                      id: id,
                      name: name,
                      parentId: parentId,
                    ),
                  );
            }
          }

          if (parentCategories.isNotEmpty) {
            return parentCategories.map((p) {
              final kids = childrenMap[p.id] ?? const [];
              return p.copyWith(children: kids);
            }).toList();
          }
        }
      } catch (_) {}
    }

    return UniversalCategory.categoryItems;
  }

  static List<MediaItem> getPersonalizedFeed(
    Map<String, Database> dbs, {
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    required Map<String, int> impressionCounts,
    required FeedScoringWeights weights,
    Set<String>? pluginIds,
    int page = 1,
    int limit = 30,
    Set<String> excludeIds = const {},
    int? count,
    double diversityLambda = 0.65,
  }) {
    if (dbs.isEmpty) return const [];
    final activeEntries = filterActiveEntries(dbs, pluginIds);
    if (activeEntries.isEmpty) return const [];

    final effectiveLimit = count ?? limit;
    final offset = math.max(0, (page - 1) * limit);

    final allExcludeIds = <String>{...excludeIds};
    final franchiseAnchors = <String>{};
    final historyAndFavIds = <String>{};

    for (final h in history) {
      final mId = h.mediaId.isNotEmpty ? h.mediaId : h.id;
      if (h.isCompleted || h.progress >= 0.85) {
        allExcludeIds.add(mId);
      }
      final root = FeedGenerator.extractFranchiseRoot(h.title);
      if (root.isNotEmpty) franchiseAnchors.add(root);
      historyAndFavIds.add(mId);
    }
    historyAndFavIds.addAll(favoriteIds);

    final sharedHistoryVectors = <String, Uint8List>{};
    final genreTally = <String, int>{};

    if (historyAndFavIds.isNotEmpty) {
      final queryIds = historyAndFavIds.take(100).toList();
      final placeholders = List.filled(queryIds.length, '?').join(',');
      for (final entry in activeEntries) {
        try {
          final rows = entry.value.select('''
            SELECT id, title, genres, embedding FROM media_items
            WHERE id IN ($placeholders)
          ''', queryIds);
          for (final r in rows) {
            final id = r['id']?.toString() ?? '';
            final raw = r['embedding'];
            if (raw is Uint8List && raw.length == 256) {
              sharedHistoryVectors[id] = VectorMath.ensureAligned(raw);
            } else if (raw is List<int> && raw.length == 256) {
              sharedHistoryVectors[id] =
                  VectorMath.ensureAligned(Uint8List.fromList(raw));
            }
            final title = r['title']?.toString() ?? '';
            if (title.isNotEmpty) {
              final root = FeedGenerator.extractFranchiseRoot(title);
              if (root.isNotEmpty) franchiseAnchors.add(root);
            }
            final genres = r['genres']?.toString();
            for (final token in FeedGenerator.parseGenreTokens(genres)) {
              genreTally[token] = (genreTally[token] ?? 0) + 1;
            }
          }
        } catch (_) {}
      }
    }

    final topUserGenres = (genreTally.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value)))
        .take(3)
        .map((e) => e.key)
        .toList();

    final perDbCandidates = <List<MediaItem>>[];
    final itemVectors = <String, Uint8List>{...sharedHistoryVectors};

    void collectRows(
      ResultSet rows,
      String pid,
      List<MediaItem> list,
      Set<String> seenDbIds,
    ) {
      for (final row in rows) {
        final id = row['id']?.toString() ?? '';
        if (id.isEmpty ||
            allExcludeIds.contains(id) ||
            !seenDbIds.add(id)) {
          continue;
        }
        final item = rowToMediaItem(row, pluginId: pid);
        if (MediaFilter.isNonVideoMedia(item.title, item.synopsis)) continue;
        list.add(item);

        final raw = row['embedding'];
        if (raw is Uint8List && raw.length == 256) {
          itemVectors[item.id] = VectorMath.ensureAligned(raw);
        } else if (raw is List<int> && raw.length == 256) {
          itemVectors[item.id] =
              VectorMath.ensureAligned(Uint8List.fromList(raw));
        }
      }
    }

    final rng = math.Random();
    for (final entry in activeEntries) {
      final pid = entry.key;
      final db = entry.value;
      final list = <MediaItem>[];
      final seenDbIds = <String>{};

      // Channel 1: Recent Uploads (index-backed ORDER BY m.created_at DESC)
      try {
        final recentRows = db.select('''
          SELECT m.* FROM media_items m
          ORDER BY m.created_at DESC
          LIMIT ? OFFSET ?
        ''', [effectiveLimit * 3, offset]);
        collectRows(recentRows, pid, list, seenDbIds);
      } catch (_) {}

      if (page == 1) {
        // Channel 2: Franchise & Sequel Matches via FTS5 (only scan table when FTS5 unavailable)
        for (final anchor in franchiseAnchors.take(4)) {
          if (anchor.length < 3) continue;
          var ftsAvailable = true;
          try {
            final safeAnchor = '"${anchor.replaceAll('"', '""')}"*';
            final fRows = db.select('''
              SELECT m.* FROM media_fts f
              JOIN media_items m ON m.rowid = f.rowid
              WHERE media_fts MATCH ?
              LIMIT 10
            ''', [safeAnchor]);
            collectRows(fRows, pid, list, seenDbIds);
          } catch (_) {
            ftsAvailable = false;
          }
          if (!ftsAvailable) {
            try {
              final fRows = db.select('''
                SELECT m.* FROM media_items m
                WHERE LOWER(m.title) LIKE ?
                LIMIT 10
              ''', ['%$anchor%']);
              collectRows(fRows, pid, list, seenDbIds);
            } catch (_) {}
          }
        }

        // Channel 3: Taste-Matched Genre Recall via FTS5 (indexed)
        for (final genre in topUserGenres) {
          var ftsAvailable = true;
          try {
            final safeGenre = '"${genre.replaceAll('"', '""')}"*';
            final gRows = db.select('''
              SELECT m.* FROM media_fts f
              JOIN media_items m ON m.rowid = f.rowid
              WHERE media_fts MATCH ?
              LIMIT 45
            ''', [safeGenre]);
            collectRows(gRows, pid, list, seenDbIds);
          } catch (_) {
            ftsAvailable = false;
          }
          if (!ftsAvailable) {
            try {
              final gRows = db.select('''
                SELECT m.* FROM media_items m
                WHERE LOWER(m.genres) LIKE ?
                ORDER BY m.rating DESC, m.created_at DESC
                LIMIT 45
              ''', ['%$genre%']);
              collectRows(gRows, pid, list, seenDbIds);
            } catch (_) {}
          }
        }

        // Channel 4: High-Rated Evergreen Gems (index-backed on m.rating DESC)
        try {
          final topRows = db.select('''
            SELECT m.* FROM media_items m
            WHERE m.rating >= 7.5
            ORDER BY m.rating DESC, m.created_at DESC
            LIMIT 60
          ''');
          collectRows(topRows, pid, list, seenDbIds);
        } catch (_) {}

        // Channel 5: O(1) Deep Catalog Exploration Reservoir via bounded rowid slice
        try {
          final maxRow = db.select('SELECT MAX(rowid) AS mx FROM media_items');
          final maxRowId = (maxRow.isNotEmpty ? (maxRow.first['mx'] as int?) : null) ?? 0;
          if (maxRowId > 40) {
            final startRow = 1 + rng.nextInt(math.max(1, maxRowId - 35));
            final expRows = db.select('''
              SELECT m.* FROM media_items m
              WHERE m.rowid >= ?
              LIMIT 35
            ''', [startRow]);
            collectRows(expRows, pid, list, seenDbIds);
          }
        } catch (_) {}
      }

      perDbCandidates.add(list);
    }

    final interleavedCandidates = interleaveRoundRobin(perDbCandidates);
    final deduplicatedCandidates =
        MediaTitleNormalizer.deduplicate(interleavedCandidates);
    if (deduplicatedCandidates.isEmpty) return const [];

    final tasteProfile = UserTasteProfile.buildDualCentroids(
      history: history,
      favoriteIds: favoriteIds,
      itemVectors: itemVectors,
    );

    return FeedGenerator.rankCompositeFeed(
      profile: tasteProfile,
      candidates: deduplicatedCandidates,
      itemVectors: itemVectors,
      franchiseAnchors: franchiseAnchors,
      impressionCounts: impressionCounts,
      weights: weights,
      count: effectiveLimit,
      diversityLambda: diversityLambda,
    );
  }

  static List<MediaItem> getRelatedItems(
    Map<String, Database> dbs,
    String itemId, {
    int count = 15,
  }) {
    if (dbs.isEmpty) return const [];

    final candidates = <MediaItem>[];
    final seenIds = <String>{};
    final itemVectors = <String, Uint8List>{};
    String? refTitle;
    String? refGenres;

    for (final entry in dbs.entries) {
      try {
        final refRow = entry.value.select('''
          SELECT id, title, genres, embedding FROM media_items WHERE id = ? LIMIT 1
        ''', [itemId]);
        if (refRow.isNotEmpty) {
          refTitle = refRow.first['title']?.toString();
          refGenres = refRow.first['genres']?.toString();
          final raw = refRow.first['embedding'];
          if (raw is Uint8List && raw.length == 256) {
            itemVectors[itemId] = VectorMath.ensureAligned(raw);
          } else if (raw is List<int> && raw.length == 256) {
            itemVectors[itemId] =
                VectorMath.ensureAligned(Uint8List.fromList(raw));
          }
          break;
        }
      } catch (_) {}
    }

    final refRoot = refTitle != null && refTitle.isNotEmpty
        ? FeedGenerator.extractFranchiseRoot(refTitle)
        : '';
    final refGenreTokens = FeedGenerator.parseGenreTokens(refGenres);

    void addRelatedRows(ResultSet rows, String pid) {
      for (final row in rows) {
        final id = row['id']?.toString() ?? '';
        if (id.isEmpty || !seenIds.add(id)) continue;
        final item = rowToMediaItem(row, pluginId: pid);
        if (MediaFilter.isNonVideoMedia(item.title, item.synopsis)) continue;
        candidates.add(item);
        final raw = row['embedding'];
        if (raw is Uint8List && raw.length == 256) {
          itemVectors[item.id] = VectorMath.ensureAligned(raw);
        } else if (raw is List<int> && raw.length == 256) {
          itemVectors[item.id] =
              VectorMath.ensureAligned(Uint8List.fromList(raw));
        }
      }
    }

    for (final entry in dbs.entries) {
      final pid = entry.key;
      final db = entry.value;

      if (refRoot.length >= 3) {
        try {
          final safeRoot = '"${refRoot.replaceAll('"', '""')}"*';
          addRelatedRows(
            db.select('''
              SELECT m.* FROM media_fts f
              JOIN media_items m ON m.rowid = f.rowid
              WHERE media_fts MATCH ?
              LIMIT 20
            ''', [safeRoot]),
            pid,
          );
        } catch (_) {}
      }

      if (refGenreTokens.isNotEmpty) {
        final primaryGenre = refGenreTokens.first;
        var ftsAvailable = true;
        try {
          final safeGenre = '"${primaryGenre.replaceAll('"', '""')}"*';
          addRelatedRows(
            db.select('''
              SELECT m.* FROM media_fts f
              JOIN media_items m ON m.rowid = f.rowid
              WHERE media_fts MATCH ?
              LIMIT 80
            ''', [safeGenre]),
            pid,
          );
        } catch (_) {
          ftsAvailable = false;
        }
        if (!ftsAvailable) {
          try {
            addRelatedRows(
              db.select('''
                SELECT m.* FROM media_items m
                WHERE LOWER(m.genres) LIKE ?
                ORDER BY m.rating DESC, m.created_at DESC
                LIMIT 80
              ''', ['%$primaryGenre%']),
              pid,
            );
          } catch (_) {}
        }
      }

      try {
        addRelatedRows(
          db.select('''
            SELECT m.* FROM media_items m
            ORDER BY m.created_at DESC
            LIMIT 160
          '''),
          pid,
        );
      } catch (_) {}
    }

    final deduped = MediaTitleNormalizer.deduplicate(candidates);
    return FeedGenerator.findRelatedItems(
      referenceItemId: itemId,
      candidates: deduped,
      itemVectors: itemVectors,
      count: count,
    );
  }
}

/// Persistent background isolate that executes all file-backed SQLite queries
/// and `FensyEncryptedDbVfs` ChaCha20/HMAC page decryptions off the main UI isolate.
class LocalIndexWorker {
  LocalIndexWorker._();
  static final LocalIndexWorker instance = LocalIndexWorker._();

  Isolate? _isolate;
  SendPort? _sendPort;
  ReceivePort? _receivePort;
  ReceivePort? _exitPort;
  ReceivePort? _errorPort;
  Future<void>? _starting;
  int _nextReqId = 1;
  final Map<int, Completer<Object?>> _pending = {};
  final Map<String, ({String dbPath, Uint8List? masterKey, Uint8List? legacyMasterKey})>
      _mountedConfigs = {};

  void _cleanupIsolatePorts() {
    _sendPort = null;
    _isolate = null;
    _receivePort?.close();
    _receivePort = null;
    _exitPort?.close();
    _exitPort = null;
    _errorPort?.close();
    _errorPort = null;
  }

  void _failPending(String reason) {
    if (_pending.isEmpty) return;
    final pending = Map<int, Completer<Object?>>.from(_pending);
    _pending.clear();
    for (final c in pending.values) {
      if (!c.isCompleted) {
        c.completeError(StateError(reason));
      }
    }
  }

  void _handleWorkerCrash(String reason) {
    AppLogger.error('LocalIndexWorker', 'Worker isolate crashed: $reason');
    _cleanupIsolatePorts();
    _starting = null;
    _failPending('LocalIndexWorker exited unexpectedly: $reason');
    if (_mountedConfigs.isNotEmpty) {
      // Silently respawn & remount persisted DB configs on next microtask.
      unawaited(_ensureStarted().catchError((_) {}));
    }
  }

  Future<Object?> _sendRaw(
    SendPort port,
    String op, [
    Map<String, dynamic>? args,
  ]) {
    final id = _nextReqId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send(<String, dynamic>{
      'id': id,
      'op': op,
      if (args != null) ...args,
    });
    return completer.future;
  }

  Future<void> _ensureStarted() {
    if (_sendPort != null) return Future.value();
    if (_starting != null) return _starting!;

    final startCompleter = Completer<void>();
    _starting = startCompleter.future;

    () async {
      final rx = ReceivePort();
      final exitRx = ReceivePort();
      final errRx = ReceivePort();
      _receivePort = rx;
      _exitPort = exitRx;
      _errorPort = errRx;
      final readyCompleter = Completer<SendPort>();

      rx.listen((msg) {
        if (msg is SendPort) {
          if (!readyCompleter.isCompleted) readyCompleter.complete(msg);
          return;
        }
        if (msg is Map) {
          final reqId = msg['id'] as int?;
          if (reqId == null) return;
          final c = _pending.remove(reqId);
          if (c == null) return;
          final err = msg['error'] as String?;
          if (err != null) {
            c.completeError(StateError(err));
          } else {
            c.complete(msg['result']);
          }
        }
      });

      exitRx.listen((_) {
        if (_receivePort == rx) {
          _handleWorkerCrash('isolate exited');
        }
      });
      errRx.listen((err) {
        if (_receivePort == rx) {
          _handleWorkerCrash('$err');
        }
      });

      _isolate = await Isolate.spawn(
        _workerMain,
        rx.sendPort,
        onExit: exitRx.sendPort,
        onError: errRx.sendPort,
        debugName: 'LocalIndexWorker',
      );
      final workerPort = await readyCompleter.future;
      if (_mountedConfigs.isNotEmpty) {
        for (final entry in _mountedConfigs.entries.toList()) {
          await _sendRaw(workerPort, 'mount', {
            'pluginId': entry.key,
            'dbPath': entry.value.dbPath,
            if (entry.value.masterKey != null) 'masterKey': entry.value.masterKey,
            if (entry.value.legacyMasterKey != null)
              'legacyMasterKey': entry.value.legacyMasterKey,
          });
        }
      }
      _sendPort = workerPort;
      if (!startCompleter.isCompleted) startCompleter.complete();
    }().catchError((Object e, StackTrace st) {
      _cleanupIsolatePorts();
      _failPending('LocalIndexWorker failed to start: $e');
      if (!startCompleter.isCompleted) startCompleter.completeError(e, st);
      _starting = null;
    });

    return startCompleter.future;
  }

  Future<T> _request<T>(String op, [Map<String, dynamic>? args]) async {
    await _ensureStarted();
    final port = _sendPort;
    if (port == null) {
      throw StateError('LocalIndexWorker unavailable');
    }
    final res = await _sendRaw(port, op, args);
    return res as T;
  }

  Future<bool> mount({
    required String pluginId,
    required String dbPath,
    Uint8List? masterKey,
    Uint8List? legacyMasterKey,
  }) async {
    _mountedConfigs[pluginId] = (
      dbPath: dbPath,
      masterKey: masterKey,
      legacyMasterKey: legacyMasterKey,
    );
    return _request<bool>('mount', {
      'pluginId': pluginId,
      'dbPath': dbPath,
      if (masterKey != null) 'masterKey': masterKey,
      if (legacyMasterKey != null) 'legacyMasterKey': legacyMasterKey,
    });
  }

  Future<void> unmount(String pluginId) async {
    _mountedConfigs.remove(pluginId);
    if (_sendPort == null) return;
    await _request<bool>('unmount', {'pluginId': pluginId});
  }

  Future<void> disposeAll() async {
    _mountedConfigs.clear();
    if (_sendPort == null) return;
    await _request<bool>('dispose_all');
  }

  Future<List<CategoryItem>> getUniversalCategories({
    Set<String>? pluginIds,
  }) async {
    final raw = await _request<List<dynamic>>('universal_categories', {
      if (pluginIds != null) 'pluginIds': pluginIds.toList(),
    });
    return raw
        .cast<Map>()
        .map((m) => CategoryItem(
              id: m['id']?.toString() ?? '',
              name: m['name']?.toString() ?? '',
            ))
        .toList();
  }

  Future<List<CategoryItem>> getCategories({
    String? pluginId,
    String? lastMountedPluginId,
  }) async {
    final raw = await _request<List<dynamic>>('categories', {
      if (pluginId != null) 'pluginId': pluginId,
      if (lastMountedPluginId != null)
        'lastMountedPluginId': lastMountedPluginId,
    });
    CategoryItem decodeCat(Map m) {
      final kids = (m['children'] as List?)
              ?.cast<Map>()
              .map(decodeCat)
              .toList() ??
          const <CategoryItem>[];
      return CategoryItem(
        id: m['id']?.toString() ?? '',
        name: m['name']?.toString() ?? '',
        parentId: m['parentId']?.toString(),
        children: kids,
      );
    }

    return raw.cast<Map>().map(decodeCat).toList();
  }

  Future<List<MediaItem>> getCatalogByUniversalCategory(
    UniversalCategory category, {
    Set<String>? pluginIds,
    int page = 1,
    int limit = 20,
  }) async {
    final raw = await _request<List<dynamic>>('catalog_universal', {
      'categoryId': category.id,
      if (pluginIds != null) 'pluginIds': pluginIds.toList(),
      'page': page,
      'limit': limit,
    });
    return raw
        .cast<Map>()
        .map((m) => MediaItem.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  Future<List<MediaItem>> getCatalogByCategory(
    String categoryId, {
    String? pluginId,
    int page = 1,
    int limit = 20,
  }) async {
    final raw = await _request<List<dynamic>>('catalog_category', {
      'categoryId': categoryId,
      if (pluginId != null) 'pluginId': pluginId,
      'page': page,
      'limit': limit,
    });
    return raw
        .cast<Map>()
        .map((m) => MediaItem.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  Future<List<MediaItem>> searchAll(
    String query, {
    Set<String>? pluginIds,
    int limit = 50,
  }) async {
    final raw = await _request<List<dynamic>>('search', {
      'query': query,
      if (pluginIds != null) 'pluginIds': pluginIds.toList(),
      'limit': limit,
    });
    return raw
        .cast<Map>()
        .map((m) => MediaItem.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  Future<List<MediaItem>> getPersonalizedFeed({
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    required Map<String, int> impressionCounts,
    required FeedScoringWeights weights,
    Set<String>? pluginIds,
    int page = 1,
    int limit = 30,
    Set<String> excludeIds = const {},
    int? count,
    double diversityLambda = 0.65,
  }) async {
    final raw = await _request<List<dynamic>>('personalized_feed', {
      'history': history.map((h) => h.toJson()).toList(),
      'favoriteIds': favoriteIds,
      'impressionCounts': impressionCounts,
      'weights': weights.toJson(),
      if (pluginIds != null) 'pluginIds': pluginIds.toList(),
      'page': page,
      'limit': limit,
      'excludeIds': excludeIds.toList(),
      if (count != null) 'count': count,
      'diversityLambda': diversityLambda,
    });
    return raw
        .cast<Map>()
        .map((m) => MediaItem.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  Future<List<MediaItem>> getRelatedItems(
    String itemId, {
    int count = 15,
  }) async {
    final raw = await _request<List<dynamic>>('related_items', {
      'itemId': itemId,
      'count': count,
    });
    return raw
        .cast<Map>()
        .map((m) => MediaItem.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  void shutdownForTest() {
    _isolate?.kill(priority: Isolate.immediate);
    _cleanupIsolatePorts();
    _mountedConfigs.clear();
    _starting = null;
    _pending.clear();
  }
}

void _workerMain(SendPort mainPort) {
  final rx = ReceivePort();
  mainPort.send(rx.sendPort);

  final dbs = <String, Database>{};
  final dbPaths = <String, String>{};
  String? lastMountedPluginId;

  Map<String, dynamic> encodeCat(CategoryItem c) => {
        'id': c.id,
        'name': c.name,
        if (c.parentId != null) 'parentId': c.parentId,
        if (c.children.isNotEmpty)
          'children': c.children.map(encodeCat).toList(),
      };

  rx.listen((msg) {
    if (msg is! Map) return;
    final id = msg['id'] as int?;
    final op = msg['op'] as String?;
    try {
      Object? result;
      switch (op) {
        case 'mount':
          final pluginId = msg['pluginId'] as String;
          final targetPath = msg['dbPath'] as String;
          final masterKey = msg['masterKey'] as Uint8List?;
          final legacyMasterKey = msg['legacyMasterKey'] as Uint8List?;
          final existing = dbPaths[pluginId];
          if (existing == targetPath && dbs.containsKey(pluginId)) {
            lastMountedPluginId = pluginId;
            result = true;
            break;
          }
          final isEncrypted = Fsvp1Storage.isEncryptedDbFile(targetPath);
          final Database db;
          if (isEncrypted) {
            if (masterKey == null) {
              throw StateError('Master key missing for encrypted DB mount');
            }
            FensyEncryptedDbVfs.ensureRegistered(
              masterKey,
              legacyMasterKey: legacyMasterKey,
            );
            db = sqlite3.open(
              targetPath,
              vfs: FensyEncryptedDbVfs.vfsName,
              mode: OpenMode.readOnly,
            );
            try {
              db.execute('PRAGMA busy_timeout = 5000;');
              db.execute('PRAGMA cache_size = -12000;');
              db.execute('PRAGMA temp_store = MEMORY;');
            } catch (_) {}
          } else {
            db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
            try {
              db.execute('PRAGMA busy_timeout = 5000;');
              db.execute('PRAGMA cache_size = -12000;');
              db.execute('PRAGMA mmap_size = 67108864;');
              db.execute('PRAGMA temp_store = MEMORY;');
            } catch (_) {}
          }
          final old = dbs.remove(pluginId);
          try {
            old?.dispose();
          } catch (_) {}
          dbs[pluginId] = db;
          dbPaths[pluginId] = targetPath;
          lastMountedPluginId = pluginId;
          result = true;

        case 'unmount':
          final pluginId = msg['pluginId'] as String;
          final old = dbs.remove(pluginId);
          dbPaths.remove(pluginId);
          try {
            old?.dispose();
          } catch (_) {}
          result = true;

        case 'dispose_all':
          for (final db in dbs.values) {
            try {
              db.dispose();
            } catch (_) {}
          }
          dbs.clear();
          dbPaths.clear();
          lastMountedPluginId = null;
          result = true;

        case 'universal_categories':
          final pluginIds = (msg['pluginIds'] as List?)
              ?.map((e) => e.toString())
              .toSet();
          final cats =
              LocalIndexQueries.getUniversalCategories(dbs, pluginIds: pluginIds);
          result = cats.map(encodeCat).toList();

        case 'categories':
          final pluginId = msg['pluginId'] as String?;
          final lastId =
              (msg['lastMountedPluginId'] as String?) ?? lastMountedPluginId;
          final cats = LocalIndexQueries.getCategories(
            dbs,
            pluginId: pluginId,
            lastMountedPluginId: lastId,
          );
          result = cats.map(encodeCat).toList();

        case 'catalog_universal':
          final cat = UniversalCategory.fromId(msg['categoryId'] as String) ??
              UniversalCategory.movies;
          final pluginIds = (msg['pluginIds'] as List?)
              ?.map((e) => e.toString())
              .toSet();
          final page = (msg['page'] as int?) ?? 1;
          final limit = (msg['limit'] as int?) ?? 20;
          final items = LocalIndexQueries.getCatalogByUniversalCategory(
            dbs,
            cat,
            pluginIds: pluginIds,
            page: page,
            limit: limit,
          );
          result = items.map((e) => e.toJson()).toList();

        case 'catalog_category':
          final catId = msg['categoryId'] as String;
          final pluginId = msg['pluginId'] as String?;
          final page = (msg['page'] as int?) ?? 1;
          final limit = (msg['limit'] as int?) ?? 20;
          final items = LocalIndexQueries.getCatalogByCategory(
            dbs,
            catId,
            pluginId: pluginId,
            page: page,
            limit: limit,
          );
          result = items.map((e) => e.toJson()).toList();

        case 'search':
          final query = msg['query'] as String;
          final pluginIds = (msg['pluginIds'] as List?)
              ?.map((e) => e.toString())
              .toSet();
          final limit = (msg['limit'] as int?) ?? 50;
          final items = LocalIndexQueries.searchAll(
            dbs,
            query,
            pluginIds: pluginIds,
            limit: limit,
          );
          result = items.map((e) => e.toJson()).toList();

        case 'personalized_feed':
          final rawHist = (msg['history'] as List?) ?? const [];
          final history = rawHist
              .cast<Map>()
              .map((m) => WatchHistoryItem.fromJson(Map<String, dynamic>.from(m)))
              .toList();
          final favIds = (msg['favoriteIds'] as List?)
                  ?.map((e) => e.toString())
                  .toList() ??
              const <String>[];
          final impRaw = (msg['impressionCounts'] as Map?) ?? const {};
          final impressionCounts = <String, int>{
            for (final e in impRaw.entries)
              e.key.toString(): (e.value as num).toInt(),
          };
          final weights = FeedScoringWeights.fromJson(
            Map<String, dynamic>.from((msg['weights'] as Map?) ?? const {}),
          );
          final pluginIds = (msg['pluginIds'] as List?)
              ?.map((e) => e.toString())
              .toSet();
          final page = (msg['page'] as int?) ?? 1;
          final limit = (msg['limit'] as int?) ?? 30;
          final excludeIds = (msg['excludeIds'] as List?)
                  ?.map((e) => e.toString())
                  .toSet() ??
              const <String>{};
          final count = msg['count'] as int?;
          final diversityLambda =
              (msg['diversityLambda'] as num?)?.toDouble() ?? 0.65;

          final items = LocalIndexQueries.getPersonalizedFeed(
            dbs,
            history: history,
            favoriteIds: favIds,
            impressionCounts: impressionCounts,
            weights: weights,
            pluginIds: pluginIds,
            page: page,
            limit: limit,
            excludeIds: excludeIds,
            count: count,
            diversityLambda: diversityLambda,
          );
          result = items.map((e) => e.toJson()).toList();

        case 'related_items':
          final itemId = msg['itemId'] as String;
          final count = (msg['count'] as int?) ?? 15;
          final items = LocalIndexQueries.getRelatedItems(
            dbs,
            itemId,
            count: count,
          );
          result = items.map((e) => e.toJson()).toList();

        default:
          throw UnsupportedError('Unknown worker op: $op');
      }

      if (id != null) {
        mainPort.send(<String, dynamic>{'id': id, 'result': result});
      }
    } catch (e) {
      if (id != null) {
        mainPort.send(<String, dynamic>{'id': id, 'error': e.toString()});
      }
    }
  });
}
