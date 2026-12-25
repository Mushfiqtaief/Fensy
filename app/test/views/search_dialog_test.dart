import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/models/playable_source.dart';
import 'package:fensy/plugins/models/source_manifest.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/search/search_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

class _DirectApiSource extends ContentSource {
  _DirectApiSource({
    required this.manifest,
    required Future<List<MediaItem>> Function(String query) onSearch,
  }) : _onSearch = onSearch;

  @override
  final SourceManifest manifest;
  final Future<List<MediaItem>> Function(String query) _onSearch;

  @override
  Future<List<CategoryItem>> getCategories() async => const [];

  @override
  Future<List<MediaItem>> getCatalog({
    required String categoryId,
    int page = 1,
  }) async =>
      const [];

  @override
  Future<List<MediaItem>> search(String query) => _onSearch(query);

  @override
  Future<PlayableSource> resolve(String mediaId) =>
      throw UnimplementedError();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('SearchDialog popup opens and dismisses on Escape or button',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => ViewScope(
            size: const Size(1280, 800),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () => SearchDialog.show(ctx),
                  child: const Text('Open Search Popup'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Tap to open search popup
    await tester.tap(find.text('Open Search Popup'));
    await tester.pumpAndSettle();

    // Dialog is visible with hint
    expect(find.byType(SearchDialog), findsOneWidget);
    expect(find.text('Search...'), findsOneWidget);

    // Dismiss by tapping close button
    await tester.tap(find.byTooltip('Close Search'));
    await tester.pumpAndSettle();

    expect(find.byType(SearchDialog), findsNothing);
  });

  testWidgets(
      'SearchDialog unmounts stale plugin DB when searching under a direct-API active plugin',
      (WidgetTester tester) async {
    // Mount an in-memory SQLite DB representing a stale offline plugin (e.g. CircleFTP).
    final staleDb = sqlite3.openInMemory();
    staleDb.execute('''
      CREATE TABLE media_items (
        id TEXT PRIMARY KEY,
        title TEXT,
        type TEXT,
        poster_url TEXT,
        banner_url TEXT,
        year TEXT,
        quality TEXT,
        duration_text TEXT,
        synopsis TEXT,
        category_id TEXT,
        sub_category_id TEXT,
        created_at INTEGER
      );
    ''');
    staleDb.execute('''
      INSERT INTO media_items (id, title, type, year, quality, synopsis, category_id, sub_category_id, created_at)
      VALUES ('stale-1', 'Inception Stale Offline Hit', 'movie', '2010', '1080p', 'Dream heist', '1', '1', 100);
    ''');

    final localIndex = LocalIndexService();
    localIndex.mountDatabase(staleDb, path: 'bdix.circleftp.db');
    expect(localIndex.isReady, isTrue);

    final directApiPlugin = _DirectApiSource(
      manifest: const SourceManifest(
        id: 'global.direct.source',
        name: 'Direct Source',
        baseUrl: 'https://direct.example.com',
      ),
      onSearch: (query) async => [
        MediaItem(
          id: 'direct-1',
          title: 'Inception Direct API Hit ($query)',
          type: MediaType.movie,
          year: '2010',
        ),
      ],
    );

    final container = ProviderContainer(
      overrides: [
        localIndexServiceProvider.overrideWith((ref) => localIndex),
        activeSourceProvider.overrideWith((ref) => directApiPlugin),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => ViewScope(
            size: const Size(1280, 800),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const Scaffold(
            body: SearchDialog(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'Inception');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();

    // Stale DB must be unmounted and only direct-API result rendered.
    expect(localIndex.isReady, isFalse);
    expect(find.text('Inception Direct API Hit (Inception)'), findsOneWidget);
    expect(find.text('Inception Stale Offline Hit'), findsNothing);
  });
}
