import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/network/proxied_client.dart';

abstract final class AppThumbnailCache {
  static final Dio _dio = createProxiedDio();
  static String? _cacheDir;
  static Database? _metaDb;
  static bool _metaDbFailed = false;
  static final Map<String, Future<File?>> _inFlight = {};
  static final LinkedHashMap<String, File> _memoryFileCache =
      LinkedHashMap<String, File>();
  static const int _maxMemoryFileEntries = 500;
  static const int _maxConcurrentRevalidations = 3;
  static int _activeRevalidations = 0;
  static int _writeSeq = 0;

  /// Maximum cache storage limit: 150 MB
  static const int maxCacheBytes = 150 * 1024 * 1024;

  /// Low watermark (90% of max = 135 MB) for LRU eviction
  static const int lowWatermarkBytes = 135 * 1024 * 1024;

  /// Time between smart background conditional revalidations (6 hours)
  static const Duration revalidationInterval = Duration(hours: 6);

  static Future<String> get cacheDirectory async {
    if (_cacheDir != null) return _cacheDir!;
    final root = await AppPaths.rootDir;
    final dir = Directory(p.join(root, 'cache', 'thumbnails'));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    _cacheDir = dir.path;
    return _cacheDir!;
  }

  static String _hashUrl(String url) {
    return md5.convert(utf8.encode(url.trim())).toString();
  }

  static Future<Database?> _getMetaDb() async {
    if (_metaDb != null) return _metaDb;
    if (_metaDbFailed) return null;

    try {
      final root = await AppPaths.rootDir;
      final dbPath = p.join(root, 'cache', 'thumb_meta.db');
      final dbFile = File(dbPath);
      if (!dbFile.parent.existsSync()) {
        dbFile.parent.createSync(recursive: true);
      }

      _metaDb = sqlite3.open(dbPath);
      _metaDb!.execute('''
        PRAGMA busy_timeout = 5000;
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        CREATE TABLE IF NOT EXISTS thumb_cache (
          url_hash TEXT PRIMARY KEY,
          file_path TEXT NOT NULL,
          byte_size INTEGER NOT NULL,
          etag TEXT,
          last_modified TEXT,
          accessed_at INTEGER NOT NULL,
          checked_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_thumb_accessed ON thumb_cache(accessed_at ASC);
      ''');
      return _metaDb;
    } catch (e) {
      _metaDbFailed = true;
      AppLogger.warn('ThumbnailCache', 'SQLite cache metadata init failed ($e). Using filesystem fallback.');
      return null;
    }
  }

  static final Map<String, int> _pendingAccesses = {};
  static Timer? _accessFlushTimer;

  static void _recordAccess(String hash) {
    _pendingAccesses[hash] = DateTime.now().millisecondsSinceEpoch;
    if (_pendingAccesses.length >= 32) {
      _flushAccesses();
    } else {
      _accessFlushTimer ??= Timer(const Duration(seconds: 3), _flushAccesses);
    }
  }

  static void _flushAccesses() {
    _accessFlushTimer?.cancel();
    _accessFlushTimer = null;
    if (_pendingAccesses.isEmpty) return;
    final batch = Map<String, int>.of(_pendingAccesses);
    _pendingAccesses.clear();
    final db = _metaDb;
    if (db == null) return;
    try {
      db.execute('BEGIN IMMEDIATE;');
      final stmt = db.prepare('UPDATE thumb_cache SET accessed_at = ? WHERE url_hash = ?');
      for (final e in batch.entries) {
        stmt.execute([e.value, e.key]);
      }
      stmt.dispose();
      db.execute('COMMIT;');
    } catch (_) {
      try {
        db.execute('ROLLBACK;');
      } catch (_) {}
    }
  }

  static void _putMemoryCache(String cleanUrl, File file) {
    _memoryFileCache.remove(cleanUrl);
    _memoryFileCache[cleanUrl] = file;
    while (_memoryFileCache.length > _maxMemoryFileEntries) {
      _memoryFileCache.remove(_memoryFileCache.keys.first);
    }
  }

  static File _resolveFile(String dir, String cleanUrl, String hash) {
    final ext = p.extension(Uri.tryParse(cleanUrl)?.path ?? '');
    final fileExt = ext.isNotEmpty && ext.length <= 5 ? ext : '.jpg';
    return File(p.join(dir, '$hash$fileExt'));
  }

  static Future<void> _checkRevalidationDue(
      String cleanUrl, File file, String hash) async {
    if (_activeRevalidations >= _maxConcurrentRevalidations) return;
    try {
      final db = await _getMetaDb();
      if (db == null) return;
      final rows = db.select(
        'SELECT etag, last_modified, checked_at FROM thumb_cache WHERE url_hash = ?',
        [hash],
      );
      if (rows.isNotEmpty) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final checkedAt = (rows.first['checked_at'] as num?)?.toInt() ?? 0;
        final elapsed = Duration(milliseconds: now - checkedAt);
        if (elapsed > revalidationInterval && !AppPaths.isTestEnvironment) {
          final etag = rows.first['etag']?.toString();
          final lastMod = rows.first['last_modified']?.toString();
          unawaited(_revalidateInBackground(cleanUrl, file, hash, etag, lastMod));
        }
      }
    } catch (_) {}
  }

  /// Synchronous zero-flash cache check used by widget initState/didUpdateWidget.
  static File? peekCachedFileSync(String url) {
    final cleanUrl = url.trim();
    if (cleanUrl.isEmpty) return null;

    final mem = _memoryFileCache.remove(cleanUrl);
    if (mem != null) {
      if (mem.existsSync()) {
        _memoryFileCache[cleanUrl] = mem;
        return mem;
      }
    }

    final dir = _cacheDir;
    if (dir == null) return null;
    try {
      final hash = _hashUrl(cleanUrl);
      final file = _resolveFile(dir, cleanUrl, hash);
      if (file.existsSync() && file.lengthSync() > 0) {
        _putMemoryCache(cleanUrl, file);
        _recordAccess(hash);
        if (!AppPaths.isTestEnvironment) {
          unawaited(_checkRevalidationDue(cleanUrl, file, hash));
        }
        return file;
      }
    } catch (_) {}
    return null;
  }

  /// Instant offline-first lookup (<1ms).
  /// Returns the cached file if present, updates its LRU access time, and
  /// triggers smart background revalidation if the file has not been checked recently.
  static Future<File?> getCachedFile(String url) async {
    final cleanUrl = url.trim();
    if (cleanUrl.isEmpty) return null;

    final memHit = peekCachedFileSync(cleanUrl);
    if (memHit != null) return memHit;

    try {
      final dir = await cacheDirectory;
      final hash = _hashUrl(cleanUrl);
      final file = _resolveFile(dir, cleanUrl, hash);

      if (await file.exists() && await file.length() > 0) {
        _putMemoryCache(cleanUrl, file);
        _recordAccess(hash);
        if (!AppPaths.isTestEnvironment) {
          unawaited(_checkRevalidationDue(cleanUrl, file, hash));
        }
        return file;
      }
    } catch (_) {}
    return null;
  }

  static Future<void> _atomicWriteBytes(File target, List<int> bytes) async {
    final tmp = File('${target.path}.tmp.${_writeSeq++}');
    await tmp.writeAsBytes(bytes, flush: false);
    if (await target.exists()) {
      try {
        await target.delete();
      } catch (_) {}
    }
    await tmp.rename(target.path);
  }

  /// Downloads and caches a thumbnail image, enforcing the 150MB LRU limit.
  static Future<File?> fetchAndCache(String url, {Map<String, String>? headers}) {
    final cleanUrl = url.trim();
    if (cleanUrl.isEmpty) return Future.value(null);

    final existing = _inFlight[cleanUrl];
    if (existing != null) return existing;

    final future = _doFetchAndCache(cleanUrl, headers: headers);
    _inFlight[cleanUrl] = future;
    return future.whenComplete(() {
      _inFlight.remove(cleanUrl);
    });
  }

  static Future<File?> _doFetchAndCache(String cleanUrl, {Map<String, String>? headers}) async {
    try {
      final existing = await getCachedFile(cleanUrl);
      if (existing != null) return existing;

      final dir = await cacheDirectory;
      final hash = _hashUrl(cleanUrl);
      final file = _resolveFile(dir, cleanUrl, hash);

      final response = await _dio.get<List<int>>(
        cleanUrl,
        options: Options(
          responseType: ResponseType.bytes,
          headers: headers,
          receiveTimeout: const Duration(seconds: 12),
          sendTimeout: const Duration(seconds: 6),
          extra: const {'skip_retry': true},
        ),
      );

      final bytes = response.data;
      if (bytes != null && bytes.isNotEmpty) {
        await _atomicWriteBytes(file, bytes);
        _putMemoryCache(cleanUrl, file);

        final etag = response.headers.value('etag');
        final lastModified = response.headers.value('last-modified');
        final now = DateTime.now().millisecondsSinceEpoch;

        final db = await _getMetaDb();
        if (db != null) {
          try {
            db.execute('''
              INSERT OR REPLACE INTO thumb_cache
              (url_hash, file_path, byte_size, etag, last_modified, accessed_at, checked_at)
              VALUES (?, ?, ?, ?, ?, ?, ?)
            ''', [hash, file.path, bytes.length, etag, lastModified, now, now]);

            await _enforceQuota(db);
          } catch (_) {}
        }

        return file;
      }
    } catch (_) {}
    return null;
  }

  /// Smart background revalidation using HTTP conditional headers (ETag / If-Modified-Since).
  /// If 304 Not Modified: updates check timestamp, transferring 0 body bytes.
  /// If 200 OK: silently updates the disk file and metadata without UI disruption.
  static Future<void> _revalidateInBackground(
    String url,
    File file,
    String hash,
    String? etag,
    String? lastModified,
  ) async {
    if (_activeRevalidations >= _maxConcurrentRevalidations) return;
    _activeRevalidations++;
    try {
      final headers = <String, dynamic>{};
      if (etag != null && etag.isNotEmpty) {
        headers['if-none-match'] = etag;
      }
      if (lastModified != null && lastModified.isNotEmpty) {
        headers['if-modified-since'] = lastModified;
      }

      final res = await _dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          headers: headers,
          receiveTimeout: const Duration(seconds: 8),
          validateStatus: (status) => status == 200 || status == 304,
          extra: const {'skip_retry': true},
        ),
      );

      final now = DateTime.now().millisecondsSinceEpoch;
      final db = await _getMetaDb();

      if (res.statusCode == 304) {
        // Still fresh! Update checked_at timestamp
        db?.execute('''
          UPDATE thumb_cache SET checked_at = ? WHERE url_hash = ?
        ''', [now, hash]);
      } else if (res.statusCode == 200 && res.data != null && res.data!.isNotEmpty) {
        // Updated on origin: write new bytes atomically
        await _atomicWriteBytes(file, res.data!);
        _putMemoryCache(url, file);
        final newEtag = res.headers.value('etag') ?? etag;
        final newLastMod = res.headers.value('last-modified') ?? lastModified;

        db?.execute('''
          UPDATE thumb_cache
          SET byte_size = ?, etag = ?, last_modified = ?, checked_at = ?
          WHERE url_hash = ?
        ''', [res.data!.length, newEtag, newLastMod, now, hash]);

        if (db != null) {
          await _enforceQuota(db);
        }
      }
    } catch (_) {
      // Background revalidation is non-blocking and silent
    } finally {
      _activeRevalidations--;
    }
  }

  /// Evicts oldest accessed thumbnails when cache size exceeds 150 MB until below 135 MB.
  static Future<void> _enforceQuota(Database db) async {
    try {
      final sumRow = db.select('SELECT SUM(byte_size) AS total FROM thumb_cache');
      final total = (sumRow.first['total'] as num?)?.toInt() ?? 0;
      if (total <= maxCacheBytes) return;

      int currentTotal = total;
      final rows = db.select('''
        SELECT url_hash, file_path, byte_size FROM thumb_cache
        ORDER BY accessed_at ASC
        LIMIT 50
      ''');

      final deletedHashes = <String>[];
      for (final r in rows) {
        if (currentTotal <= lowWatermarkBytes) break;
        final hash = r['url_hash']?.toString() ?? '';
        final path = r['file_path']?.toString() ?? '';
        final size = (r['byte_size'] as num?)?.toInt() ?? 0;

        try {
          final f = File(path);
          if (f.existsSync()) {
            f.deleteSync();
          }
        } catch (_) {}

        deletedHashes.add(hash);
        currentTotal -= size;
      }

      if (deletedHashes.isNotEmpty) {
        db.execute('BEGIN IMMEDIATE;');
        try {
          final stmt = db.prepare('DELETE FROM thumb_cache WHERE url_hash = ?');
          for (final h in deletedHashes) {
            stmt.execute([h]);
          }
          stmt.dispose();
          db.execute('COMMIT;');
        } catch (_) {
          try {
            db.execute('ROLLBACK;');
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// Clears the thumbnail cache and resets metadata.
  static Future<void> clearAll() async {
    try {
      _memoryFileCache.clear();
      _accessFlushTimer?.cancel();
      _accessFlushTimer = null;
      _pendingAccesses.clear();
      final dirPath = await cacheDirectory;
      final dir = Directory(dirPath);
      if (dir.existsSync()) {
        dir.deleteSync(recursive: true);
        dir.createSync(recursive: true);
      }
      _metaDb?.execute('DELETE FROM thumb_cache');
    } catch (_) {}
  }
}

class CachedThumbnailImage extends StatefulWidget {
  final String url;
  final BoxFit fit;
  final AlignmentGeometry alignment;
  final int? cacheWidth;
  final int? cacheHeight;
  final WidgetBuilder? placeholderBuilder;
  final WidgetBuilder? errorBuilder;

  const CachedThumbnailImage({
    super.key,
    required this.url,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.cacheWidth,
    this.cacheHeight,
    this.placeholderBuilder,
    this.errorBuilder,
  });

  /// Constrain at most one decode axis so Flutter preserves source aspect
  /// ratio and BoxFit.cover crops cleanly instead of stretching.
  static ({int? width, int? height}) resolveDecodeDimensions({
    int? cacheWidth,
    int? cacheHeight,
  }) {
    final int? effectiveWidth =
        cacheWidth ?? (cacheHeight == null ? 480 : null);
    final int? effectiveHeight = cacheWidth != null ? null : cacheHeight;
    return (width: effectiveWidth, height: effectiveHeight);
  }

  @override
  State<CachedThumbnailImage> createState() => _CachedThumbnailImageState();
}

class _CachedThumbnailImageState extends State<CachedThumbnailImage> {
  File? _cachedFile;
  bool _loading = true;
  bool _hasError = false;
  int _loadSequence = 0;

  @override
  void initState() {
    super.initState();
    _syncSeedFromCache();
    if (_cachedFile == null) {
      _loadImage();
    }
  }

  void _syncSeedFromCache() {
    final targetUrl = widget.url.trim();
    if (targetUrl.isEmpty) {
      _cachedFile = null;
      _loading = false;
      _hasError = true;
      return;
    }
    final hit = AppThumbnailCache.peekCachedFileSync(targetUrl);
    _cachedFile = hit;
    _loading = hit == null;
    _hasError = false;
  }

  @override
  void didUpdateWidget(CachedThumbnailImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _loadSequence++;
      setState(_syncSeedFromCache);
      if (_cachedFile == null && !_hasError) {
        _loadImage();
      }
    }
  }

  Future<void> _loadImage() async {
    final currentSeq = ++_loadSequence;
    final targetUrl = widget.url.trim();
    if (targetUrl.isEmpty) {
      if (mounted) setState(() => _hasError = true);
      return;
    }

    final local = await AppThumbnailCache.getCachedFile(targetUrl);
    if (!mounted || currentSeq != _loadSequence) return;
    if (local != null) {
      setState(() {
        _cachedFile = local;
        _loading = false;
        _hasError = false;
      });
      return;
    }

    final fetched = await AppThumbnailCache.fetchAndCache(targetUrl);
    if (!mounted || currentSeq != _loadSequence) return;
    setState(() {
      _cachedFile = fetched;
      _loading = false;
      _hasError = fetched == null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_hasError) {
      return widget.errorBuilder?.call(context) ?? const SizedBox.shrink();
    }

    if (_cachedFile != null) {
      final dims = CachedThumbnailImage.resolveDecodeDimensions(
        cacheWidth: widget.cacheWidth,
        cacheHeight: widget.cacheHeight,
      );
      return Image.file(
        _cachedFile!,
        fit: widget.fit,
        alignment: widget.alignment,
        cacheWidth: dims.width,
        cacheHeight: dims.height,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) =>
            widget.errorBuilder?.call(context) ?? const SizedBox.shrink(),
      );
    }

    if (_loading) {
      return widget.placeholderBuilder?.call(context) ?? const SizedBox.shrink();
    }

    return widget.errorBuilder?.call(context) ?? const SizedBox.shrink();
  }
}
