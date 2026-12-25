import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/models/playable_source.dart';
import 'package:fensy/plugins/models/source_manifest.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/library/library_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeContentSource extends ContentSource {
  _FakeContentSource({
    required this.manifest,
    required Future<List<CategoryItem>> Function() onGetCategories,
    required Future<List<MediaItem>> Function(String categoryId, int page)
        onGetCatalog,
  })  : _onGetCategories = onGetCategories,
        _onGetCatalog = onGetCatalog;

  @override
  final SourceManifest manifest;
  final Future<List<CategoryItem>> Function() _onGetCategories;
  final Future<List<MediaItem>> Function(String categoryId, int page)
      _onGetCatalog;

  @override
  Future<List<CategoryItem>> getCategories() => _onGetCategories();

  @override
  Future<List<MediaItem>> getCatalog({
    required String categoryId,
    int page = 1,
  }) =>
      _onGetCatalog(categoryId, page);

  @override
  Future<List<MediaItem>> search(String query) async => const [];

  @override
  Future<PlayableSource> resolve(String mediaId) =>
      throw UnimplementedError();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('LibraryView renders Continue Watching carousel when history exists',
      (WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    // Add a partially watched item
    await container.read(watchHistoryProvider.notifier).updateProgress(
          id: 'history-item-1',
          title: 'Oppenheimer (2023)',
          streamUrl: 'http://example.com/oppenheimer.mkv',
          position: const Duration(minutes: 45),
          duration: const Duration(hours: 3),
        );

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
          home: const LibraryView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Verify Continue Watching carousel
    expect(find.text('Continue Watching'), findsOneWidget);
    expect(find.text('Oppenheimer (2023)'), findsOneWidget);
  });

  testWidgets(
      'LibraryView discards slow in-flight getCategories from old plugin after switching activeSourceProvider',
      (WidgetTester tester) async {
    final slowCategoriesCompleter = Completer<List<CategoryItem>>();
    var slowCatalogCalled = false;

    final slowPlugin = _FakeContentSource(
      manifest: const SourceManifest(
        id: 'plugin.slow',
        name: 'Slow Plugin',
        baseUrl: 'https://slow.example.com',
      ),
      onGetCategories: () => slowCategoriesCompleter.future,
      onGetCatalog: (categoryId, page) async {
        slowCatalogCalled = true;
        return const [
          MediaItem(
            id: 'slow-1',
            title: 'Stale Slow Movie',
            type: MediaType.movie,
          ),
        ];
      },
    );

    final fastPlugin = _FakeContentSource(
      manifest: const SourceManifest(
        id: 'plugin.fast',
        name: 'Fast Plugin',
        baseUrl: 'https://fast.example.com',
      ),
      onGetCategories: () async => const [
        CategoryItem(id: 'cat-fast', name: 'Fast Action'),
      ],
      onGetCatalog: (categoryId, page) async => const [
        MediaItem(
          id: 'fast-1',
          title: 'Fresh Fast Movie',
          type: MediaType.movie,
        ),
      ],
    );

    final container = ProviderContainer(
      overrides: [
        activeSourceProvider.overrideWith((ref) => slowPlugin),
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
          home: const LibraryView(),
        ),
      ),
    );

    // Let initState's _loadCategories advance to awaiting slowPlugin.getCategories().
    await tester.pump();
    await tester.pump();

    // Switch activeSourceProvider to fastPlugin while slowPlugin is still in flight.
    container.read(activeSourceProvider.notifier).state = fastPlugin;
    await tester.pumpAndSettle();

    expect(find.text('Fast Action'), findsOneWidget);
    expect(find.text('Fresh Fast Movie'), findsOneWidget);

    // Now resolve the stale slowPlugin categories future.
    slowCategoriesCompleter.complete(const [
      CategoryItem(id: 'cat-slow', name: 'Stale Slow Category'),
    ]);
    await tester.pumpAndSettle();

    expect(slowCatalogCalled, isFalse);
    expect(find.text('Fast Action'), findsOneWidget);
    expect(find.text('Fresh Fast Movie'), findsOneWidget);
    expect(find.text('Stale Slow Category'), findsNothing);
    expect(find.text('Stale Slow Movie'), findsNothing);
  });

  testWidgets(
      'LibraryView renders Figma Hybrid HeroSpotlight, favourite toggle, info sheet, and Popular carousel',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(414, 899);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final curatedPlugin = _FakeContentSource(
      manifest: const SourceManifest(
        id: 'plugin.curated',
        name: 'Curated Plugin',
        baseUrl: 'https://curated.example.com',
      ),
      onGetCategories: () async => const [
        CategoryItem(id: 'feed_featured', name: 'Featured'),
      ],
      onGetCatalog: (categoryId, page) async => List<MediaItem>.generate(
        14,
        (i) => MediaItem(
          id: 'item-$i',
          title: i == 0 ? 'Cyberpunk: Edgerunners' : 'Catalog Title $i',
          type: i == 0 ? MediaType.series : MediaType.movie,
          year: '2026',
          quality: i == 0 ? '4K HDR' : '1080p',
          synopsis: i == 0
              ? 'A street kid tries to survive in a technology and body modification obsessed city.'
              : 'Synopsis for item $i.',
          genres: i == 0 ? 'Animation, Sci-Fi, Action' : 'Drama, Action',
          rating: 8.7,
        ),
      ),
    );

    final container = ProviderContainer(
      overrides: [
        activeSourceProvider.overrideWith((ref) => curatedPlugin),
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
            size: const Size(414, 899),
            isMobile: true,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const LibraryView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('home_hero_banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('hero_play_button')), findsOneWidget);
    expect(find.byKey(const ValueKey('hero_favorite_button')), findsOneWidget);
    expect(find.byKey(const ValueKey('hero_info_button')), findsOneWidget);

    // Hero metadata appears without duplicating item-0 into the carousel.
    expect(find.text('Cyberpunk: Edgerunners'), findsOneWidget);
    expect(find.text('4K HDR'), findsOneWidget);
    expect(find.text('Animation'), findsNothing);
    expect(find.text('Sci-Fi'), findsNothing);

    expect(find.byKey(const ValueKey('home_popular_carousel')), findsOneWidget);
    expect(find.text('Popular'), findsOneWidget);

    // Toggling favourite adds hero item to favoritesProvider.
    expect(container.read(favoritesProvider), isEmpty);
    await tester.tap(find.byKey(const ValueKey('hero_favorite_button')));
    await tester.pumpAndSettle();
    expect(container.read(favoritesProvider).length, equals(1));
    expect(
      container.read(favoritesProvider).first.id,
      equals('item-0'),
    );

    // Tapping Info opens the detail bottom sheet with genres and Watch CTA.
    await tester.tap(find.byKey(const ValueKey('hero_info_button')));
    await tester.pumpAndSettle();
    expect(find.text('Animation'), findsOneWidget);
    expect(find.text('Sci-Fi'), findsOneWidget);
    expect(find.text('Watch'), findsOneWidget);
    Navigator.of(tester.element(find.text('Watch'))).pop();
    await tester.pumpAndSettle();

    // Swiping the hero banner horizontally reveals the next spotlight slide.
    await tester.drag(
      find.byKey(const ValueKey('home_hero_banner')),
      const Offset(-360, 0),
    );
    await tester.pumpAndSettle();
    expect(find.text('Catalog Title 1'), findsOneWidget);
  });

  testWidgets(
      'LibraryView ultrawide desktop renders hero spotlight, 14-item rails, Suggested for You, and Browse All without overflow',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(2560, 1080);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final widePlugin = _FakeContentSource(
      manifest: const SourceManifest(
        id: 'plugin.wide',
        name: 'Wide Plugin',
        baseUrl: 'https://wide.example.com',
      ),
      onGetCategories: () async => const [
        CategoryItem(id: 'cat-1', name: 'Popular Movies'),
        CategoryItem(id: 'cat-2', name: 'TV Shows'),
      ],
      onGetCatalog: (categoryId, page) async => List<MediaItem>.generate(
        50,
        (i) => MediaItem(
          id: 'wide-$i',
          title: 'Ultrawide Title $i',
          type: i.isEven ? MediaType.movie : MediaType.series,
          year: '2026',
          quality: '1080p',
          posterUrl: 'http://example.com/poster-$i.jpg',
          synopsis: 'Desktop spotlight synopsis for item $i.',
          genres: 'Drama, Action',
          rating: 8.2,
        ),
      ),
    );

    final container = ProviderContainer(
      overrides: [
        activeSourceProvider.overrideWith((ref) => widePlugin),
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
            size: const Size(2560, 1080),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const LibraryView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey('home_hero_banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('hero_play_button')), findsOneWidget);
    expect(find.byKey(const ValueKey('hero_favorite_button')), findsOneWidget);
    expect(find.byKey(const ValueKey('hero_info_button')), findsOneWidget);
    expect(find.text('Popular'), findsOneWidget);
    // Desktop Popular holds 14 items (5..18) so Suggested starts at item 19
    // and fills wide viewports beyond the mobile 7-item cap.
    expect(find.text('Ultrawide Title 12'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('For You'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('For You'), findsOneWidget);

    final suggestedFinder = find.byKey(const ValueKey('s__wide-19'));
    await tester.scrollUntilVisible(
      suggestedFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(suggestedFinder, findsOneWidget);
    final suggestedCardSize = tester.getSize(suggestedFinder);
    expect(suggestedCardSize.width, greaterThan(220));
    expect(
      (suggestedCardSize.height - (suggestedCardSize.width * 1.5)).abs(),
      lessThan(2.0),
    );

    await tester.scrollUntilVisible(
      find.text('All'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('All'), findsOneWidget);
    final gridFirstFinder = find.byKey(const ValueKey('g__wide-33'));
    await tester.scrollUntilVisible(
      gridFirstFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(gridFirstFinder, findsOneWidget);
    final gridCardSize = tester.getSize(gridFirstFinder);
    expect((gridCardSize.width - suggestedCardSize.width).abs(), lessThan(1.0));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'LibraryView reserves exact hero and category heights during initial load (0px shift for Continue Watching)',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(414, 899);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final catalogCompleter = Completer<List<MediaItem>>();
    final asyncPlugin = _FakeContentSource(
      manifest: const SourceManifest(
        id: 'plugin.async',
        name: 'Async Plugin',
        baseUrl: 'https://async.example.com',
      ),
      onGetCategories: () async => const [
        CategoryItem(id: 'cat-movies', name: 'Movies'),
        CategoryItem(id: 'cat-series', name: 'Series'),
      ],
      onGetCatalog: (categoryId, page) => catalogCompleter.future,
    );

    final container = ProviderContainer(
      overrides: [
        activeSourceProvider.overrideWith((ref) => asyncPlugin),
      ],
    );
    addTearDown(container.dispose);

    await container.read(watchHistoryProvider.notifier).updateProgress(
          id: 'cw-1',
          title: 'Ratham (2023)',
          streamUrl: 'http://example.com/ratham.mkv',
          position: const Duration(minutes: 40),
          duration: const Duration(minutes: 68),
        );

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
            size: const Size(414, 899),
            isMobile: true,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const LibraryView(),
        ),
      ),
    );

    // Advance past async category load while catalog is still pending.
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('home_hero_skeleton')), findsOneWidget);
    expect(find.text('Continue Watching'), findsOneWidget);
    final loadingY = tester.getTopLeft(find.text('Continue Watching')).dy;

    // Now resolve the catalog items and settle.
    catalogCompleter.complete(
      List<MediaItem>.generate(
        14,
        (i) => MediaItem(
          id: 'loaded-$i',
          title: 'Loaded Title $i',
          type: MediaType.movie,
          year: '2026',
          quality: '1080p',
          rating: 7.5,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('home_hero_banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('home_hero_skeleton')), findsNothing);
    final loadedY = tester.getTopLeft(find.text('Continue Watching')).dy;

    expect((loadedY - loadingY).abs(), lessThan(1.0));
  });
}
