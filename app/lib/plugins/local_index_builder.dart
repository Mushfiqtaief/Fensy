import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/engine/fensy_engine_bridge.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';

enum LocalIndexBuildStatus { idle, building, done, failed }

class LocalIndexBuildState {
  const LocalIndexBuildState({
    this.status = LocalIndexBuildStatus.idle,
    this.progress = 0.0,
    this.label = '',
    this.error,
  });

  final LocalIndexBuildStatus status;
  final double progress;
  final String label;
  final String? error;
}

class LocalIndexBuildController extends StateNotifier<LocalIndexBuildState> {
  LocalIndexBuildController({this.maxPagesPerCategory = 500})
      : super(const LocalIndexBuildState());

  final int maxPagesPerCategory;
  bool _running = false;
  bool _cancelled = false;
  String? _currentBuildingPluginId;
  final Set<String> _completedPlugins = {};
  final Queue<(LocalIndexService Function(), ContentSource)> _pendingQueue = Queue();

  static const _pageFetchDelay = Duration(milliseconds: 100);

  /// Cancels any active or queued on-device crawl and resets state to idle.
  void cancelBuild([String? pluginId]) {
    if (pluginId != null) {
      _pendingQueue.removeWhere((item) => item.$2.manifest.id == pluginId);
    } else {
      _pendingQueue.clear();
    }
    if (_running && (pluginId == null || _currentBuildingPluginId == pluginId)) {
      _cancelled = true;
      state = const LocalIndexBuildState(status: LocalIndexBuildStatus.idle);
      AppLogger.info('LocalIndex', 'Cancelled on-device index build for $pluginId');
    }
  }

  /// Starts or queues an on-device index build when a plugin has no offline DB.
  Future<void> maybeStart(
    LocalIndexService Function() readLocalIndex,
    ContentSource source,
  ) async {
    final pluginId = source.manifest.id;
    if (_completedPlugins.contains(pluginId)) return;

    // Gate 1: the plugin ships a CLOUD database — never self-index; the sync
    // service owns this plugin's offline data.
    final dbConfig = source.manifest.database;
    if (dbConfig != null && dbConfig.enabled && dbConfig.url.isNotEmpty) {
      AppLogger.info(
        'LocalIndex',
        'Skipping on-device index build for ${source.manifest.name}: '
        'plugin provides a cloud database',
      );
      return;
    }

    if (_running) {
      if (_currentBuildingPluginId != pluginId &&
          !_pendingQueue.any((e) => e.$2.manifest.id == pluginId)) {
        _pendingQueue.add((readLocalIndex, source));
      }
      return;
    }

    final dbName = (dbConfig != null && dbConfig.filename.isNotEmpty)
        ? p.basename(dbConfig.filename)
        : _defaultDbName(pluginId);

    final localIndex = readLocalIndex();
    if (localIndex.getDb(pluginId) != null) {
      return;
    }

    final dbDir = await AppPaths.databasesDir;
    final dbPath = p.join(dbDir, dbName);
    final existing = File(dbPath);
    if (existing.existsSync() && existing.lengthSync() > 4096) {
      await localIndex.mountPlugin(pluginId, explicitPath: dbPath);
      _completedPlugins.add(pluginId);
      state = const LocalIndexBuildState(
          status: LocalIndexBuildStatus.done, progress: 1);
      return;
    }

    _running = true;
    _cancelled = false;
    _currentBuildingPluginId = pluginId;
    try {
      final engine = source is YamlSourceEngine
          ? source
          : (throw ArgumentError(
              'Local index building requires a YamlSourceEngine'));
      state = LocalIndexBuildState(
        status: LocalIndexBuildStatus.building,
        progress: 0.02,
        label: 'Fetching ${source.manifest.name} categories',
      );
      final categories = await engine.getCategories();

      final items = <String, _IndexedItem>{};
      final totalCat = categories.length;
      for (var ci = 0; ci < totalCat; ci++) {
        if (_cancelled) return;
        final cat = categories[ci];
        await _crawlCategory(engine, cat.id, cat.name, null, items);
        if (_cancelled) return;
        for (final sub in cat.children) {
          if (_cancelled) return;
          await _crawlCategory(engine, sub.id, '${cat.name}, ${sub.name}', sub.id, items);
        }
        if (_cancelled) return;
        final crawlProgress =
            totalCat == 0 ? 0.9 : 0.05 + 0.9 * (ci + 1) / totalCat;
        state = LocalIndexBuildState(
          status: LocalIndexBuildStatus.building,
          progress: crawlProgress,
          label: 'Indexing ${source.manifest.name}: ${cat.name}',
        );
      }

      if (_cancelled) return;
      state = LocalIndexBuildState(
        status: LocalIndexBuildStatus.building,
        progress: 0.97,
        label: 'Compiling ${source.manifest.name} database',
      );
      await _compileDatabase(dbPath, categories, items, source);
      if (_cancelled) return;
      _completedPlugins.add(pluginId);

      // Mount this plugin's freshly compiled database alongside all other active DBs
      final targetIndex = readLocalIndex();
      await targetIndex.mountPlugin(pluginId, explicitPath: dbPath);

      state = const LocalIndexBuildState(
        status: LocalIndexBuildStatus.done,
        progress: 1,
        label: 'Index ready',
      );
      AppLogger.info(
          'LocalIndex', 'On-device index built: ${items.length} items -> $dbPath');
    } catch (e, st) {
      AppLogger.error('LocalIndex', 'On-device index build failed: $e', e, st);
      state = LocalIndexBuildState(
        status: LocalIndexBuildStatus.failed,
        error: e.toString(),
      );
    } finally {
      _running = false;
      _currentBuildingPluginId = null;
      if (!_cancelled && _pendingQueue.isNotEmpty) {
        final next = _pendingQueue.removeFirst();
        unawaited(maybeStart(next.$1, next.$2));
      }
    }
  }

  Future<void> _crawlCategory(
    YamlSourceEngine engine,
    String categoryId,
    String categoryName,
    String? subId,
    Map<String, _IndexedItem> items,
  ) async {
    for (var page = 1; page <= maxPagesPerCategory; page++) {
      if (_cancelled) return;
      List<MediaItem> batch;
      try {
        batch = await engine.getCatalog(categoryId: categoryId, page: page);
      } catch (e) {
        AppLogger.warn('LocalIndex', 'Page $page crawl failed for $categoryId ($e); stopping category early.');
        break;
      }
      if (batch.isEmpty) break;
      for (final item in batch) {
        if (items.containsKey(item.id)) continue;
        items[item.id] = _IndexedItem(
          item: item,
          categoryId: categoryId,
          categoryName: categoryName,
          subCategoryId: subId,
        );
      }
      await Future<void>.delayed(_pageFetchDelay);
    }
  }

  Future<void> _compileDatabase(
    String dbPath,
    List<CategoryItem> categories,
    Map<String, _IndexedItem> items,
    ContentSource source,
  ) async {
    final dir = Directory(p.dirname(dbPath));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final tempPath = '$dbPath.building';
    final temp = File(tempPath);
    if (temp.existsSync()) temp.deleteSync();

    final db = sqlite3.open(tempPath);
    try {
      db.execute('PRAGMA journal_mode = WAL;');
      db.execute('PRAGMA synchronous = NORMAL;');
      db.execute('''
        CREATE TABLE plugin_info (key TEXT PRIMARY KEY, value TEXT NOT NULL);
      ''');
      final insertInfo = db.prepare('INSERT INTO plugin_info VALUES (?, ?)');
      insertInfo.execute(['id', source.manifest.id]);
      insertInfo.execute(['name', source.manifest.name]);
      insertInfo.execute(['total_items', items.length.toString()]);
      insertInfo.execute(['vector_format', 'md5_64']);
      insertInfo.dispose();
      db.execute('''
        CREATE TABLE categories (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            parent_id TEXT,
            item_count INTEGER DEFAULT 0
        );
      ''');
      final insertCategory = db.prepare(
          'INSERT OR REPLACE INTO categories (id, name, parent_id) VALUES (?, ?, ?)');
      for (final cat in categories) {
        insertCategory.execute([cat.id, cat.name, null]);
        for (final sub in cat.children) {
          insertCategory.execute([sub.id, sub.name, cat.id]);
        }
      }
      insertCategory.dispose();

      db.execute('''
        CREATE TABLE media_items (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            type TEXT NOT NULL,
            category_id TEXT NOT NULL,
            sub_category_id TEXT,
            poster_url TEXT,
            banner_url TEXT,
            year TEXT,
            quality TEXT,
            duration_text TEXT,
            synopsis TEXT,
            rating REAL DEFAULT 0.0,
            genres TEXT,
            created_at INTEGER NOT NULL,
            extra_json TEXT,
            embedding BLOB,
            imdb_id TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_media_category ON media_items (category_id, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_media_sub_category ON media_items (sub_category_id, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_media_type_created ON media_items (type, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_media_rating ON media_items (rating DESC, created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_media_year ON media_items (year DESC, created_at DESC);
      ''');
      final entriesList = items.values.toList();
      final batchInputs = <Map<String, dynamic>>[
        for (final entry in entriesList)
          {
            'id': entry.item.id,
            'title': entry.item.title,
            'synopsis': entry.item.synopsis,
            'genres': (entry.item.genres != null && entry.item.genres!.isNotEmpty)
                ? entry.item.genres
                : entry.categoryName,
            'category': entry.categoryName,
          },
      ];
      final rustB64Embeddings =
          await FensyEngineBridge.instance.computeBatchEmbeddings(batchInputs);

      final insertItem = db.prepare('''
        INSERT OR REPLACE INTO media_items (
            id, title, type, category_id, sub_category_id,
            poster_url, banner_url, year, quality, duration_text,
            synopsis, rating, genres, created_at, embedding, imdb_id
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''');
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      db.execute('BEGIN TRANSACTION;');
      try {
        for (var i = 0; i < entriesList.length; i++) {
          if (_cancelled) throw StateError('Build cancelled');
          if (i > 0 && i % 200 == 0) {
            await Future<void>.delayed(Duration.zero);
          }
          final entry = entriesList[i];
          final m = entry.item;
          final effectiveGenres = (m.genres != null && m.genres!.isNotEmpty)
              ? m.genres
              : entry.categoryName;
          Uint8List? embeddingBlob;
          if (rustB64Embeddings != null && i < rustB64Embeddings.length) {
            try {
              final decoded = base64.decode(rustB64Embeddings[i]);
              if (decoded.length == 256) {
                embeddingBlob = Uint8List.fromList(decoded);
              }
            } catch (_) {}
          }
          embeddingBlob ??= _fallbackFeatureHashEmbedding(
            title: m.title,
            synopsis: m.synopsis,
            genres: effectiveGenres,
            category: entry.categoryName,
          );
          insertItem.execute([
            m.id,
            m.title,
            m.type.name,
            entry.categoryId,
            entry.subCategoryId,
            m.posterUrl,
            m.bannerUrl,
            m.year,
            m.quality,
            m.duration,
            m.synopsis,
            m.rating ?? 0.0,
            effectiveGenres,
            now,
            embeddingBlob,
            m.imdbId,
          ]);
        }
        db.execute('COMMIT;');
      } catch (e) {
        db.execute('ROLLBACK;');
        rethrow;
      } finally {
        insertItem.dispose();
      }

      db.execute('''
        CREATE VIRTUAL TABLE media_fts USING fts5(
            title, synopsis, genres,
            content='media_items',
            content_rowid='rowid'
        );
      ''');
      db.execute('''
        INSERT INTO media_fts(rowid, title, synopsis, genres)
        SELECT rowid, title, synopsis, genres FROM media_items;
      ''');
      try {
        db.execute('PRAGMA wal_checkpoint(TRUNCATE);');
      } catch (_) {}
    } catch (e) {
      try {
        if (temp.existsSync()) temp.deleteSync();
      } catch (_) {}
      rethrow;
    } finally {
      db.dispose();
    }

    // Clean up SQLite companion journal files before replacement
    for (final ext in ['-wal', '-shm', '-journal']) {
      final f = File('$dbPath$ext');
      try { if (f.existsSync()) f.deleteSync(); } catch (_) {}
      final tf = File('$tempPath$ext');
      try { if (tf.existsSync()) tf.deleteSync(); } catch (_) {}
    }

    final target = File(dbPath);
    try {
      if (target.existsSync()) target.deleteSync();
      temp.renameSync(dbPath);
    } catch (_) {
      temp.copySync(dbPath);
      try { temp.deleteSync(); } catch (_) {}
    }
  }

  static String _defaultDbName(String pluginId) => '$pluginId.db';

  static const _stopwords = {
    'the', 'and', 'for', 'with', 'from', 'that', 'this', 'into', 'over', 'under', 'after',
    'before', 'about', 'when', 'where', 'while', 'your', 'their', 'have', 'will', 'are', 'was',
    'were', 'been', 'being', 'has', 'had', 'but', 'not', 'you', 'all', 'any', 'can', 'her', 'his',
    'its', 'our', 'out', 'who', 'what', 'which', 'how', 'why',
  };

  static Uint8List _fallbackFeatureHashEmbedding({
    required String title,
    String? synopsis,
    String? genres,
    String? category,
  }) {
    final vec = Float32List(64);
    void hashInto(String feature, double weight) {
      final digest = md5.convert(utf8.encode(feature)).bytes;
      final b1 = (digest[0] | (digest[1] << 8) | (digest[2] << 16) | (digest[3] << 24)) % 64;
      final s1 = (digest[4] & 1) == 0 ? 1.0 : -1.0;
      final b2 = (digest[8] | (digest[9] << 8) | (digest[10] << 16) | (digest[11] << 24)) % 64;
      final s2 = (digest[12] & 1) == 0 ? 1.0 : -1.0;
      vec[b1] += s1 * weight;
      vec[b2] += s2 * (weight * 0.7);
    }

    void accumulate(String? text, double weight, double bigramWeight) {
      if (text == null || text.isEmpty) return;
      final tokens = text
          .toLowerCase()
          .split(RegExp(r'[^a-z0-9]+'))
          .where((t) => t.length >= 2 && !_stopwords.contains(t))
          .toList();
      for (final tok in tokens) {
        hashInto(tok, weight);
        if (tok.length >= 5) {
          hashInto('stem:${tok.substring(0, 4)}', weight * 0.6);
        }
      }
      for (var i = 0; i < tokens.length - 1; i++) {
        hashInto('bi:${tokens[i]}_${tokens[i + 1]}', bigramWeight);
      }
    }

    accumulate(title, 3.0, 2.0);
    accumulate(genres, 2.5, 2.0);
    accumulate(category, 2.0, 2.0);
    accumulate(synopsis, 1.0, 2.0);

    var normSq = 0.0;
    for (var i = 0; i < 64; i++) {
      normSq += vec[i] * vec[i];
    }
    if (normSq <= 0.0 && title.trim().isNotEmpty) {
      hashInto(title.trim().toLowerCase(), 1.0);
      for (var i = 0; i < 64; i++) {
        normSq += vec[i] * vec[i];
      }
    }
    final norm = math.sqrt(normSq);
    if (norm > 0.0) {
      for (var i = 0; i < 64; i++) {
        vec[i] = vec[i] / norm;
      }
    }
    return vec.buffer.asUint8List();
  }
}

class _IndexedItem {
  const _IndexedItem({
    required this.item,
    required this.categoryId,
    required this.categoryName,
    required this.subCategoryId,
  });

  final MediaItem item;
  final String categoryId;
  final String categoryName;
  final String? subCategoryId;
}

final localIndexBuildProvider =
    StateNotifierProvider<LocalIndexBuildController, LocalIndexBuildState>((ref) {
  return LocalIndexBuildController();
});
