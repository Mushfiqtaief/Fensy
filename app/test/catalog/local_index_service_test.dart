import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:fensy/catalog/category_classifier.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/providers/history_providers.dart';

void main() {
  group('LocalIndexService Tests', () {
    late Database db;
    late LocalIndexService service;

    // Helper to generate a dummy 64-dim float32 vector (256 bytes)
    Uint8List generateEmbedding(double baseVal) {
      final floats = Float32List(64);
      for (int i = 0; i < 64; i++) {
        floats[i] = baseVal + (i * 0.01);
      }
      return floats.buffer.asUint8List();
    }

    setUp(() {
      db = sqlite3.openInMemory();

      // Create schema matching crawler.py
      db.execute('''
        CREATE TABLE categories (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            parent_id TEXT,
            item_count INTEGER DEFAULT 0
        );
      ''');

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
            embedding BLOB NOT NULL
        );
      ''');

      db.execute('''
        CREATE VIRTUAL TABLE media_fts USING fts5(
            title, synopsis, genres,
            content='media_items',
            content_rowid='rowid'
        );
      ''');

      // Populate test data
      db.execute('''
        INSERT INTO categories VALUES ('1', 'Movies', NULL, 0);
        INSERT INTO categories VALUES ('101', 'Action Movies', '1', 0);
        INSERT INTO categories VALUES ('2', 'TV Series', NULL, 0);
        INSERT INTO categories VALUES ('11', 'Software', NULL, 0);
        INSERT INTO categories VALUES ('248', 'Others Software', '11', 0);
        INSERT INTO categories VALUES ('14', 'Mobile Apps & Games', NULL, 0);
        INSERT INTO categories VALUES ('76', 'Apps', '14', 0);
      ''');

      final vec1 = generateEmbedding(1.0);
      final vec2 = generateEmbedding(1.1);
      final vec3 = generateEmbedding(-1.0);
      final vec4 = generateEmbedding(0.5);
      final vec5 = generateEmbedding(0.51);

      db.execute('''
        INSERT INTO media_items (id, title, type, category_id, sub_category_id, poster_url, banner_url, year, quality, duration_text, synopsis, rating, genres, created_at, embedding)
        VALUES ('m1', 'Inception Sci-Fi Thriller', 'movie', '1', '101', 'https://img/m1.jpg', NULL, '2010', '1080p', '148 min', 'A thief who steals corporate secrets through dream-sharing tech.', 8.8, 'Sci-Fi, Action', 1600000001, ?);
      ''', [vec1]);

      db.execute('''
        INSERT INTO media_items (id, title, type, category_id, sub_category_id, poster_url, banner_url, year, quality, duration_text, synopsis, rating, genres, created_at, embedding)
        VALUES ('m2', 'Interstellar Space Journey', 'movie', '1', '101', 'https://img/m2.jpg', NULL, '2014', '4K', '169 min', 'Explorers travel through a wormhole in space to ensure humanity survival.', 8.7, 'Sci-Fi, Adventure', 1600000002, ?);
      ''', [vec2]);

      db.execute('''
        INSERT INTO media_items (id, title, type, category_id, sub_category_id, poster_url, banner_url, year, quality, duration_text, synopsis, rating, genres, created_at, embedding)
        VALUES ('m3', 'The Dark Knight Joker', 'movie', '1', '101', 'https://img/m3.jpg', NULL, '2008', '1080p', '152 min', 'Batman battles the Joker in Gotham City.', 9.0, 'Action, Crime', 1600000003, ?);
      ''', [vec3]);

      // Non-video rows: legacy index data that must never surface.
      db.execute('''
        INSERT INTO media_items (id, title, type, category_id, sub_category_id, poster_url, banner_url, year, quality, duration_text, synopsis, rating, genres, created_at, embedding)
        VALUES ('s1', 'Circle Network Apk', 'movie', '14', '76', 'https://img/s1.jpg', NULL, '2023', NULL, NULL, 'Android application package.', 0.0, 'Mobile Apps & Games, Apps', 1600000004, ?);
      ''', [vec4]);

      db.execute('''
        INSERT INTO media_items (id, title, type, category_id, sub_category_id, poster_url, banner_url, year, quality, duration_text, synopsis, rating, genres, created_at, embedding)
        VALUES ('s2', 'Smart Switch PC Setup Samsung', 'movie', '11', '248', 'https://img/s2.jpg', NULL, '2022', NULL, NULL, 'Data transfer utility for PC.', 0.0, 'Software, Others Software', 1600000005, ?);
      ''', [vec5]);

      // Populate FTS5 table
      db.execute('''
        INSERT INTO media_fts(rowid, title, synopsis, genres)
        SELECT rowid, title, synopsis, genres FROM media_items;
      ''');

      service = LocalIndexService();
      service.mountDatabase(db);
    });

    tearDown(() {
      service.dispose();
    });

    test('isReady returns true when mounted', () {
      expect(service.isReady, isTrue);
    });

    test('FTS5 search finds items by keyword and partial word', () async {
      final results = await service.search('dream');
      expect(results.length, equals(1));
      expect(results.first.title, contains('Inception'));

      final spaceResults = await service.search('space');
      expect(spaceResults.length, equals(1));
      expect(spaceResults.first.title, contains('Interstellar'));
    });

    test('LIKE fallback finds items when FTS has special symbols or empty', () async {
      final results = await service.search('Gotham');
      expect(results.isNotEmpty, isTrue);
      expect(results.first.title, contains('Dark Knight'));
    });

    test('getCategories returns hierarchical categories with children', () async {
      final categories = await service.getCategories();
      expect(categories.length, equals(2)); // Movies, TV Series
      final movies = categories.firstWhere((c) => c.id == '1');
      expect(movies.name, equals('Movies'));
      expect(movies.children.length, equals(1));
      expect(movies.children.first.name, equals('Action Movies'));

      // Non-video categories must never be listed.
      expect(categories.any((c) => c.id == '11'), isFalse);
      expect(categories.any((c) => c.id == '14'), isFalse);
    });

    test('getCatalogByCategory returns filtered items', () async {
      final items = await service.getCatalogByCategory('101');
      expect(items.length, equals(3));
    });

    test('getCatalogByCategory rejects non-video category ids', () async {
      expect(await service.getCatalogByCategory('11'), isEmpty);
      expect(await service.getCatalogByCategory('14'), isEmpty);
      expect(await service.getCatalogByCategory('76'), isEmpty);
    });

    test('search drops non-video rows matched by legacy index data', () async {
      final circle = await service.search('circle');
      expect(circle.any((i) => i.title.contains('Apk')), isFalse);

      final pcSoft = await service.search('software');
      expect(pcSoft.any((i) => i.id == 's2'), isFalse);

      final smartSwitch = await service.search('Smart Switch');
      expect(smartSwitch.any((i) => i.id == 's2'), isFalse);
    });

    test('non-video rows never surface in feed or related items', () async {
      final history = [
        WatchHistoryItem(
          id: 'm1',
          title: 'Inception',
          streamUrl: 'https://stream/m1.mp4',
          positionMs: 148 * 60000,
          durationMs: 148 * 60000,
          lastWatchedAt: DateTime.now(),
          isCompleted: true,
        ),
      ];

      final feed = await service.getPersonalizedFeed(
        history: history,
        favoriteIds: [],
        count: 10,
        diversityLambda: 0.9,
      );
      expect(feed.any((i) => i.id == 's1' || i.id == 's2'), isFalse);

      final related = await service.getRelatedItems('m1', count: 10);
      expect(related.any((i) => i.id == 's1' || i.id == 's2'), isFalse);
    });

    test('getPersonalizedFeed ranks items matching user taste history', () async {
      // User watched Inception (m1) to completion
      final history = [
        WatchHistoryItem(
          id: 'm1',
          title: 'Inception',
          streamUrl: 'https://stream/m1.mp4',
          positionMs: 148 * 60000,
          durationMs: 148 * 60000,
          lastWatchedAt: DateTime.now(),
          isCompleted: true,
        ),
      ];

      final feed = await service.getPersonalizedFeed(
        history: history,
        favoriteIds: [],
        count: 2,
        diversityLambda: 0.9,
      );

      expect(feed.isNotEmpty, isTrue);
      // Because m1 and m2 have high vector similarity, m2 or m1 should be top ranked
      expect(feed.any((item) => item.id == 'm2' || item.id == 'm1'), isTrue);
    });

    test('getPersonalizedFeed supports pagination with page and excludeIds', () async {
      final page1 = await service.getPersonalizedFeed(
        history: [],
        favoriteIds: [],
        page: 1,
        limit: 1,
      );
      expect(page1.length, equals(1));
      final firstId = page1.first.id;

      final page2 = await service.getPersonalizedFeed(
        history: [],
        favoriteIds: [],
        page: 2,
        limit: 1,
        excludeIds: {firstId},
      );
      expect(page2.length, equals(1));
      expect(page2.first.id, isNot(equals(firstId)));
    });

    test('getPersonalizedFeed cascades to general catalog for infinite scrolling', () async {
      // Database has 3 valid video media items ('m1', 'm2', 'm3')
      final feed = await service.getPersonalizedFeed(
        history: [],
        favoriteIds: [],
        page: 1,
        limit: 10, // Requesting more than embeddings pool
      );
      expect(feed.length, equals(3));
      expect(feed.map((i) => i.id).toSet(), containsAll(['m1', 'm2', 'm3']));

      // Exclude all 3 items -> returns empty list
      final emptyFeed = await service.getPersonalizedFeed(
        history: [],
        favoriteIds: [],
        page: 2,
        limit: 10,
        excludeIds: {'m1', 'm2', 'm3'},
      );
      expect(emptyFeed, isEmpty);
    });

    test('getRelatedItems finds nearest neighbors', () async {
      final related = await service.getRelatedItems('m1', count: 1);
      expect(related.isNotEmpty, isTrue);
      expect(related.first.id, equals('m2'));
    });

    test('concurrent ensureMountedForPlugin and initialize serialize without dropping callers', () async {
      final tempDir = Directory.systemTemp.createTempSync('local_index_lock_test_');
      final diskService = LocalIndexService();
      try {
        AppPaths.setCustomRootDir(tempDir.path);
        final dbDir = await AppPaths.databasesDir;
        final dbAPath = p.join(dbDir, 'plugin_a.db');
        final dbBPath = p.join(dbDir, 'plugin_b.db');

        void createDiskDb(String path, String itemId, String title) {
          final fileDb = sqlite3.open(path);
          fileDb.execute('''
            CREATE TABLE categories (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              parent_id TEXT,
              item_count INTEGER DEFAULT 0
            );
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
              embedding BLOB NOT NULL
            );
          ''');
          fileDb.execute(
            'INSERT INTO media_items (id, title, type, category_id, created_at, embedding) VALUES (?, ?, ?, ?, ?, ?)',
            [itemId, title, 'movie', '1', 1700000000, generateEmbedding(0.1)],
          );
          fileDb.dispose();
        }

        createDiskDb(dbAPath, 'a1', 'Alpha Movie');
        createDiskDb(dbBPath, 'b1', 'Beta Movie');

        final results = await Future.wait<Object?>([
          diskService.ensureMountedForPlugin(pluginId: 'plugin_a'),
          diskService.initialize(preferredFilename: 'plugin_a.db'),
          diskService.initialize(explicitPath: dbAPath),
          diskService.ensureMountedForPlugin(pluginId: 'plugin_b'),
          diskService.initialize(preferredFilename: 'plugin_b.db'),
        ]);

        expect(results[1], isTrue);
        expect(results[2], isTrue);
        expect(results[4], isTrue);
        expect(diskService.isReady, isTrue);
        expect(
          p.canonicalize(diskService.dbPath ?? ''),
          equals(p.canonicalize(dbBPath)),
        );
      } finally {
        diskService.dispose();
        AppPaths.setCustomRootDir(p.join(Directory.systemTemp.path, 'fensy_test'));
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('readTotalItemsFromFile reads plugin_info.total_items and falls back to media_items COUNT(*)', () {
      final tempDir = Directory.systemTemp.createTempSync('local_index_count_test_');
      try {
        final infoDbPath = p.join(tempDir.path, 'with_info.db');
        final infoDb = sqlite3.open(infoDbPath);
        infoDb.execute('''
          CREATE TABLE plugin_info (key TEXT PRIMARY KEY, value TEXT);
          CREATE TABLE media_items (id TEXT PRIMARY KEY, title TEXT);
          INSERT INTO plugin_info VALUES ('total_items', '42');
          INSERT INTO media_items VALUES ('1', 'One');
        ''');
        infoDb.dispose();

        expect(LocalIndexService.readTotalItemsFromFile(infoDbPath), equals(42));

        final fallbackDbPath = p.join(tempDir.path, 'fallback.db');
        final fallbackDb = sqlite3.open(fallbackDbPath);
        fallbackDb.execute('''
          CREATE TABLE plugin_info (key TEXT PRIMARY KEY, value TEXT);
          CREATE TABLE media_items (id TEXT PRIMARY KEY, title TEXT);
          INSERT INTO media_items VALUES ('1', 'One');
          INSERT INTO media_items VALUES ('2', 'Two');
          INSERT INTO media_items VALUES ('3', 'Three');
        ''');
        fallbackDb.dispose();

        expect(LocalIndexService.readTotalItemsFromFile(fallbackDbPath), equals(3));
        expect(
          LocalIndexService.readTotalItemsFromFile(p.join(tempDir.path, 'missing.db')),
          equals(0),
        );
      } finally {
        try {
          tempDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    });

    test('multi-database concurrent searchAll and UniversalCategory queries', () async {
      final multiService = LocalIndexService();
      final dbA = sqlite3.openInMemory();
      final dbB = sqlite3.openInMemory();

      for (final targetDb in [dbA, dbB]) {
        targetDb.execute('''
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
              embedding BLOB
          );
          CREATE VIRTUAL TABLE media_fts USING fts5(
              title, synopsis, genres,
              content='media_items',
              content_rowid='rowid'
          );
        ''');
      }

      // Populate DB A (CircleFTP)
      dbA.execute('''
        INSERT INTO media_items VALUES (
          'a1', 'Deadpool & Wolverine (2024)', 'movie', '1', NULL,
          'http://circleftp.net/dp.jpg', NULL, '2024', '1080p', '127 min',
          'Wolverine joins Deadpool', 7.9, 'Action, Sci-Fi', 1718000000, NULL, NULL
        );
        INSERT INTO media_items VALUES (
          'a2', 'Oppenheimer (2023)', 'movie', '1', NULL,
          'http://circleftp.net/opp.jpg', NULL, '2023', '1080p', '180 min',
          'Biographical drama', 8.9, 'Biography, Drama, History', 1718000000, NULL, NULL
        );
      ''');

      // Populate DB B (SourceB)
      dbB.execute('''
        INSERT INTO media_items VALUES (
          'b1', 'Deadpool & Wolverine [Dual Audio]', 'movie', '569265', NULL,
          'https://sourceb.example/dp.jpg', NULL, '2024', '4K UHD', '127 min',
          'Wolverine and Deadpool team up', 8.2, 'Action, Sci-Fi', 1718000000, NULL, NULL
        );
        INSERT INTO media_items VALUES (
          'b2', 'Breaking Bad', 'series', '569265', NULL,
          'https://sourceb.example/bb.jpg', NULL, '2008', '1080p', '47 min',
          'Chemistry teacher cooks meth', 9.5, 'Crime, Drama, Thriller', 1718000000, NULL, NULL
        );
      ''');

      multiService.mountDatabase(dbA, pluginId: 'bdix.circleftp');
      multiService.mountDatabase(dbB, pluginId: 'com.sourceb');

      expect(multiService.mountedPluginIds, containsAll(['bdix.circleftp', 'com.sourceb']));

      // 1. searchAll should find results across both and deduplicate Deadpool & Wolverine
      final searchResults = await multiService.searchAll('Deadpool');
      expect(searchResults.length, 1);
      final dp = searchResults.first;
      expect(dp.alternateSources.length, 2);
      expect(dp.rating, 8.2); // picks higher rating

      // 2. searchAll for Oppenheimer returns CircleFTP item stamped with pluginId
      final oppResults = await multiService.searchAll('Oppenheimer');
      expect(oppResults.length, 1);
      expect(oppResults.first.pluginId, 'bdix.circleftp');

      // 3. getCatalogByUniversalCategory for TV Shows returns Breaking Bad stamped with SourceB
      final seriesResults = await multiService.getCatalogByUniversalCategory(
        UniversalCategory.tvShows,
      );
      expect(seriesResults.any((s) => s.id == 'b2' && s.pluginId == 'com.sourceb'), isTrue);

      multiService.dispose();
    });
  });
}
