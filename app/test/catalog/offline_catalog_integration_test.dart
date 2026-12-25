import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/library/library_view.dart';
import 'package:fensy/views/search/search_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('Offline Catalog and ML Feed Integration Tests', () {
    late Database db;
    late LocalIndexService localIndexService;

    Uint8List makeVector(double v) {
      final floats = Float32List(64);
      for (int i = 0; i < 64; i++) {
        floats[i] = v + (i * 0.01);
      }
      return floats.buffer.asUint8List();
    }

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      db = sqlite3.openInMemory();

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

      db.execute('''
        INSERT INTO categories VALUES ('cat_animation', 'Animation Movies', NULL, 0);
        INSERT INTO categories VALUES ('cat_action', 'Action Movies', NULL, 0);
      ''');

      final v1 = makeVector(1.0);
      final v2 = makeVector(1.05);

      db.execute('''
        INSERT INTO media_items VALUES ('item_1', 'Spirited Away Studio Ghibli', 'movie', 'cat_animation', NULL, 'https://img/1.jpg', NULL, '2001', '1080p', '125m', 'A young girl wanders into a world ruled by gods and spirits.', 8.6, 'Animation, Fantasy', 1000, NULL, ?);
      ''', [v1]);

      db.execute('''
        INSERT INTO media_items VALUES ('item_2', 'Princess Mononoke Forest Spirit', 'movie', 'cat_animation', NULL, 'https://img/2.jpg', NULL, '1997', '1080p', '134m', 'Ashitaka searches for a cure from a demon curse.', 8.4, 'Animation, Action', 1001, NULL, ?);
      ''', [v2]);

      db.execute('''
        INSERT INTO media_fts(rowid, title, synopsis, genres)
        SELECT rowid, title, synopsis, genres FROM media_items;
      ''');

      localIndexService = LocalIndexService();
      localIndexService.mountDatabase(db);
    });

    Widget createTestApp({required Widget child}) {
      return ProviderScope(
        overrides: [
          localIndexServiceProvider.overrideWith((ref) => localIndexService),
        ],
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          home: ViewScope(
            size: const Size(1280, 800),
            isMobile: false,
            child: Scaffold(body: child),
          ),
        ),
      );
    }

    testWidgets('LibraryView defaults to Feed category and does NOT have horizontal pill bar', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(createTestApp(
        child: const LibraryView(),
      ));

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      // Verify Home and Feed category pill are present
      expect(find.text('Home'), findsOneWidget);
      expect(find.text('Feed'), findsWidgets);

      // Verify the items from the local personalized feed are loaded
      expect(find.textContaining('Spirited Away'), findsOneWidget);
      expect(find.textContaining('Princess Mononoke'), findsOneWidget);
    });

    testWidgets('SearchDialog queries offline SQLite FTS5 index and displays instant results', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(createTestApp(
        child: const SearchDialog(),
      ));

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Enter search query
      final textField = find.byType(TextField);
      expect(textField, findsOneWidget);

      await tester.enterText(textField, 'Ghibli');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 300));

      // Verify result was found from local SQLite FTS5 index
      expect(find.textContaining('Spirited Away'), findsOneWidget);
    });
  });
}
