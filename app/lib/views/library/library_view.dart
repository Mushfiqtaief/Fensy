import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fensy/catalog/category_classifier.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/catalog/ml/feed_bandit.dart';
import 'package:fensy/common/common.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/core/sync/remote_config_sync_service.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/plugin_sync_service.dart';
import 'package:fensy/providers/app_mode_provider.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/models.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/skeleton_media_card.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/library/widgets/desktop_horizontal_rail.dart';
import 'package:fensy/views/library/widgets/home_hero_banner.dart';
import 'package:fensy/views/library/widgets/home_popular_carousel.dart';
import 'package:fensy/views/player/watch_view.dart';
import 'package:fensy/views/search/search_dialog.dart';
import 'package:fensy/widgets/media_card.dart';

class LibraryView extends ConsumerStatefulWidget {
  const LibraryView({super.key});

  @override
  ConsumerState<LibraryView> createState() => _LibraryViewState();
}

class _LibraryViewState extends ConsumerState<LibraryView>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  List<CategoryItem> _categories = [];
  CategoryItem? _selectedCategory;
  List<MediaItem> _items = [];
  bool _loadingCategories = true;
  bool _loadingCatalog = false;
  int _currentPage = 1;
  bool _loadingMore = false;
  bool _hasMore = true;
  int _loadGeneration = 0;
  String? _error;
  StreamSubscription? _mihomoSubscription;
  ProviderSubscription? _activeSourceSub;
  ProviderSubscription? _enabledPluginsSub;
  ProviderSubscription<AppContentMode>? _appModeSub;
  ProviderSubscription? _localIndexSub;
  ProviderSubscription? _historyFeedSub;
  ProviderSubscription? _favoritesFeedSub;
  Timer? _feedRefreshDebounce;
  String _lastFeedSignature = '';
  Set<String> _lastMountedIds = const {};
  int _lastMountRevision = 0;
  final _scrollController = ScrollController();

  String _computeFeedSignature() {
    final hist = ref.read(watchHistoryProvider);
    final favs = ref.read(favoritesProvider);
    final histKey = hist
        .take(5)
        .map((h) => '${h.mediaId}:${h.isCompleted ? 1 : (h.progress * 10).floor()}')
        .join(',');
    final favKey = favs.take(10).map((f) => f.id).join(',');
    return '$histKey|$favKey';
  }

  bool _pendingFeedRebuild = false;
  ProviderSubscription<bool>? _playbackIdleSub;

  void _scheduleReactiveFeedRebuild() {
    if (!mounted || _selectedCategory?.id != 'feed_for_you' || _loadingCategories) {
      return;
    }
    if (ref.read(playbackProvider).isPlaying) {
      _pendingFeedRebuild = true;
      return;
    }
    final nextSig = _computeFeedSignature();
    if (nextSig == _lastFeedSignature) return;
    _feedRefreshDebounce?.cancel();
    _feedRefreshDebounce = Timer(const Duration(milliseconds: 600), () {
      if (!mounted || _selectedCategory?.id != 'feed_for_you') return;
      _loadPersonalizedFeed(silent: true);
    });
  }

  bool get _isLiveTvMode =>
      ref.read(appModeProvider) == AppContentMode.liveTv ||
      ref.read(activeSourceProvider)?.manifest.isLiveTv == true;

  List<ContentSource> _activeModeSources() {
    final active = ref.read(activeSourceProvider);
    final modeSources = ref.read(modeSourcesProvider);
    if (modeSources.isNotEmpty) {
      if (active != null &&
          !modeSources.any((s) => s.manifest.id == active.manifest.id)) {
        return [active];
      }
      return modeSources;
    }
    return active != null ? [active] : const <ContentSource>[];
  }

  Set<String> _activeModePluginIds() =>
      _activeModeSources().map((s) => s.manifest.id).toSet();

  bool _tryHydrateFromPrewarmedCache() {
    if (_isLiveTvMode) return false;
    final localIndex = ref.read(localIndexServiceProvider);
    if (!localIndex.isReady) return false;
    final modeSources = _activeModeSources();
    if (modeSources.isNotEmpty &&
        !modeSources.any((s) => s.manifest.database != null)) {
      return false;
    }
    final enabledIds = _activeModePluginIds();
    final cachedCats =
        localIndex.peekCachedUniversalCategories(pluginIds: enabledIds);
    if (cachedCats == null || cachedCats.isEmpty) return false;

    final history = ref
        .read(watchHistoryProvider)
        .where((h) =>
            enabledIds.isEmpty ||
            h.pluginId == null ||
            enabledIds.contains(h.pluginId))
        .toList();
    final favIds = ref
        .read(favoritesProvider)
        .where((f) =>
            enabledIds.isEmpty ||
            f.pluginId == null ||
            enabledIds.contains(f.pluginId))
        .map((f) => f.id)
        .toList();
    final cachedFeed = localIndex.peekCachedPersonalizedFeed(
      history: history,
      favoriteIds: favIds,
      pluginIds: enabledIds,
      limit: LocalIndexService.homeFeedPage1Limit,
    );
    if (cachedFeed == null || cachedFeed.isEmpty) return false;

    final allCats = cachedCats.any((c) => c.id == feedCategory.id)
        ? cachedCats
        : [feedCategory, ...cachedCats];
    _categories = allCats;
    _selectedCategory = feedCategory;
    _items = cachedFeed;
    _loadingCategories = false;
    _loadingCatalog = false;
    _currentPage = 1;
    _hasMore = true;
    _lastMountedIds = localIndex.mountedPluginIds.toSet();
    _lastMountRevision = localIndex.mountRevision;
    _lastFeedSignature = _computeFeedSignature();
    unawaited(
      FeedImpressionTracker.instance
          .recordImpressions(cachedFeed.take(15).map((e) => e.id)),
    );
    AppLogger.info(
      'Library',
      'Synchronously hydrated ${allCats.length} categories & ${cachedFeed.length} Home feed items (0ms)',
    );
    if (!localIndex.hasExactFeedCache(
      history: history,
      favoriteIds: favIds,
      pluginIds: enabledIds,
      limit: LocalIndexService.homeFeedPage1Limit,
    )) {
      unawaited(_loadPersonalizedFeed(silent: true));
    }
    return true;
  }

  Future<void> _applySavedCategoryIfNonFeed() async {
    try {
      final activeId = ref.read(activeSourceProvider)?.manifest.id;
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      final savedCatId = prefs.getString(_categoryPrefKey(activeId));
      if (savedCatId == null || savedCatId == feedCategory.id) return;
      final match = _categories.where((c) => c.id == savedCatId).firstOrNull;
      if (match != null && _selectedCategory?.id != match.id) {
        setState(() {
          _selectedCategory = match;
          _currentPage = 1;
          _hasMore = true;
          _items = [];
        });
        _loadCatalog(match.id);
      }
    } catch (_) {}
  }

  String _categoryPrefKey(String? pluginId) =>
      pluginId != null && pluginId.isNotEmpty
          ? 'fensy_selected_category_id_$pluginId'
          : 'fensy_selected_category_id';

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    final hydrated = _tryHydrateFromPrewarmedCache();
    if (!hydrated) {
      _loadCategories();
    } else {
      unawaited(_applySavedCategoryIfNonFeed());
    }
    _mihomoSubscription =
        MihomoController.instance.statusStream.listen((status) {
      if (status == MihomoStatus.running && mounted && _categories.isEmpty) {
        AppLogger.info(
          'Library',
          'FenzyCoreService is now running; auto-refreshing categories.',
        );
        _loadCategories();
      }
    });
    // Plugin switch must re-source categories, feed, and the mounted index.
    _activeSourceSub = ref.listenManual(activeSourceProvider, (previous, next) {
      if (previous?.manifest.id == next?.manifest.id) return;
      AppLogger.info(
        'Library',
        'Active plugin switched to ${next?.manifest.name ?? "none"}; reloading.',
      );
      if (!mounted) return;
      _loadGeneration++;
      setState(() {
        _categories = [];
        _selectedCategory = null;
        _items = [];
        _currentPage = 1;
        _loadingCategories = true;
        _loadingCatalog = false;
        _hasMore = true;
        _error = null;
      });
      _loadCategories();
    });
    _enabledPluginsSub = ref.listenManual(modePluginIdsProvider, (previous, next) {
      if (setEquals(previous, next)) return;
      if (!mounted) return;
      _loadGeneration++;
      setState(() {
        _categories = [];
        _selectedCategory = null;
        _items = [];
        _currentPage = 1;
        _loadingCategories = true;
        _loadingCatalog = false;
        _hasMore = true;
        _error = null;
      });
      _loadCategories();
    });
    _appModeSub = ref.listenManual<AppContentMode>(appModeProvider, (previous, next) {
      if (previous == next || !mounted) return;
      AppLogger.info('Library', 'App mode switched to ${next.shortLabel}; reloading.');
      _loadGeneration++;
      setState(() {
        _categories = [];
        _selectedCategory = null;
        _items = [];
        _currentPage = 1;
        _loadingCategories = true;
        _loadingCatalog = false;
        _hasMore = true;
        _error = null;
      });
      _loadCategories();
    });
    _localIndexSub = ref.listenManual(localIndexServiceProvider, (previous, next) {
      final nowMounted = next.mountedPluginIds.toSet();
      final revChanged = next.mountRevision != _lastMountRevision;
      final setChanged = !setEquals(_lastMountedIds, nowMounted);
      if (!revChanged && !setChanged) return;
      _lastMountRevision = next.mountRevision;
      _lastMountedIds = nowMounted;
      if (!mounted || nowMounted.isEmpty || _isLiveTvMode) return;
      AppLogger.info(
        'Library',
        'Mounted databases updated (rev=$_lastMountRevision, ${nowMounted.join(', ')}); refreshing catalog.',
      );
      _loadCategories(silent: _items.isNotEmpty);
    });
    _historyFeedSub = ref.listenManual(watchHistoryProvider, (_, __) {
      _scheduleReactiveFeedRebuild();
    });
    _favoritesFeedSub = ref.listenManual(favoritesProvider, (_, __) {
      _scheduleReactiveFeedRebuild();
    });
    _playbackIdleSub = ref.listenManual<bool>(
      playbackProvider.select((s) => s.isPlaying),
      (prev, next) {
        if (prev == true && next == false && _pendingFeedRebuild && mounted) {
          _pendingFeedRebuild = false;
          _scheduleReactiveFeedRebuild();
        }
      },
    );
  }

  @override
  void dispose() {
    _feedRefreshDebounce?.cancel();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _mihomoSubscription?.cancel();
    _activeSourceSub?.close();
    _enabledPluginsSub?.close();
    _appModeSub?.close();
    _localIndexSub?.close();
    _historyFeedSub?.close();
    _favoritesFeedSub?.close();
    _playbackIdleSub?.close();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients ||
        _loadingCatalog ||
        _loadingMore ||
        !_hasMore) {
      return;
    }
    final threshold = _scrollController.position.maxScrollExtent - 400;
    if (_scrollController.position.pixels >= threshold) {
      _loadNextPage();
    }
  }

  void _selectCategory(CategoryItem cat) async {
    if (_selectedCategory?.id != cat.id) {
      _loadGeneration++;
      final pluginId = ref.read(activeSourceProvider)?.manifest.id;
      setState(() {
        _selectedCategory = cat;
        _currentPage = 1;
        _hasMore = true;
        _loadingMore = false;
        _items = [];
      });
      _loadCatalog(cat.id);
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_categoryPrefKey(pluginId), cat.id);
      } catch (_) {}
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          0.0,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOutCubic,
        );
      }
    }
  }

  static const feedCategory = CategoryItem(
    id: 'feed_for_you',
    name: 'Feed',
  );

  Future<void> _ensureEnabledDatabasesMounted(
    LocalIndexService localIndex,
  ) async {
    final sourcesToMount = _activeModeSources();
    if (sourcesToMount.isEmpty) return;
    final dbSources =
        sourcesToMount.where((s) => s.manifest.database != null).toList();
    if (dbSources.isEmpty) {
      if (localIndex.isReady) {
        await localIndex.disposeDb();
      }
      return;
    }
    for (var i = 0; i < dbSources.length; i++) {
      final s = dbSources[i];
      await localIndex.ensureMountedForPlugin(
        filename: s.manifest.database?.filename,
        pluginId: s.manifest.id,
        preserveOtherPlugins: i > 0,
      );
    }
  }

  Future<void> _refreshHome() async {
    AppLogger.info('Library', 'Manual Home refresh triggered.');
    if (!AppPaths.isTestEnvironment) {
      unawaited(ref.read(remoteConfigSyncProvider.notifier).syncNow(force: true));
    }
    await _loadCategories(forceFeedRefresh: true);
  }

  Future<void> _loadCategories({
    bool forceFeedRefresh = false,
    bool silent = false,
  }) async {
    final sw = Stopwatch()..start();
    final gen = ++_loadGeneration;
    final activeIdAtStart = ref.read(activeSourceProvider)?.manifest.id;
    final isLiveMode = _isLiveTvMode;
    if (!silent && _categories.isEmpty) {
      setState(() {
        _loadingCategories = true;
        _error = null;
      });
    }

    List<CategoryItem> categories = [];

    // 1. Try local offline SQLite index first (ensure sync state is initialized
    //    and mount all active-mode plugins' DBs before falling back to network).
    final checkSources = _activeModeSources();
    final anyDeclaresDb =
        checkSources.any((s) => s.manifest.database != null);
    final allowLocalIndex = checkSources.isEmpty || anyDeclaresDb;

    try {
      if (!AppPaths.isTestEnvironment && anyDeclaresDb) {
        await ref.read(pluginSyncProvider.notifier).ensureInitialized();
        if (!mounted || gen != _loadGeneration) return;
      }

      final localIndex = ref.read(localIndexServiceProvider);
      if (!localIndex.isReady && anyDeclaresDb) {
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || gen != _loadGeneration) return;
      }
      await _ensureEnabledDatabasesMounted(localIndex);
      if (!mounted || gen != _loadGeneration) return;
      _lastMountedIds = localIndex.mountedPluginIds.toSet();
      _lastMountRevision = localIndex.mountRevision;
      if (allowLocalIndex && localIndex.isReady) {
        final modeIds = _activeModePluginIds();
        var universalCats =
            await localIndex.getUniversalCategories(pluginIds: modeIds);
        if (!mounted || gen != _loadGeneration) return;
        if (universalCats.isNotEmpty) {
          categories = universalCats;
          AppLogger.info(
            'Library',
            'Loaded ${categories.length} OFFLINE_DB categories across ${localIndex.mountedPluginIds} in ${sw.elapsedMilliseconds}ms',
          );
        }
      } else if (anyDeclaresDb && !AppPaths.isTestEnvironment) {
        AppLogger.info(
          'Library',
          'Offline DB declared but not mounted yet; scheduling background download.',
        );
        ref
            .read(pluginSyncProvider.notifier)
            .scheduleBackgroundSync(onlyMissing: true);
      } else if (anyDeclaresDb) {
        AppLogger.warn(
          'Library',
          'Offline DB not ready on Home load (mounted=${localIndex.mountedPluginIds}); checking network fallback.',
        );
      }
    } catch (e) {
      AppLogger.warn('Library', 'Offline getCategories error, falling back to network: $e');
    }
    if (!mounted || gen != _loadGeneration) return;

    // 2. Fall back to network if local index has no categories
    if (categories.isEmpty) {
      final source = ref.read(activeSourceProvider) ?? checkSources.firstOrNull;
      if (source == null) {
        AppLogger.warn(
          'Library',
          'No active ${isLiveMode ? 'LIVETV' : 'MOVIE'} plugin configured.',
        );
        if (mounted && gen == _loadGeneration) {
          setState(() {
            _loadingCategories = false;
            _error = isLiveMode
                ? 'No Live TV plugin is active. Check plugins or switch back to MOVIE mode in Settings.'
                : 'No active source configured.';
          });
        }
        return;
      }

      AppLogger.info('Library', 'Loading categories from network: ${source.manifest.name}');
      try {
        categories = await source.getCategories();
        if (!mounted || gen != _loadGeneration) return;
        AppLogger.info('Library', 'Successfully fetched ${categories.length} categories from ${source.manifest.name}');
      } catch (e, st) {
        AppLogger.error('Library', 'Failed to load categories from network: $e', e, st);
      }
      if (!mounted || gen != _loadGeneration) return;
    }

    if (mounted && gen == _loadGeneration) {
      final allCategories = isLiveMode
          ? (categories.isNotEmpty
              ? categories
              : const [CategoryItem(id: 'all', name: 'All Channels')])
          : (categories.any((c) => c.id == feedCategory.id)
              ? categories
              : [feedCategory, ...categories]);
      String? savedCatId;
      try {
        final prefs = await SharedPreferences.getInstance();
        if (!mounted || gen != _loadGeneration) return;
        savedCatId = prefs.getString(_categoryPrefKey(activeIdAtStart));
      } catch (_) {}

      if (!mounted || gen != _loadGeneration) return;

      final fallbackCat = isLiveMode ? allCategories.first : feedCategory;
      final initialCat = allCategories.firstWhere(
        (c) => c.id == savedCatId,
        orElse: () => fallbackCat,
      );

      setState(() {
        _categories = allCategories;
        _loadingCategories = false;
        _selectedCategory = initialCat;
      });

      if (_selectedCategory != null) {
        if (silent && _selectedCategory!.id == 'feed_for_you') {
          unawaited(_loadPersonalizedFeed(
            silent: true,
            forceRefresh: forceFeedRefresh,
          ));
        } else {
          _loadCatalog(
            _selectedCategory!.id,
            forceRefresh: forceFeedRefresh,
          );
        }
      }
    }
  }

  Future<void> _loadPersonalizedFeed({
    bool silent = false,
    bool forceRefresh = false,
  }) async {
    final gen = _loadGeneration;
    if (!silent && _items.isEmpty) {
      setState(() {
        _loadingCatalog = true;
        _error = null;
        _currentPage = 1;
        _hasMore = false;
      });
    }

    try {
      final sw = Stopwatch()..start();
      final localIndex = ref.read(localIndexServiceProvider);
      final feedSources = _activeModeSources();
      final allowLocalIndex = feedSources.isEmpty ||
          feedSources.any((s) => s.manifest.database != null);
      if (!localIndex.isReady &&
          feedSources.any((s) => s.manifest.database != null)) {
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || gen != _loadGeneration) return;
      }
      await _ensureEnabledDatabasesMounted(localIndex);
      if (!mounted || gen != _loadGeneration) return;

      if (allowLocalIndex && localIndex.isReady) {
        final enabledIds = _activeModePluginIds();
        final history = ref
            .read(watchHistoryProvider)
            .where(
              (h) =>
                  enabledIds.isEmpty ||
                  h.pluginId == null ||
                  enabledIds.contains(h.pluginId),
            )
            .toList();
        final favorites = ref
            .read(favoritesProvider)
            .where(
              (f) =>
                  enabledIds.isEmpty ||
                  f.pluginId == null ||
                  enabledIds.contains(f.pluginId),
            )
            .map((f) => f.id)
            .toList();

        final feedItems = await localIndex.getPersonalizedFeed(
          history: history,
          favoriteIds: favorites,
          pluginIds: enabledIds,
          page: 1,
          limit: LocalIndexService.homeFeedPage1Limit,
          forceRefresh: forceRefresh,
        );
        if (!mounted || gen != _loadGeneration) return;

        _lastFeedSignature = _computeFeedSignature();
        sw.stop();

        if (mounted && gen == _loadGeneration) {
          setState(() {
            _items = feedItems;
            _loadingCatalog = false;
            _currentPage = 1;
            _hasMore = feedItems.isNotEmpty;
          });
          unawaited(
            FeedImpressionTracker.instance
                .recordImpressions(feedItems.take(15).map((e) => e.id)),
          );
          AppLogger.info('Library',
              'Home feed synthesized ${feedItems.length} items from OFFLINE_DB (${localIndex.mountedPluginIds}) in ${sw.elapsedMilliseconds}ms');
        }
        return;
      }

      // No offline DB (direct-API plugin): render the active
      // source's catalog instead of the ML feed.
      final source = ref.read(activeSourceProvider);
      if (source != null) {
        // Prefer a non-Feed category the user already has; else use whatever
        // categories loaded (categories failing is handled upstream with its
        // own error UI).
        final fallbackCat = _categories.length > 1
            ? _categories[1]
            : _categories.firstOrNull;
        if (fallbackCat != null && fallbackCat.id != 'feed_for_you') {
          final fallbackItems =
              await source.getCatalog(categoryId: fallbackCat.id, page: 1);
          if (!mounted || gen != _loadGeneration) return;
          setState(() {
            _selectedCategory = fallbackCat;
            _items = fallbackItems;
            _loadingCatalog = false;
            _hasMore = fallbackItems.isNotEmpty;
          });
        } else if (mounted && gen == _loadGeneration) {
          setState(() {
            _loadingCatalog = false;
            _error = null;
            _items = const [];
          });
        }
      } else {
        if (mounted && gen == _loadGeneration) {
          setState(() {
            _loadingCatalog = false;
            _error = 'No active source configured.';
          });
        }
      }
    } catch (e, st) {
      AppLogger.error('Library', 'Failed to load personalized feed: $e', e, st);
      if (mounted && gen == _loadGeneration) {
        setState(() {
          _loadingCatalog = false;
          _error = 'Failed to load feed: $e';
        });
      }
    }
  }

  Future<void> _loadCatalog(String categoryId, {bool forceRefresh = false}) async {
    final gen = _loadGeneration;
    if (categoryId == 'feed_for_you') {
      await _loadPersonalizedFeed(forceRefresh: forceRefresh);
      return;
    }

    final universalCat = UniversalCategory.fromId(categoryId);
    if (universalCat != null) {
      AppLogger.info('Library', 'Loading catalog items for universal category: ${universalCat.label}');
      setState(() {
        _loadingCatalog = true;
        _error = null;
        _currentPage = 1;
        _hasMore = true;
      });

      try {
        final localIndex = ref.read(localIndexServiceProvider);
        final enabledIds = _activeModePluginIds();
        if (localIndex.isReady) {
          final items = await localIndex.getCatalogByUniversalCategory(
            universalCat,
            pluginIds: enabledIds,
            page: 1,
            limit: 20,
          );
          if (!mounted || gen != _loadGeneration) return;
          setState(() {
            _items = items;
            _loadingCatalog = false;
            _hasMore = items.length >= 20;
          });
          return;
        }
      } catch (e) {
        AppLogger.warn('Library', 'Universal category error: $e');
      }
    }

    AppLogger.info('Library', 'Loading catalog items for category: $categoryId');
    setState(() {
      _loadingCatalog = true;
      _error = null;
      _currentPage = 1;
      _hasMore = true;
    });

    // 1. Try local offline SQLite index when active mode uses an offline DB
    final catalogSources = _activeModeSources();
    final allowLocalIndex = catalogSources.isEmpty ||
        catalogSources.any((s) => s.manifest.database != null);
    if (allowLocalIndex) {
      try {
        final localIndex = ref.read(localIndexServiceProvider);
        await _ensureEnabledDatabasesMounted(localIndex);
        if (!mounted || gen != _loadGeneration) return;
        if (localIndex.isReady) {
          final localItems = await localIndex.getCatalogByCategory(categoryId, page: 1);
          if (!mounted || gen != _loadGeneration) return;
          if (localItems.isNotEmpty) {
            AppLogger.info('Library', 'Loaded ${localItems.length} items from offline SQLite index for $categoryId');
            setState(() {
              _items = localItems;
              _loadingCatalog = false;
              _hasMore = localItems.length >= 20;
            });
            return;
          }
        }
      } catch (e) {
        AppLogger.warn('Library', 'Offline getCatalogByCategory error, falling back to network: $e');
      }
      if (!mounted || gen != _loadGeneration) return;
    }

    // 2. Fall back to network (or direct live HTML/REST plugin)
    final source =
        ref.read(activeSourceProvider) ?? _activeModeSources().firstOrNull;
    if (source == null) {
      if (mounted && gen == _loadGeneration) {
        setState(() {
          _loadingCatalog = false;
          _error = 'No active source selected and offline index unavailable.';
        });
      }
      return;
    }

    try {
      final items = await source.getCatalog(categoryId: categoryId, page: 1);
      if (!mounted || gen != _loadGeneration) return;
      AppLogger.info('Library', 'Loaded ${items.length} items from network for category: $categoryId');
      setState(() {
        _items = items;
        _loadingCatalog = false;
        _hasMore = !_isLiveTvMode && !source.manifest.isLiveTv && items.isNotEmpty;
      });
    } catch (e, st) {
      AppLogger.error('Library', 'Failed to load catalog for category $categoryId: $e', e, st);
      if (mounted && gen == _loadGeneration) {
        setState(() {
          _loadingCatalog = false;
          _error = 'Failed to load catalog: $e';
        });
      }
    }
  }

  Future<void> _loadNextPage() async {
    if (_selectedCategory == null ||
        _loadingCatalog ||
        _loadingMore ||
        !_hasMore) {
      return;
    }

    final gen = _loadGeneration;
    final categoryId = _selectedCategory!.id;
    final nextPage = _currentPage + 1;

    // A. Infinite Personalized Feed ('feed_for_you')
    if (categoryId == 'feed_for_you') {
      setState(() => _loadingMore = true);
      try {
        final localIndex = ref.read(localIndexServiceProvider);
        await _ensureEnabledDatabasesMounted(localIndex);
        if (!mounted || gen != _loadGeneration) return;

        if (localIndex.isReady) {
          final enabledIds = _activeModePluginIds();
          final history = ref
              .read(watchHistoryProvider)
              .where(
                (h) =>
                    enabledIds.isEmpty ||
                    h.pluginId == null ||
                    enabledIds.contains(h.pluginId),
              )
              .toList();
          final favorites = ref
              .read(favoritesProvider)
              .where(
                (f) =>
                    enabledIds.isEmpty ||
                    f.pluginId == null ||
                    enabledIds.contains(f.pluginId),
              )
              .map((f) => f.id)
              .toList();

          final existingIds = _items.map((i) => i.id).toSet();
          final nextFeedItems = await localIndex.getPersonalizedFeed(
            history: history,
            favoriteIds: favorites,
            pluginIds: enabledIds,
            page: nextPage,
            limit: 30,
            excludeIds: existingIds,
          );
          if (!mounted || gen != _loadGeneration) return;

          setState(() {
            _loadingMore = false;
            _currentPage = nextPage;
            final uniqueNewItems =
                nextFeedItems.where((i) => !existingIds.contains(i.id)).toList();
            if (uniqueNewItems.isEmpty) {
              _hasMore = false;
            } else {
              _items.addAll(uniqueNewItems);
              _hasMore = true; // Infinite feed continues fetching next pages
            }
          });
          return;
        }
      } catch (e) {
        AppLogger.warn('Library', 'Personalized feed next page error: $e');
      }
      if (mounted && gen == _loadGeneration) {
        setState(() => _loadingMore = false);
      }
      return;
    }

    setState(() => _loadingMore = true);

    final universalCat = UniversalCategory.fromId(categoryId);
    if (universalCat != null) {
      try {
        final localIndex = ref.read(localIndexServiceProvider);
        final enabledIds = _activeModePluginIds();
        if (localIndex.isReady) {
          final localItems = await localIndex.getCatalogByUniversalCategory(
            universalCat,
            pluginIds: enabledIds,
            page: nextPage,
            limit: 20,
          );
          if (!mounted || gen != _loadGeneration) return;
          setState(() {
            _loadingMore = false;
            _currentPage = nextPage;
            final existingIds = _items.map((i) => i.id).toSet();
            final uniqueNewItems =
                localItems.where((i) => !existingIds.contains(i.id)).toList();
            if (uniqueNewItems.isEmpty) {
              _hasMore = false;
            } else {
              _items.addAll(uniqueNewItems);
              _hasMore = localItems.length >= 20;
            }
          });
          return;
        }
      } catch (e) {
        AppLogger.warn('Library', 'Universal category next page error: $e');
      }
      if (mounted && gen == _loadGeneration) {
        setState(() => _loadingMore = false);
      }
      return;
    }

    // 1. Try local offline SQLite index when active mode uses an offline DB
    final catalogSources = _activeModeSources();
    final allowLocalIndex = catalogSources.isEmpty ||
        catalogSources.any((s) => s.manifest.database != null);
    if (allowLocalIndex) {
      try {
        final localIndex = ref.read(localIndexServiceProvider);
        await _ensureEnabledDatabasesMounted(localIndex);
        if (!mounted || gen != _loadGeneration) return;
        if (localIndex.isReady) {
          final localItems = await localIndex.getCatalogByCategory(
            categoryId,
            page: nextPage,
          );
          if (!mounted || gen != _loadGeneration) return;
          setState(() {
            _loadingMore = false;
            _currentPage = nextPage;
            if (localItems.isEmpty) {
              _hasMore = false;
            } else {
              final existingIds = _items.map((i) => i.id).toSet();
              final uniqueNewItems =
                  localItems.where((i) => !existingIds.contains(i.id)).toList();
              if (uniqueNewItems.isEmpty) {
                _hasMore = false;
              } else {
                _items.addAll(uniqueNewItems);
                _hasMore = localItems.length >= 20;
              }
            }
          });
          return;
        }
      } catch (e) {
        AppLogger.warn('Library', 'Offline getCatalogByCategory next page error: $e');
      }
      if (!mounted || gen != _loadGeneration) return;
    }

    // 2. Fall back to network
    final source =
        ref.read(activeSourceProvider) ?? _activeModeSources().firstOrNull;
    if (source == null) {
      if (mounted && gen == _loadGeneration) setState(() => _loadingMore = false);
      return;
    }

    try {
      final moreItems = await source.getCatalog(
        categoryId: categoryId,
        page: nextPage,
      );
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _loadingMore = false;
        _currentPage = nextPage;
        if (moreItems.isEmpty) {
          _hasMore = false;
        } else {
          final existingIds = _items.map((i) => i.id).toSet();
          final uniqueNewItems =
              moreItems.where((i) => !existingIds.contains(i.id)).toList();
          if (uniqueNewItems.isEmpty) {
            _hasMore = false;
          } else {
            _items.addAll(uniqueNewItems);
          }
        }
      });
    } catch (e) {
      AppLogger.warn('Library', 'Failed to load catalog page $nextPage: $e');
      if (mounted && gen == _loadGeneration) {
        setState(() => _loadingMore = false);
      }
    }
  }

  void _showCategoriesSheet(
      BuildContext context, ColorScheme colorScheme) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        final maxHeight = MediaQuery.sizeOf(ctx).height * 0.75;
        return LiquidGlassSheetContainer(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                child: Text('Categories',
                    style: AppTextStyle.headline.of(context, emphasized: true)),
              ),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _categories.length,
                  itemBuilder: (context, index) {
                    final cat = _categories[index];
                    final isSelected = cat.id == _selectedCategory?.id;
                    final isFeed = cat.id == 'feed_for_you';
                    return ListTile(
                      leading: isFeed
                          ? GlyphIcon(
                              AppGlyphs.sparkle,
                              size: 18,
                              color: isSelected
                                  ? colorScheme.primary
                                  : colorScheme.onSurfaceVariant,
                            )
                          : null,
                      title: Text(
                        cat.name,
                        style: TextStyle(
                          fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                          color: isSelected ? colorScheme.primary : colorScheme.onSurface,
                        ),
                      ),
                      trailing: isSelected
                          ? Icon(Icons.check, color: colorScheme.primary)
                          : null,
                      onTap: () {
                        Navigator.of(context).pop();
                        _selectCategory(cat);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _openItem(MediaItem item) {
    unawaited(FeedImpressionTracker.instance.clearForItem(item.id));
    if (_selectedCategory?.id == 'feed_for_you') {
      final yearInt = int.tryParse(item.year ?? '') ?? DateTime.now().year - 5;
      final ageYears = (DateTime.now().year - yearInt).clamp(0, 20);
      final recencyFeat = ageYears <= 2 ? 0.9 : (ageYears <= 6 ? 0.6 : 0.3);
      final ratingFeat = ((item.rating ?? 6.0) / 10.0).clamp(0.0, 1.0);
      unawaited(
        FeedBanditWeights.instance.recordInteraction(
          vectorFeat: 0.75,
          ratingFeat: ratingFeat,
          recencyFeat: recencyFeat,
          franchiseFeat: 0.3,
          reward: 0.6,
        ),
      );
    }
    WatchView.push(context, item);
  }

  _HomeLayoutMetrics _layoutMetrics(double width) {
    final isDesktop = width >= 720;
    final hPad = isDesktop ? 28.0 : 16.0;
    final spacing = isDesktop ? 16.0 : 14.0;
    final columns = width >= 2800
        ? 11
        : width >= 2200
            ? 9
            : width >= 1700
                ? 8
                : width >= 1300
                    ? 7
                    : width >= 1000
                        ? 6
                        : width >= 720
                            ? 4
                            : (width > 500 ? 3 : 2);
    final usableWidth = math.max(120.0, width - (hPad * 2));
    final cardWidth =
        ((usableWidth - (spacing * (columns - 1))) / columns).clamp(110.0, 340.0);
    return _HomeLayoutMetrics(
      isDesktop: isDesktop,
      horizontalPadding: hPad,
      spacing: spacing,
      columns: columns,
      cardWidth: cardWidth,
    );
  }

  SliverGridDelegate _buildGridDelegate(
    _HomeLayoutMetrics metrics, {
    double aspectRatio = 2 / 3,
  }) {
    return SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: metrics.columns,
      childAspectRatio: aspectRatio,
      crossAxisSpacing: metrics.spacing,
      mainAxisSpacing: metrics.spacing,
    );
  }

  Widget _buildMediaGrid(
    BuildContext context,
    bool hasContinueWatching,
    ColorScheme colorScheme,
    bool isLiveTvMode,
    bool isHomeLoading,
  ) {
    final showHeroContent =
        !isLiveTvMode && !isHomeLoading && _items.isNotEmpty;
    final showHeroSkeleton =
        !isLiveTvMode && isHomeLoading && _items.isEmpty && _error == null;
    final heroCount = !showHeroContent
        ? 0
        : (_items.length >= 16
            ? 5
            : (_items.length >= 10 ? 3 : (_items.isNotEmpty ? 1 : 0)));
    final heroItems = showHeroContent
        ? _items.take(heroCount).toList()
        : const <MediaItem>[];
    final remaining = _items.length > heroItems.length
        ? _items.sublist(heroItems.length)
        : const <MediaItem>[];

    return RefreshIndicator(
      onRefresh: _refreshHome,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final metrics = _layoutMetrics(constraints.maxWidth);
          final isDesktop = metrics.isDesktop;
          final hPad = metrics.horizontalPadding;
          final cardWidth = metrics.cardWidth;
          final posterHeight = cardWidth * 1.5;

          final useCuratedRails = !isLiveTvMode && remaining.length >= 6;
          final desktopRailTarget = math.max(14, metrics.columns + 4);
          final popularCount =
              isDesktop && remaining.length >= 24 ? desktopRailTarget : 7;
          final popularItems = useCuratedRails
              ? remaining.take(popularCount).toList()
              : const <MediaItem>[];
          final afterPopular = remaining.length - popularItems.length;
          final suggestedCount =
              isDesktop && remaining.length >= 34 ? desktopRailTarget : 8;
          final suggestedItems = useCuratedRails && afterPopular >= 4
              ? remaining
                  .skip(popularItems.length)
                  .take(suggestedCount)
                  .toList()
              : const <MediaItem>[];
          final gridItems = useCuratedRails
              ? remaining
                  .skip(popularItems.length + suggestedItems.length)
                  .toList()
              : remaining;
          final cardAspect = isLiveTvMode ? 1.0 : 2 / 3;
          final gridDelegate =
              _buildGridDelegate(metrics, aspectRatio: cardAspect);

          return CustomScrollView(
            controller: _scrollController,
            cacheExtent: 900,
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              // Locked Hero Slot (Movies/Series mode): renders exact-height
              // skeleton during load so content below never jumps vertically.
              if (showHeroContent || showHeroSkeleton) ...[
                SliverToBoxAdapter(
                  child: showHeroContent
                      ? HomeHeroBanner(
                          key: const ValueKey('home_hero_banner'),
                          items: heroItems,
                          topSafePadding: context.contentTopPadding,
                          horizontalGutter: hPad,
                          onPlay: _openItem,
                        )
                      : HomeHeroBannerSkeleton(
                          key: const ValueKey('home_hero_skeleton'),
                          topSafePadding: context.contentTopPadding,
                          horizontalGutter: hPad,
                        ),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 10)),
              ],

              // Quick 1-tap Category Chips Bar (with matching height skeleton)
              if (_categories.length > 1)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.only(bottom: isDesktop ? 16 : 12),
                    child: SizedBox(
                      height: isDesktop ? 40 : 36,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: EdgeInsets.symmetric(horizontal: hPad),
                        itemCount: _categories.length,
                        separatorBuilder: (_, __) =>
                            SizedBox(width: isDesktop ? 10 : 8),
                        itemBuilder: (context, index) {
                          final cat = _categories[index];
                          final selected = cat.id == _selectedCategory?.id;
                          return InkWell(
                            customBorder: AppShape.full,
                            onTap: () => _selectCategory(cat),
                            child: AnimatedContainer(
                              duration: context.motionDuration(kMotionFast),
                              curve: kEaseOutStrong,
                              padding: EdgeInsets.symmetric(
                                horizontal: isDesktop ? 16 : 14,
                                vertical: isDesktop ? 8 : 7,
                              ),
                              decoration: ShapeDecoration(
                                shape: AppShape.full,
                                color: selected
                                    ? colorScheme.primary
                                    : SurfaceLevel.card.colorOf(colorScheme),
                              ),
                              child: Center(
                                child: Text(
                                  cat.name,
                                  style: (isDesktop
                                          ? AppTextStyle.footnote
                                          : AppTextStyle.caption1)
                                      .of(context, emphasized: selected)
                                      .copyWith(
                                        color: selected
                                            ? colorScheme.onPrimary
                                            : colorScheme.onSurfaceVariant,
                                      ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                )
              else if (!isLiveTvMode && isHomeLoading)
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.only(bottom: isDesktop ? 16 : 12),
                    child: SizedBox(
                      height: isDesktop ? 40 : 36,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        physics: const NeverScrollableScrollPhysics(),
                        padding: EdgeInsets.symmetric(horizontal: hPad),
                        itemCount: 5,
                        separatorBuilder: (_, __) =>
                            SizedBox(width: isDesktop ? 10 : 8),
                        itemBuilder: (context, index) {
                          const widths = [64.0, 88.0, 102.0, 74.0, 82.0];
                          return Container(
                            width: widths[index],
                            decoration: ShapeDecoration(
                              shape: AppShape.full,
                              color: SurfaceLevel.card.colorOf(colorScheme),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),

              // Continue Watching section (Movies/Series mode only)
              if (!isLiveTvMode && hasContinueWatching)
                _ContinueWatchingSliverSection(
                  horizontalPadding: hPad,
                  isDesktop: isDesktop,
                  cardWidth: isDesktop ? cardWidth : 130.0,
                ),

              if (isHomeLoading) ...[
                if (!isLiveTvMode)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              isDesktop ? hPad : 20,
                              6,
                              isDesktop ? hPad : 20,
                              12,
                            ),
                            child: Container(
                              width: 96,
                              height: 18,
                              decoration: ShapeDecoration(
                                shape: AppShape.full,
                                color: SurfaceLevel.card.colorOf(colorScheme),
                              ),
                            ),
                          ),
                          SizedBox(
                            height: isDesktop ? posterHeight + 12 : 238,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              physics: const NeverScrollableScrollPhysics(),
                              padding: EdgeInsets.symmetric(
                                horizontal: isDesktop ? hPad : 20,
                              ),
                              itemCount: isDesktop ? metrics.columns : 4,
                              separatorBuilder: (_, __) =>
                                  SizedBox(width: isDesktop ? metrics.spacing : 12),
                              itemBuilder: (_, __) => SizedBox(
                                width: isDesktop ? cardWidth : 136,
                                child: const SkeletonMediaCard(),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                SliverPadding(
                  padding: EdgeInsets.only(
                    left: hPad,
                    right: hPad,
                    bottom: 16 + context.bottomInset,
                  ),
                  sliver: SliverGrid(
                    gridDelegate: gridDelegate,
                    delegate: SliverChildBuilderDelegate(
                      (context, index) => const SkeletonMediaCard(),
                      childCount: metrics.columns * 2,
                    ),
                  ),
                ),
              ]
              else if (_items.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _error ?? 'Nothing here',
                            textAlign: TextAlign.center,
                            style: AppTextStyle.subheadline.of(context),
                          ),
                          const SizedBox(height: 16),
                          FilledButton.icon(
                            onPressed: _loadCategories,
                            icon: const Icon(Icons.refresh),
                            label: const Text('Retry'),
                            style: FilledButton.styleFrom(shape: AppShape.full),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              else ...[
                if (popularItems.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 18),
                      child: HomePopularCarousel(
                        key: const ValueKey('home_popular_carousel'),
                        title: 'Popular',
                        items: popularItems,
                        desktopHorizontalPadding: hPad,
                        desktopCardWidth: cardWidth,
                        onTap: _openItem,
                      ),
                    ),
                  ),

                if (suggestedItems.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              isDesktop ? hPad : 20,
                              2,
                              isDesktop ? hPad : 20,
                              12,
                            ),
                            child: Text(
                              'For You',
                              style: AppTextStyle.title3
                                  .of(context, emphasized: true),
                            ),
                          ),
                          if (isDesktop)
                            DesktopHorizontalRail(
                              height: posterHeight + 12,
                              itemCount: suggestedItems.length,
                              horizontalPadding: hPad,
                              itemSpacing: metrics.spacing,
                              itemBuilder: (context, index) {
                                final item = suggestedItems[index];
                                return Padding(
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 6),
                                  child: SizedBox(
                                    key: ValueKey('s_${item.pluginId ?? ''}_${item.id}'),
                                    width: cardWidth,
                                    child: MediaCard(
                                      item: item,
                                      onTap: () => _openItem(item),
                                    ),
                                  ),
                                );
                              },
                            )
                          else
                            SizedBox(
                              height: 238,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 20),
                                itemCount: suggestedItems.length,
                                separatorBuilder: (_, __) =>
                                    const SizedBox(width: 12),
                                itemBuilder: (context, index) {
                                  final item = suggestedItems[index];
                                  return SizedBox(
                                    key: ValueKey('s_${item.pluginId ?? ''}_${item.id}'),
                                    width: 136,
                                    child: MediaCard(
                                      item: item,
                                      onTap: () => _openItem(item),
                                    ),
                                  );
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),

                if (gridItems.isNotEmpty) ...[
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(
                        isDesktop ? hPad : 20,
                        4,
                        isDesktop ? hPad : 20,
                        12,
                      ),
                      child: Row(
                        children: [
                          if (isLiveTvMode)
                            Icon(
                              Icons.live_tv_rounded,
                              size: 16,
                              color: colorScheme.primary,
                            )
                          else
                            GlyphIcon(
                              AppGlyphs.sparkle,
                              size: 15,
                              color: colorScheme.primary,
                            ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              isLiveTvMode
                                  ? (_selectedCategory?.name ?? 'All Channels')
                                  : (useCuratedRails
                                      ? 'All'
                                      : (_selectedCategory?.id == 'feed_for_you'
                                          ? 'Top Picks'
                                          : (_selectedCategory?.name ?? 'Catalog'))),
                              style: AppTextStyle.title3
                                  .of(context, emphasized: true),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (isLiveTvMode)
                            Text(
                              '${gridItems.length} channels',
                              style: AppTextStyle.caption1.of(context).copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                    fontFamily: 'JetBrainsMono',
                                  ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  SliverPadding(
                    padding: EdgeInsets.only(
                      left: hPad,
                      right: hPad,
                      bottom: _loadingMore ? 8 : 20 + context.bottomInset,
                    ),
                    sliver: SliverGrid(
                      gridDelegate: gridDelegate,
                      delegate: SliverChildBuilderDelegate(
                        (context, index) {
                          final item = gridItems[index];
                          return MediaCard(
                            key: ValueKey('g_${item.pluginId ?? ''}_${item.id}'),
                            item: item,
                            aspectRatio: cardAspect,
                            onTap: () => _openItem(item),
                          );
                        },
                        childCount: gridItems.length,
                      ),
                    ),
                  ),
                ] else if (!_loadingMore)
                  SliverToBoxAdapter(
                    child: SizedBox(height: 24 + context.bottomInset),
                  ),
                if (_loadingMore)
                  SliverPadding(
                    padding: EdgeInsets.only(
                      left: hPad,
                      right: hPad,
                      top: 14,
                      bottom: 24 + context.bottomInset,
                    ),
                    sliver: SliverGrid(
                      gridDelegate: gridDelegate,
                      delegate: SliverChildBuilderDelegate(
                        (context, index) => const SkeletonMediaCard(),
                        childCount: metrics.columns,
                      ),
                    ),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final colorScheme = Theme.of(context).colorScheme;
    final appMode = ref.watch(appModeProvider);
    final activeSource = ref.watch(activeSourceProvider);
    final isLiveTvMode =
        appMode == AppContentMode.liveTv || (activeSource?.manifest.isLiveTv == true);
    final hasContinueWatching = !isLiveTvMode &&
        ref.watch(
          continueWatchingProvider.select((list) => list.isNotEmpty),
        );
    final activeModeIds = _activeModePluginIds();
    final isInitialDbSyncing = ref.watch(
      pluginSyncProvider.select((map) => map.values.any(
            (s) =>
                !s.hasDatabase &&
                s.isSyncing &&
                (activeModeIds.isEmpty || activeModeIds.contains(s.pluginId)),
          )),
    );
    final isHomeLoading = _loadingCatalog ||
        _loadingCategories ||
        (_items.isEmpty && _error == null && isInitialDbSyncing);
    final showErrorOnly =
        _error != null && _categories.isEmpty && !hasContinueWatching;
    final showHeroContent =
        !isLiveTvMode && !isHomeLoading && !showErrorOnly && _items.isNotEmpty;
    final showHeroSkeleton = !isLiveTvMode &&
        isHomeLoading &&
        !showErrorOnly &&
        _items.isEmpty &&
        _error == null;
    final hasHeroSlot = showHeroContent || showHeroSkeleton;

    final bodyContent = showErrorOnly
        ? Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: _loadCategories,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ),
          )
        : _buildMediaGrid(
            context,
            hasContinueWatching,
            colorScheme,
            isLiveTvMode,
            isHomeLoading,
          );

    return CommonScaffold(
      titleWidget: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            isLiveTvMode ? 'Live TV' : 'Home',
            style: AppTextStyle.headline.of(context, emphasized: true),
          ),
          if (_selectedCategory != null && _categories.length <= 1) ...[
            const SizedBox(width: 8),
            Flexible(
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  customBorder: AppShape.full,
                  onTap: () => _showCategoriesSheet(context, colorScheme),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: ShapeDecoration(
                      shape: AppShape.full,
                      color: SurfaceLevel.card.colorOf(colorScheme),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            _selectedCategory!.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                                  color: colorScheme.primary,
                                ),
                          ),
                        ),
                        const SizedBox(width: 3),
                        Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 15,
                          color: colorScheme.primary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.search,
          tooltip: 'Search',
          onPressed: () => SearchDialog.show(context),
        ),
        if (_categories.isNotEmpty)
          IconButtonData(
            glyph: AppGlyphs.sidebar(0.0),
            tooltip: 'Categories',
            onPressed: () => _showCategoriesSheet(context, colorScheme),
          ),
        IconButtonData(
          glyph: AppGlyphs.refresh,
          tooltip: 'Refresh',
          onPressed: _refreshHome,
        ),
      ],
      body: hasHeroSlot
          ? bodyContent
          : Padding(
              padding: EdgeInsets.only(top: context.contentTopPadding),
              child: bodyContent,
            ),
    );
  }
}

class _HomeLayoutMetrics {
  const _HomeLayoutMetrics({
    required this.isDesktop,
    required this.horizontalPadding,
    required this.spacing,
    required this.columns,
    required this.cardWidth,
  });

  final bool isDesktop;
  final double horizontalPadding;
  final double spacing;
  final int columns;
  final double cardWidth;
}

class _ContinueWatchingSliverSection extends ConsumerWidget {
  const _ContinueWatchingSliverSection({
    required this.horizontalPadding,
    required this.isDesktop,
    required this.cardWidth,
  });

  final double horizontalPadding;
  final bool isDesktop;
  final double cardWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final continueWatching = ref.watch(continueWatchingProvider);
    if (continueWatching.isEmpty) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }

    final posterHeight = cardWidth * 1.5;

    return SliverToBoxAdapter(
      child: Padding(
        padding: EdgeInsets.only(bottom: isDesktop ? 18 : 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                0,
                horizontalPadding,
                10,
              ),
              child: Text(
                'Continue Watching',
                style: (isDesktop
                        ? AppTextStyle.title3
                        : AppTextStyle.headline)
                    .of(context, emphasized: true),
              ),
            ),
            if (isDesktop)
              DesktopHorizontalRail(
                height: posterHeight + 62,
                itemCount: continueWatching.length,
                horizontalPadding: horizontalPadding,
                itemSpacing: 16,
                itemBuilder: (context, index) {
                  final item = continueWatching[index];
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: _ContinueWatchingCard(
                      item: item,
                      cardWidth: cardWidth,
                    ),
                  );
                },
              )
            else
              SizedBox(
                height: 256,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
                  itemCount: continueWatching.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 12),
                  itemBuilder: (context, index) {
                    final item = continueWatching[index];
                    return _ContinueWatchingCard(
                      item: item,
                      cardWidth: cardWidth,
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ContinueWatchingCard extends ConsumerStatefulWidget {
  const _ContinueWatchingCard({
    required this.item,
    this.cardWidth = 130,
  });

  final WatchHistoryItem item;
  final double cardWidth;

  @override
  ConsumerState<_ContinueWatchingCard> createState() =>
      _ContinueWatchingCardState();
}

class _ContinueWatchingCardState extends ConsumerState<_ContinueWatchingCard> {
  bool _isHovered = false;
  bool _isFocused = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final item = widget.item;
    final isActive = _isHovered || _isFocused;

    return RepaintBoundary(
      child: Focus(
        onFocusChange: (focused) => setState(() => _isFocused = focused),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _isHovered = true),
          onExit: (_) => setState(() => _isHovered = false),
          child: AnimatedScale(
            scale: isActive ? 1.02 : 1.0,
            duration: context.motionDuration(kMotionFast),
            curve: kEaseOutStrong,
            child: InkWell(
              onTap: () {
                final mediaItem = MediaItem(
                  id: item.mediaId.isNotEmpty ? item.mediaId : item.id,
                  title: item.title,
                  type: item.mediaType,
                  posterUrl: item.posterUrl,
                  bannerUrl: item.bannerUrl,
                  pluginId: item.pluginId,
                );
                WatchView.push(
                  context,
                  mediaItem,
                  initialStreamUrl:
                      item.streamUrl.isNotEmpty ? item.streamUrl : null,
                  initialResumePosition: Duration(milliseconds: item.positionMs),
                  initialSeasonNum: item.seasonNum,
                  initialEpisodeNum: item.episodeNum,
                );
              },
              customBorder: AppShape.sm,
              child: Container(
        width: widget.cardWidth,
        decoration: ShapeDecoration(
          shape: AppShape.sm,
          color: SurfaceLevel.card.colorOf(colorScheme),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Standard 2:3 catalog poster format
            AspectRatio(
              aspectRatio: 2 / 3,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (item.posterUrl != null || item.bannerUrl != null)
                    CachedThumbnailImage(
                      url: item.posterUrl ?? item.bannerUrl!,
                      fit: BoxFit.cover,
                      alignment: Alignment.topCenter,
                      cacheWidth: 360,
                      errorBuilder: (_) => Container(
                        color: SurfaceLevel.block.colorOf(colorScheme),
                        child: const Center(child: Icon(Icons.movie_outlined)),
                      ),
                    )
                  else
                    Container(
                      color: SurfaceLevel.block.colorOf(colorScheme),
                      child: const Center(child: Icon(Icons.movie_outlined)),
                    ),
                  // Center play icon revealed on hover/focus
                  Center(
                    child: AnimatedOpacity(
                      opacity: isActive ? 1.0 : 0.0,
                      duration: context.motionDuration(kMotionFast),
                      curve: kEaseOutStrong,
                      child: Container(
                        padding: const EdgeInsets.all(7),
                        decoration: ShapeDecoration(
                          shape: AppShape.full,
                          color: Colors.black.withValues(alpha: 0.65),
                        ),
                        child: const Icon(Icons.play_arrow,
                            color: Colors.white, size: 20),
                      ),
                    ),
                  ),
                  // Top right remove button
                  Positioned(
                    top: 2,
                    right: 2,
                    child: Tooltip(
                      message: 'Remove from Continue Watching',
                      child: InkWell(
                        customBorder: AppShape.full,
                        onTap: () => ref
                            .read(watchHistoryProvider.notifier)
                            .removeFromContinueWatching(item.id),
                        child: SizedBox(
                          width: 32,
                          height: 32,
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.all(5),
                              decoration: ShapeDecoration(
                                shape: AppShape.full,
                                color: Colors.black.withValues(alpha: 0.62),
                              ),
                              child: const Icon(Icons.close,
                                  color: Colors.white, size: 13),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // Bottom YouTube-style progress bar
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: SizedBox(
                      height: 3,
                      child: LinearProgressIndicator(
                        value: item.progress,
                        backgroundColor: Colors.white24,
                        valueColor: AlwaysStoppedAnimation(colorScheme.primary),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Title & remaining text
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.subheadline
                        .of(context, emphasized: true)
                        .copyWith(fontSize: 12),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    item.remainingText,
                    style: AppTextStyle.caption2.of(context).copyWith(
                          color: colorScheme.primary,
                          fontFamily: 'JetBrainsMono',
                          fontSize: 10.5,
                        ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
            ),
          ),
        ),
      ),
    );
  }
}




