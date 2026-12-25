import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:fensy/catalog/category_classifier.dart';
import 'package:fensy/catalog/local_index_worker.dart';
import 'package:fensy/catalog/ml/feed_bandit.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/security/encrypted_db_vault.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';

class LocalIndexService extends ChangeNotifier {
  LocalIndexService({Database? customDb, bool? forceUseWorker})
      : _forceUseWorker = forceUseWorker {
    if (customDb != null) {
      _dbs['default'] = customDb;
    }
  }

  final bool? _forceUseWorker;
  final Map<String, Database> _dbs = {};
  final Map<String, String> _dbPaths = {};
  final Map<String, List<CategoryItem>> _universalCategoryCache = {};
  final Map<String, List<MediaItem>> _feedPage1Cache = {};
  List<CategoryItem>? _lastUniversalCategories;
  String? _lastUniversalCategoriesDbSig;
  List<MediaItem>? _lastFeedPage1;
  String? _lastFeedPage1DbSig;
  String? _lastMountedPluginId;
  int _mountRevision = 0;
  Future<void> _mountLock = Future.value();
  bool _disposed = false;

  int get mountRevision => _mountRevision;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  bool get _useBackgroundWorker {
    if (_dbs.isNotEmpty) return false;
    if (_forceUseWorker != null) return _forceUseWorker;
    return !AppPaths.isTestEnvironment;
  }

  bool get isReady => _dbPaths.isNotEmpty || _dbs.isNotEmpty;
  Database? get db =>
      _lastMountedPluginId != null ? _dbs[_lastMountedPluginId] : _dbs.values.firstOrNull;
  Database? getDb(String pluginId) => _dbs[pluginId];
  List<String> get mountedPluginIds {
    final ids = <String>{..._dbPaths.keys, ..._dbs.keys};
    return ids.toList();
  }

  String? get dbPath => _lastMountedPluginId != null
      ? _dbPaths[_lastMountedPluginId]
      : _dbPaths.values.firstOrNull;
  String? getDbPath(String pluginId) => _dbPaths[pluginId];

  Future<T> _runLocked<T>(Future<T> Function() fn) {
    final prev = _mountLock;
    final completer = Completer<void>();
    _mountLock = completer.future;
    return prev.catchError((_) {}).then((_) => fn()).whenComplete(() {
      completer.complete();
    });
  }

  void _invalidateCaches() {
    _universalCategoryCache.clear();
    _feedPage1Cache.clear();
    _lastUniversalCategories = null;
    _lastUniversalCategoriesDbSig = null;
    _lastFeedPage1 = null;
    _lastFeedPage1DbSig = null;
  }

  String _currentDbPathsSignature() {
    final pathSig = _dbPaths.entries.map((e) => '${e.key}:${e.value}').toList()
      ..sort();
    return pathSig.join('|');
  }

  String _feedCacheKey({
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    Set<String>? pluginIds,
    required int effectiveLimit,
    required double diversityLambda,
  }) {
    final pathSig = _dbPaths.entries.map((e) => '${e.key}:${e.value}').toList()
      ..sort();
    final pidSig = pluginIds == null ? <String>[] : (pluginIds.toList()..sort());
    final histSig = history
        .take(10)
        .map((h) => '${h.mediaId}:${h.isCompleted ? 1 : (h.progress * 10).floor()}')
        .join(',');
    final favSig = favoriteIds.take(20).join(',');
    return '${pathSig.join('|')}#${pidSig.join(',')}#$effectiveLimit#${diversityLambda.toStringAsFixed(2)}#$histSig#$favSig';
  }

  /// Reads the total item count from a SQLite index file at [dbPath].
  /// Queries `plugin_info.total_items` first, falling back to `COUNT(*)` on `media_items`.
  static int readTotalItemsFromFile(String dbPath) {
    if (dbPath.isEmpty || !File(dbPath).existsSync()) return 0;
    Database? db;
    try {
      final isEnc = Fsvp1Storage.isEncryptedDbFile(dbPath);
      db = isEnc
          ? sqlite3.open(
              dbPath,
              vfs: FensyEncryptedDbVfs.vfsName,
              mode: OpenMode.readOnly,
            )
          : sqlite3.open(dbPath, mode: OpenMode.readOnly);
      try {
        db.execute('PRAGMA busy_timeout = 3000;');
      } catch (_) {}
      try {
        final infoRows = db.select(
          "SELECT value FROM plugin_info WHERE key = 'total_items' LIMIT 1",
        );
        if (infoRows.isNotEmpty) {
          final raw = infoRows.first['value'];
          final parsed = raw is int
              ? raw
              : int.tryParse(raw?.toString().trim() ?? '');
          if (parsed != null && parsed > 0) {
            return parsed;
          }
        }
      } catch (_) {}

      final countRows = db.select('SELECT COUNT(*) AS cnt FROM media_items');
      if (countRows.isNotEmpty) {
        final raw = countRows.first['cnt'];
        return raw is int
            ? raw
            : (int.tryParse(raw?.toString().trim() ?? '') ?? 0);
      }
      return 0;
    } catch (_) {
      return 0;
    } finally {
      try {
        db?.dispose();
      } catch (_) {}
    }
  }

  static Future<int> readTotalItemsFromFileAsync(String dbPath) async {
    if (Fsvp1Storage.isEncryptedDbFile(dbPath)) {
      final masterKey = await LocalVaultStorage.getOrCreateMasterKeyBytes();
      final legacyKey = await LocalVaultStorage.getLegacyMasterKeyBytes();
      FensyEncryptedDbVfs.ensureRegistered(
        masterKey,
        legacyMasterKey: legacyKey,
      );
    }
    return readTotalItemsFromFile(dbPath);
  }

  static int readTotalItemsFromDbFile(String dbPath) =>
      readTotalItemsFromFile(dbPath);

  /// Initializes the SQLite database connection.
  Future<bool> initialize({
    String? explicitPath,
    String? preferredFilename,
    String pluginId = 'default',
  }) =>
      _runLocked(
        () => _mountPluginUnlocked(
          pluginId,
          explicitPath: explicitPath,
          preferredFilename: preferredFilename,
        ),
      );

  /// Manually mounts an in-memory or already opened database (e.g. for testing).
  void mountDatabase(Database db, {String? path, String pluginId = 'default'}) {
    final existing = _dbs[pluginId];
    if (existing != null && existing != db) {
      try {
        existing.dispose();
      } catch (_) {}
    }
    _dbs[pluginId] = db;
    _dbPaths[pluginId] = path ?? '';
    _lastMountedPluginId = pluginId;
    _mountRevision++;
    _invalidateCaches();
    _safeNotify();
  }

  /// Mounts a specific plugin database without closing other mounted databases.
  Future<bool> mountPlugin(
    String pluginId, {
    String? explicitPath,
    String? preferredFilename,
  }) =>
      _runLocked(
        () => _mountPluginUnlocked(
          pluginId,
          explicitPath: explicitPath,
          preferredFilename: preferredFilename,
        ),
      );

  Future<bool> _mountPluginUnlocked(
    String pluginId, {
    String? explicitPath,
    String? preferredFilename,
  }) async {
    String? targetPath = explicitPath;

    if (targetPath == null) {
      final opaquePath = await EncryptedDbRegistry.resolveOpaquePath(pluginId);
      if (opaquePath != null) {
        targetPath = opaquePath;
      } else {
        final dbDir = await AppPaths.databasesDir;
        final dir = Directory(dbDir);
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }

        if (preferredFilename != null && preferredFilename.isNotEmpty) {
          final prefFile = File(p.join(dbDir, preferredFilename));
          if (await prefFile.exists() && await prefFile.length() > 1024) {
            targetPath = prefFile.path;
          }
        }

        targetPath ??= p.join(dbDir, '$pluginId.db');
      }
    }

    if (targetPath.isEmpty || !await File(targetPath).exists()) {
      return false;
    }

    if (await File(targetPath).length() <= 1024) {
      return false;
    }

    final canonTarget = p.canonicalize(targetPath);
    final existingPath = _dbPaths[pluginId];
    if (existingPath != null &&
        existingPath.isNotEmpty &&
        p.canonicalize(existingPath) == canonTarget &&
        (_dbs.containsKey(pluginId) || _useBackgroundWorker)) {
      _lastMountedPluginId = pluginId;
      return true;
    }

    final sw = Stopwatch()..start();
    try {
      final isEncrypted = Fsvp1Storage.isEncryptedDbFile(targetPath);

      if (_forceUseWorker == true || !AppPaths.isTestEnvironment) {
        if (_dbs.containsKey(pluginId)) {
          final old = _dbs.remove(pluginId);
          try {
            old?.dispose();
          } catch (_) {}
        }
        final masterKey = isEncrypted
            ? await LocalVaultStorage.getOrCreateMasterKeyBytes()
            : null;
        final legacyMasterKey = isEncrypted
            ? await LocalVaultStorage.getLegacyMasterKeyBytes()
            : null;
        if (!isEncrypted) {
          final raf = await File(targetPath).open(mode: FileMode.read);
          final headerBytes = await raf.read(16);
          await raf.close();
          if (!Fsvp1Storage.hasSqliteMagic(headerBytes)) {
            AppLogger.error('LocalIndex',
                'Invalid SQLite magic header in $targetPath. Discarding.');
            try {
              await File(targetPath).delete();
            } catch (_) {}
            return false;
          }
        }
        await LocalIndexWorker.instance.mount(
          pluginId: pluginId,
          dbPath: targetPath,
          masterKey: masterKey,
          legacyMasterKey: legacyMasterKey,
        );
        _dbPaths[pluginId] = targetPath;
        _lastMountedPluginId = pluginId;
        _mountRevision++;
        _invalidateCaches();
        sw.stop();
        AppLogger.info(
          'LocalIndex',
          'Mounted $pluginId (${Fsvp1Storage.containerFormatLabel(targetPath)}) in worker in ${sw.elapsedMilliseconds}ms',
        );
        _safeNotify();
        return true;
      }

      // Direct in-process SQLite path (for unit tests with real files under FLUTTER_TEST)
      final Database db;
      if (isEncrypted) {
        final masterKey = await LocalVaultStorage.getOrCreateMasterKeyBytes();
        final legacyMasterKey = await LocalVaultStorage.getLegacyMasterKeyBytes();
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
          db.execute('PRAGMA cache_size = -8000;');
          db.execute('PRAGMA temp_store = MEMORY;');
        } catch (_) {}
      } else {
        final raf = await File(targetPath).open(mode: FileMode.read);
        final headerBytes = await raf.read(16);
        await raf.close();
        if (!Fsvp1Storage.hasSqliteMagic(headerBytes)) {
          AppLogger.error('LocalIndex',
              'Invalid SQLite magic header in $targetPath. Discarding.');
          try {
            await File(targetPath).delete();
          } catch (_) {}
          return false;
        }
        db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
        try {
          db.execute('PRAGMA busy_timeout = 5000;');
          db.execute('PRAGMA cache_size = -8000;');
          db.execute('PRAGMA mmap_size = 67108864;');
          db.execute('PRAGMA temp_store = MEMORY;');
        } catch (_) {}
      }

      final old = _dbs.remove(pluginId);
      try {
        old?.dispose();
      } catch (_) {}

      _dbs[pluginId] = db;
      _dbPaths[pluginId] = targetPath;
      _lastMountedPluginId = pluginId;
      _mountRevision++;
      _invalidateCaches();
      sw.stop();
      AppLogger.info(
        'LocalIndex',
        'Mounted $pluginId in-process in ${sw.elapsedMilliseconds}ms',
      );
      _safeNotify();
      return true;
    } catch (e, st) {
      AppLogger.error(
          'LocalIndex', 'Failed to mount $targetPath for $pluginId: $e', e, st);
      return false;
    }
  }

  /// Unmounts a specific plugin database and flushes its handle.
  Future<void> unmountPlugin(String pluginId) => _runLocked(() async {
        await _unmountPluginUnlocked(pluginId);
      });

  Future<void> _unmountPluginUnlocked(String pluginId) async {
    final db = _dbs.remove(pluginId);
    final hadPath = _dbPaths.remove(pluginId) != null;
    try {
      db?.dispose();
    } catch (_) {}
    if (_forceUseWorker == true || !AppPaths.isTestEnvironment) {
      await LocalIndexWorker.instance.unmount(pluginId);
    }
    if (db != null || hadPath) {
      _mountRevision++;
      _invalidateCaches();
      _safeNotify();
    }
  }

  /// Ensures a database is mounted for the given plugin.
  /// When [preserveOtherPlugins] is true (multi-plugin Home/Catalog loading),
  /// a missing DB for one direct-API plugin will NOT unmount other plugins' DBs.
  Future<void> ensureMountedForPlugin({
    String? filename,
    String? pluginId,
    bool preserveOtherPlugins = false,
  }) {
    final target = (filename != null && filename.isNotEmpty)
        ? filename
        : (pluginId != null && pluginId.isNotEmpty ? '$pluginId.db' : null);
    if (target == null) {
      return Future.value();
    }
    return _runLocked(
      () => _ensureMountedForPluginUnlocked(
        filename: filename,
        pluginId: pluginId,
        preserveOtherPlugins: preserveOtherPlugins,
      ),
    );
  }

  Future<void> _ensureMountedForPluginUnlocked({
    String? filename,
    String? pluginId,
    bool preserveOtherPlugins = false,
  }) async {
    final target = (filename != null && filename.isNotEmpty)
        ? filename
        : (pluginId != null && pluginId.isNotEmpty ? '$pluginId.db' : null);
    if (target == null) {
      return;
    }

    final hasOnlyInMemoryDbs =
        _dbs.isNotEmpty && _dbPaths.values.every((p) => p.isEmpty);
    if (hasOnlyInMemoryDbs) {
      return;
    }

    final pid = pluginId ?? p.basenameWithoutExtension(target);
    final opaquePath = await EncryptedDbRegistry.resolveOpaquePath(pid);
    if (opaquePath != null) {
      _lastMountedPluginId = pid;
      final existingPath = _dbPaths[pid];
      if (existingPath != null &&
          existingPath.isNotEmpty &&
          p.canonicalize(existingPath) == p.canonicalize(opaquePath)) {
        return;
      }
      await _mountPluginUnlocked(pid, explicitPath: opaquePath);
      return;
    }

    final dbDir = await AppPaths.databasesDir;
    final candidate = File(p.join(dbDir, target));
    final legacy = File(p.join(dbDir, '$target.db'));
    final resolved = candidate.existsSync() && candidate.lengthSync() > 1024
        ? candidate.path
        : (legacy.existsSync() && legacy.lengthSync() > 1024
            ? legacy.path
            : null);

    if (resolved == null) {
      if (preserveOtherPlugins) {
        await _unmountPluginUnlocked(pid);
      } else {
        await _disposeDbUnlocked();
      }
      return;
    }

    _lastMountedPluginId = pid;
    final existingPath = _dbPaths[pid];
    if (existingPath != null &&
        existingPath.isNotEmpty &&
        p.canonicalize(existingPath) == p.canonicalize(resolved)) {
      return;
    }
    await _mountPluginUnlocked(pid, explicitPath: resolved);
  }

  /// Closes all database connections.
  Future<void> disposeDb() => _runLocked(() => _disposeDbUnlocked());

  Future<void> _disposeDbUnlocked() async {
    final had = _dbs.isNotEmpty || _dbPaths.isNotEmpty;
    for (final db in _dbs.values) {
      try {
        db.dispose();
      } catch (_) {}
    }
    _dbs.clear();
    _dbPaths.clear();
    _invalidateCaches();
    if (_forceUseWorker == true || !AppPaths.isTestEnvironment) {
      await LocalIndexWorker.instance.disposeAll();
    }
    if (had) {
      _mountRevision++;
      _safeNotify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final db in _dbs.values) {
      try {
        db.dispose();
      } catch (_) {}
    }
    _dbs.clear();
    _dbPaths.clear();
    super.dispose();
  }

  Future<List<MediaItem>> searchAll(
    String query, {
    Set<String>? pluginIds,
    int limit = 50,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || !isReady) return const [];
    final sw = Stopwatch()..start();
    final res = _useBackgroundWorker
        ? await LocalIndexWorker.instance.searchAll(
            trimmed,
            pluginIds: pluginIds,
            limit: limit,
          )
        : LocalIndexQueries.searchAll(
            _dbs,
            trimmed,
            pluginIds: pluginIds,
            limit: limit,
          );
    sw.stop();
    AppLogger.debug(
      'LocalIndex',
      'searchAll("$trimmed") -> ${res.length} items in ${sw.elapsedMilliseconds}ms',
    );
    return res;
  }

  Future<List<MediaItem>> search(String query, {int limit = 50}) =>
      searchAll(query, limit: limit);

  String _universalCategoriesCacheKey(Set<String>? pluginIds) {
    final pidSig = pluginIds == null ? <String>[] : (pluginIds.toList()..sort());
    return '${_currentDbPathsSignature()}#${pidSig.join(',')}';
  }

  /// Synchronously peeks cached universal categories if already pre-warmed.
  List<CategoryItem>? peekCachedUniversalCategories({Set<String>? pluginIds}) {
    if (!isReady) return null;
    final exact =
        _universalCategoryCache[_universalCategoriesCacheKey(pluginIds)];
    if (exact != null && exact.isNotEmpty) return exact;
    if (_lastUniversalCategories != null &&
        _lastUniversalCategories!.isNotEmpty &&
        _lastUniversalCategoriesDbSig == _currentDbPathsSignature()) {
      return _lastUniversalCategories;
    }
    return null;
  }

  /// Synchronously peeks cached Home Feed Page 1 if already pre-warmed.
  List<MediaItem>? peekCachedPersonalizedFeed({
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    Set<String>? pluginIds,
    int limit = 30,
    double diversityLambda = 0.65,
  }) {
    if (!isReady) return null;
    final cacheKey = _feedCacheKey(
      history: history,
      favoriteIds: favoriteIds,
      pluginIds: pluginIds,
      effectiveLimit: limit,
      diversityLambda: diversityLambda,
    );
    final exact = _feedPage1Cache[cacheKey];
    if (exact != null && exact.isNotEmpty) return exact;
    if (_lastFeedPage1 != null &&
        _lastFeedPage1!.isNotEmpty &&
        _lastFeedPage1DbSig == _currentDbPathsSignature()) {
      return _lastFeedPage1;
    }
    return null;
  }

  bool hasExactFeedCache({
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    Set<String>? pluginIds,
    int limit = 30,
    double diversityLambda = 0.65,
  }) {
    if (!isReady) return false;
    final cacheKey = _feedCacheKey(
      history: history,
      favoriteIds: favoriteIds,
      pluginIds: pluginIds,
      effectiveLimit: limit,
      diversityLambda: diversityLambda,
    );
    final exact = _feedPage1Cache[cacheKey];
    return exact != null && exact.isNotEmpty;
  }

  Future<List<CategoryItem>> getUniversalCategories({
    Set<String>? pluginIds,
  }) async {
    if (!isReady) return const [];
    final cacheKey = _universalCategoriesCacheKey(pluginIds);
    final cached = _universalCategoryCache[cacheKey];
    if (cached != null) {
      return cached;
    }

    final sw = Stopwatch()..start();
    final res = _useBackgroundWorker
        ? await LocalIndexWorker.instance
            .getUniversalCategories(pluginIds: pluginIds)
        : LocalIndexQueries.getUniversalCategories(_dbs, pluginIds: pluginIds);
    sw.stop();
    if (res.isNotEmpty) {
      _universalCategoryCache[cacheKey] = res;
      _lastUniversalCategories = res;
      _lastUniversalCategoriesDbSig = _currentDbPathsSignature();
    }
    AppLogger.info(
      'LocalIndex',
      'getUniversalCategories -> ${res.length} categories in ${sw.elapsedMilliseconds}ms',
    );
    return res;
  }

  Future<List<MediaItem>> getCatalogByUniversalCategory(
    UniversalCategory category, {
    Set<String>? pluginIds,
    int page = 1,
    int limit = 20,
  }) async {
    if (!isReady) return const [];
    final sw = Stopwatch()..start();
    final res = _useBackgroundWorker
        ? await LocalIndexWorker.instance.getCatalogByUniversalCategory(
            category,
            pluginIds: pluginIds,
            page: page,
            limit: limit,
          )
        : LocalIndexQueries.getCatalogByUniversalCategory(
            _dbs,
            category,
            pluginIds: pluginIds,
            page: page,
            limit: limit,
          );
    sw.stop();
    AppLogger.debug(
      'LocalIndex',
      'getCatalog(${category.id}, p$page) -> ${res.length} items in ${sw.elapsedMilliseconds}ms',
    );
    return res;
  }

  Future<List<MediaItem>> getCatalogByCategory(
    String categoryId, {
    String? pluginId,
    int page = 1,
    int limit = 20,
  }) async {
    final cat = UniversalCategory.fromId(categoryId);
    if (cat != null) {
      return getCatalogByUniversalCategory(cat, page: page, limit: limit);
    }
    if (!isReady) return const [];
    return _useBackgroundWorker
        ? LocalIndexWorker.instance.getCatalogByCategory(
            categoryId,
            pluginId: pluginId,
            page: page,
            limit: limit,
          )
        : LocalIndexQueries.getCatalogByCategory(
            _dbs,
            categoryId,
            pluginId: pluginId,
            page: page,
            limit: limit,
          );
  }

  Future<List<CategoryItem>> getCategories({String? pluginId}) async {
    if (!isReady) return UniversalCategory.categoryItems;
    return _useBackgroundWorker
        ? LocalIndexWorker.instance.getCategories(
            pluginId: pluginId,
            lastMountedPluginId: _lastMountedPluginId,
          )
        : LocalIndexQueries.getCategories(
            _dbs,
            pluginId: pluginId,
            lastMountedPluginId: _lastMountedPluginId,
          );
  }

  Future<List<MediaItem>> getPersonalizedFeed({
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    Set<String>? pluginIds,
    int page = 1,
    int limit = 30,
    Set<String> excludeIds = const {},
    int? count,
    double diversityLambda = 0.65,
    bool forceRefresh = false,
  }) async {
    if (!isReady) return const [];
    final sw = Stopwatch()..start();
    final effectiveLimit = count ?? limit;
    final canUseCache = page == 1 && excludeIds.isEmpty;
    final cacheKey = canUseCache
        ? _feedCacheKey(
            history: history,
            favoriteIds: favoriteIds,
            pluginIds: pluginIds,
            effectiveLimit: effectiveLimit,
            diversityLambda: diversityLambda,
          )
        : null;

    if (canUseCache && !forceRefresh && cacheKey != null) {
      final cached = _feedPage1Cache[cacheKey];
      if (cached != null && cached.isNotEmpty) {
        sw.stop();
        AppLogger.info(
          'LocalIndex',
          'getPersonalizedFeed(p1) -> ${cached.length} items in ${sw.elapsedMilliseconds}ms (cache=hit)',
        );
        return cached;
      }
    }

    await FeedBanditWeights.instance.ensureLoaded();
    await FeedImpressionTracker.instance.ensureLoaded();
    final counts = FeedImpressionTracker.instance.getCounts();
    final weights = FeedBanditWeights.instance.weights;

    final res = _useBackgroundWorker
        ? await LocalIndexWorker.instance.getPersonalizedFeed(
            history: history,
            favoriteIds: favoriteIds,
            impressionCounts: counts,
            weights: weights,
            pluginIds: pluginIds,
            page: page,
            limit: limit,
            excludeIds: excludeIds,
            count: count,
            diversityLambda: diversityLambda,
          )
        : LocalIndexQueries.getPersonalizedFeed(
            _dbs,
            history: history,
            favoriteIds: favoriteIds,
            impressionCounts: counts,
            weights: weights,
            pluginIds: pluginIds,
            page: page,
            limit: limit,
            excludeIds: excludeIds,
            count: count,
            diversityLambda: diversityLambda,
          );
    sw.stop();
    if (canUseCache && cacheKey != null && res.isNotEmpty) {
      if (_feedPage1Cache.length >= 4) {
        _feedPage1Cache.remove(_feedPage1Cache.keys.first);
      }
      _feedPage1Cache[cacheKey] = res;
      _lastFeedPage1 = res;
      _lastFeedPage1DbSig = _currentDbPathsSignature();
    }
    AppLogger.info(
      'LocalIndex',
      'getPersonalizedFeed(p$page) -> ${res.length} items in ${sw.elapsedMilliseconds}ms (worker=$_useBackgroundWorker)',
    );
    return res;
  }

  /// Default Page 1 feed size prewarmed at startup so desktop & ultrawide
  /// screens fill horizontal rails and initial grid rows immediately.
  static const int homeFeedPage1Limit = 64;

  /// Pre-warms universal categories and personalized Home Feed Page 1 caches
  /// so the first Home screen render has 0ms latency.
  Future<void> prewarmHomeFeed({
    List<WatchHistoryItem> history = const [],
    List<String> favoriteIds = const [],
    Set<String>? pluginIds,
  }) async {
    if (!isReady) return;
    try {
      await getUniversalCategories(pluginIds: pluginIds);
      await getPersonalizedFeed(
        history: history,
        favoriteIds: favoriteIds,
        pluginIds: pluginIds,
        page: 1,
        limit: homeFeedPage1Limit,
      );
    } catch (_) {}
  }

  Future<List<MediaItem>> getRelatedItems(
    String itemId, {
    int count = 15,
  }) async {
    if (!isReady) return const [];
    return _useBackgroundWorker
        ? LocalIndexWorker.instance.getRelatedItems(itemId, count: count)
        : LocalIndexQueries.getRelatedItems(_dbs, itemId, count: count);
  }
}

/// Global provider for LocalIndexService.
final localIndexServiceProvider = ChangeNotifierProvider<LocalIndexService>((ref) {
  return LocalIndexService();
});
