import 'dart:async';
import 'dart:ui' show ImageFilter;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/catalog/media_dedupe.dart';
import 'package:fensy/catalog/media_filter.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/providers/app_mode_provider.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/player/watch_view.dart';

class SearchDialog extends ConsumerStatefulWidget {
  const SearchDialog({super.key});

  static Future<void> show(BuildContext context) {
    final duration = context.motionDuration(kMotionMedium);
    return showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Search',
      barrierColor: Colors.transparent,
      transitionDuration: duration,
      transitionBuilder: (context, anim, secondAnim, child) {
        final curved = CurvedAnimation(
          parent: anim,
          curve: kEaseOutStrong,
          reverseCurve: kEaseInFast,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.97, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
      pageBuilder: (context, animation, secondaryAnimation) {
        return const SearchDialog();
      },
    );
  }

  @override
  ConsumerState<SearchDialog> createState() => _SearchDialogState();
}

class _SearchDialogState extends ConsumerState<SearchDialog> {
  final _searchController = TextEditingController();
  final _focusNode = FocusNode();
  Timer? _debounce;
  List<MediaItem> _results = [];
  List<String> _recentSearches = [];
  bool _searching = false;
  String? _error;
  int _searchSequence = 0;
  ProviderSubscription? _activeSourceSub;
  ProviderSubscription<AppContentMode>? _appModeSub;

  static const _recentPrefsKey = 'fensy_recent_search_queries';

  List<ContentSource> _searchSources() {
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

  @override
  void initState() {
    super.initState();
    _loadRecentSearches();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && (ModalRoute.of(context)?.isCurrent ?? true)) {
        _focusNode.requestFocus();
      }
    });
    _activeSourceSub = ref.listenManual(activeSourceProvider, (prev, next) {
      if (prev?.manifest.id == next?.manifest.id) return;
      _debounce?.cancel();
      final query = _searchController.text.trim();
      if (query.isNotEmpty) {
        _executeSearch(query);
      } else if (mounted) {
        _searchSequence++;
        setState(() {
          _results = [];
          _searching = false;
          _error = null;
        });
      }
    });
    _appModeSub = ref.listenManual<AppContentMode>(appModeProvider, (prev, next) {
      if (prev == next) return;
      _debounce?.cancel();
      final query = _searchController.text.trim();
      if (query.isNotEmpty) {
        _executeSearch(query);
      } else if (mounted) {
        _searchSequence++;
        setState(() {
          _results = [];
          _searching = false;
          _error = null;
        });
      }
    });
  }

  Future<void> _loadRecentSearches() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_recentPrefsKey) ?? [];
      if (mounted) {
        setState(() {
          _recentSearches = list.take(8).toList();
        });
      }
    } catch (_) {}
  }

  Future<void> _saveSearchQuery(String query) async {
    final clean = query.trim();
    if (clean.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_recentPrefsKey) ?? [];
      list.remove(clean);
      list.insert(0, clean);
      final updated = list.take(8).toList();
      await prefs.setStringList(_recentPrefsKey, updated);
      if (mounted) {
        setState(() {
          _recentSearches = updated;
        });
      }
    } catch (_) {}
  }

  Future<void> _clearRecentSearches() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_recentPrefsKey);
      if (mounted) {
        setState(() {
          _recentSearches = [];
        });
      }
    } catch (_) {}
  }

  void _onSearchChanged(String query) {
    _debounce?.cancel();
    if (query.trim().isEmpty) {
      _searchSequence++;
      setState(() {
        _results = [];
        _searching = false;
        _error = null;
      });
      return;
    }

    _debounce = Timer(const Duration(milliseconds: 280), () {
      _executeSearch(query.trim());
    });
  }

  Future<void> _executeSearch(String query) async {
    final seq = ++_searchSequence;

    setState(() {
      _searching = true;
      _error = null;
    });

    // 1. Try local offline SQLite FTS5 index across active-mode enabled databases
    try {
      final localIndex = ref.read(localIndexServiceProvider);
      final sourcesToMount = _searchSources();
      final dbSources =
          sourcesToMount.where((s) => s.manifest.database != null).toList();
      final allowLocalIndex = sourcesToMount.isEmpty || dbSources.isNotEmpty;
      if (sourcesToMount.isNotEmpty && dbSources.isEmpty) {
        if (localIndex.isReady) {
          await localIndex.disposeDb();
          if (!mounted || seq != _searchSequence) return;
        }
      } else {
        for (var i = 0; i < dbSources.length; i++) {
          final s = dbSources[i];
          await localIndex.ensureMountedForPlugin(
            filename: s.manifest.database?.filename,
            pluginId: s.manifest.id,
            preserveOtherPlugins: i > 0,
          );
          if (!mounted || seq != _searchSequence) return;
        }
      }
      final modeIds = sourcesToMount.map((s) => s.manifest.id).toSet();
      if (allowLocalIndex && localIndex.isReady) {
        final localResults =
            await localIndex.searchAll(query, pluginIds: modeIds);
        if (!mounted || seq != _searchSequence) return;
        if (localResults.isNotEmpty) {
          AppLogger.info('Search', 'Found ${localResults.length} items from offline SQLite index for "$query"');
          setState(() {
            _results = localResults;
            _searching = false;
          });
          return;
        }
      }
    } catch (e) {
      AppLogger.warn('Search', 'Offline search error, falling back to network: $e');
    }
    if (!mounted || seq != _searchSequence) return;

    // 2. Fall back to online provider search fanning out across active-mode sources
    final sources = _searchSources();
    if (sources.isEmpty) {
      AppLogger.warn('Search', 'Search attempted but no enabled sources available.');
      if (mounted && seq == _searchSequence) {
        setState(() {
          _searching = false;
          _error = 'No enabled sources available.';
        });
      }
      return;
    }

    AppLogger.info('Search', 'Executing query "$query" across ${sources.length} sources');

    try {
      final futures = sources.map((source) async {
        try {
          final items = await source.search(query);
          return items
              .where((item) => !MediaFilter.isNonVideoMedia(item.title, item.synopsis))
              .toList();
        } catch (_) {
          return <MediaItem>[];
        }
      });

      final nested = await Future.wait(futures);
      final combined = nested.expand((list) => list).toList();
      final deduped = MediaTitleNormalizer.deduplicate(combined);

      if (mounted && seq == _searchSequence) {
        setState(() {
          _results = deduped;
          _searching = false;
        });
      }
    } catch (e, st) {
      AppLogger.error('Search', 'Search failed for "$query": $e', e, st);
      if (mounted && seq == _searchSequence) {
        setState(() {
          _searching = false;
          _error = 'Search failed: $e';
        });
      }
    }
  }

  @override
  void dispose() {
    _activeSourceSub?.close();
    _appModeSub?.close();
    _searchController.dispose();
    _focusNode.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Shortcuts(
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          DismissIntent: CallbackAction<DismissIntent>(
            onInvoke: (_) {
              Navigator.of(context).pop();
              return null;
            },
          ),
        },
        child: Material(
          color: Colors.transparent,
          child: Stack(
            children: [
              // 1. Full-surface in-page backdrop blur with subtle dark wash
              Positioned.fill(
                child: RepaintBoundary(
                  child: GestureDetector(
                    onTap: () => Navigator.of(context).pop(),
                    child: Builder(
                      builder: (context) {
                        final glassEnabled = LiquidGlassScope.of(context);
                        final quality = LiquidGlassScope.qualityOf(context);
                        final blurSigma = !glassEnabled
                            ? 0.0
                            : (quality == LiquidGlassQuality.ultra
                                ? 16.0
                                : 10.0);
                        final wash = Container(
                          color: Colors.black.withValues(alpha: 0.68),
                        );
                        if (blurSigma <= 0) return wash;
                        return BackdropFilter(
                          filter: ImageFilter.blur(
                            sigmaX: blurSigma,
                            sigmaY: blurSigma,
                          ),
                          child: wash,
                        );
                      },
                    ),
                  ),
                ),
              ),

              // 2. In-Page Search Interface
              SafeArea(
                child: RepaintBoundary(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 780),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                        child: Column(
                        children: [
                          // Search Input Bar
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                            decoration: ShapeDecoration(
                              shape: AppShape.full,
                              color: SurfaceLevel.card.colorOf(colorScheme),
                              shadows: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.25),
                                  blurRadius: 20,
                                  offset: const Offset(0, 8),
                                ),
                              ],
                            ),
                            child: Row(
                              children: [
                                GlyphIcon(
                                  AppGlyphs.search,
                                  color: colorScheme.primary,
                                  size: 20,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: TextField(
                                    controller: _searchController,
                                    focusNode: _focusNode,
                                    onChanged: _onSearchChanged,
                                    onSubmitted: (query) {
                                      _debounce?.cancel();
                                      final clean = query.trim();
                                      if (clean.isNotEmpty) {
                                        unawaited(_saveSearchQuery(clean));
                                        _executeSearch(clean);
                                      }
                                    },
                                    textInputAction: TextInputAction.search,
                                    style: AppTextStyle.headline.of(context).copyWith(fontSize: 16),
                                    decoration: InputDecoration(
                                      hintText: 'Search...',
                                      hintStyle: AppTextStyle.body.of(context).copyWith(
                                            color: colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
                                            fontSize: 15,
                                          ),
                                      border: InputBorder.none,
                                      isDense: true,
                                      contentPadding: const EdgeInsets.symmetric(vertical: 8),
                                    ),
                                  ),
                                ),
                                ValueListenableBuilder<TextEditingValue>(
                                  valueListenable: _searchController,
                                  builder: (context, value, _) {
                                    return AnimatedSwitcher(
                                      duration:
                                          context.motionDuration(kMotionFast),
                                      child: value.text.isNotEmpty
                                          ? IconButton(
                                              key: const ValueKey(
                                                'search-clear-btn',
                                              ),
                                              icon: const Icon(
                                                Icons.clear,
                                                size: 18,
                                              ),
                                              tooltip: 'Clear',
                                              onPressed: () {
                                                _searchController.clear();
                                                _onSearchChanged('');
                                              },
                                            )
                                          : const SizedBox.shrink(
                                              key: ValueKey('search-no-clear'),
                                            ),
                                    );
                                  },
                                ),
                                IconButton(
                                  icon: const GlyphIcon(AppGlyphs.close, size: 18),
                                  tooltip: 'Close Search',
                                  onPressed: () => Navigator.of(context).pop(),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),

                          // Search Content Body
                          Expanded(
                            child: AnimatedSwitcher(
                              duration: context.motionDuration(kMotionMedium),
                              switchInCurve: kEaseOutStrong,
                              switchOutCurve: kEaseInFast,
                              child: _searching
                                  ? const Center(
                                      key: ValueKey('search-loading'),
                                      child: CircularProgressIndicator(),
                                    )
                                  : _error != null
                                      ? Center(
                                          key: const ValueKey('search-error'),
                                          child: Padding(
                                            padding: const EdgeInsets.all(24),
                                            child: Text(
                                              _error!,
                                              style: TextStyle(
                                                color: colorScheme.error,
                                              ),
                                              textAlign: TextAlign.center,
                                            ),
                                          ),
                                        )
                                      : _results.isEmpty
                                          ? KeyedSubtree(
                                              key: const ValueKey(
                                                'search-empty',
                                              ),
                                              child: _buildEmptyOrRecentView(
                                                context,
                                                colorScheme,
                                              ),
                                            )
                                          : KeyedSubtree(
                                              key: const ValueKey(
                                                'search-results',
                                              ),
                                              child: _buildResultsListView(
                                                context,
                                                colorScheme,
                                              ),
                                            ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyOrRecentView(BuildContext context, ColorScheme colorScheme) {
    if (_searchController.text.trim().isNotEmpty) {
      return Center(
        child: Text(
          'No results',
          style: AppTextStyle.subheadline.of(context).copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
        ),
      );
    }

    if (_recentSearches.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GlyphIcon(AppGlyphs.search, size: 36, color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4)),
            const SizedBox(height: 12),
            Text(
              'Search catalog',
              style: AppTextStyle.caption1.of(context).copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Recent Searches',
              style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                    color: colorScheme.primary,
                  ),
            ),
            TextButton(
              onPressed: _clearRecentSearches,
              child: const Text('Clear all', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: _recentSearches.map((query) {
            return InkWell(
              borderRadius: AppRadius.full,
              onTap: () {
                _searchController.text = query;
                _executeSearch(query);
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                decoration: ShapeDecoration(
                  shape: AppShape.full,
                  color: SurfaceLevel.card.colorOf(colorScheme).withValues(alpha: 0.75),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.history, size: 14),
                    const SizedBox(width: 6),
                    Text(query, style: const TextStyle(fontSize: 13)),
                  ],
                ),
              ),
            );
          }).toList(),
        ),
      ],
    );
  }

  Widget _buildResultsListView(BuildContext context, ColorScheme colorScheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            '${_results.length} results',
            style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                  color: colorScheme.primary,
                ),
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.only(bottom: 24),
            itemCount: _results.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final item = _results[index];
              return _buildSearchResultTile(context, item, colorScheme);
            },
          ),
        ),
      ],
    );
  }

  Widget _buildSearchResultTile(BuildContext context, MediaItem item, ColorScheme colorScheme) {
    return InkWell(
      onTap: () {
        Navigator.of(context).pop();
        WatchView.push(context, item);
      },
      borderRadius: AppRadius.md,
      child: Container(
        padding: const EdgeInsets.all(8),
        decoration: ShapeDecoration(
          shape: AppShape.md,
          color: SurfaceLevel.card.colorOf(colorScheme).withValues(alpha: 0.75),
        ),
        child: Row(
          children: [
            // Poster thumbnail (44w x 66h, 2:3 ratio)
            ClipRSuperellipse(
              borderRadius: AppRadius.sm,
              child: SizedBox(
                width: 44,
                height: 66,
                child: item.posterUrl != null && item.posterUrl!.isNotEmpty
                    ? CachedThumbnailImage(
                        url: item.posterUrl!,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        cacheWidth: 120,
                        errorBuilder: (_) => Container(
                          color: SurfaceLevel.block.colorOf(colorScheme),
                          child: const Icon(Icons.broken_image, size: 20),
                        ),
                      )
                    : Container(
                        color: SurfaceLevel.block.colorOf(colorScheme),
                        child: const Icon(Icons.movie, size: 20),
                      ),
              ),
            ),
            const SizedBox(width: 12),

            // Title & concise metadata line
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.headline
                        .of(context, emphasized: true)
                        .copyWith(fontSize: 14),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          [
                            if (item.year != null && item.year!.isNotEmpty)
                              item.year!,
                            item.type == MediaType.series ? 'Series' : 'Movie',
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTextStyle.caption2.of(context).copyWith(
                                color: colorScheme.onSurfaceVariant,
                                fontFamily: 'JetBrainsMono',
                              ),
                        ),
                      ),
                      if (item.quality != null && item.quality!.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: ShapeDecoration(
                            shape: AppShape.xs,
                            color: colorScheme.primary.withValues(alpha: 0.14),
                          ),
                          child: Text(
                            item.quality!,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: colorScheme.primary,
                              fontFamily: 'JetBrainsMono',
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(Icons.play_circle_outline, color: colorScheme.primary, size: 24),
          ],
        ),
      ),
    );
  }
}
