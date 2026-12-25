import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fensy/common/context.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/models.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/views/home/home_shell.dart';
import 'package:fensy/views/player/watch_view.dart';
import 'package:fensy/widgets/media_card.dart';

enum _WatchlistFilter { all, movies, series }

class WatchlistView extends ConsumerStatefulWidget {
  const WatchlistView({super.key});

  @override
  ConsumerState<WatchlistView> createState() => _WatchlistViewState();
}

class _WatchlistViewState extends ConsumerState<WatchlistView> {
  _WatchlistFilter _filter = _WatchlistFilter.all;

  List<MediaItem> _filtered(List<MediaItem> favorites) {
    return switch (_filter) {
      _WatchlistFilter.all => favorites,
      _WatchlistFilter.movies =>
        favorites.where((i) => i.type == MediaType.movie).toList(),
      _WatchlistFilter.series =>
        favorites.where((i) => i.type == MediaType.series).toList(),
    };
  }

  void _showItemActions(BuildContext context, MediaItem item) {
    final colorScheme = Theme.of(context).colorScheme;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => LiquidGlassSheetContainer(
        padding: EdgeInsets.fromLTRB(
          16,
          8,
          16,
          16 + MediaQuery.paddingOf(ctx).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              leading: Icon(Icons.play_arrow_rounded, color: colorScheme.primary),
              title: Text('Play ${item.title}', maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () {
                Navigator.of(ctx).pop();
                WatchView.push(context, item);
              },
            ),
            ListTile(
              leading: Icon(Icons.favorite_border_rounded, color: colorScheme.error),
              title: const Text('Remove from Favourites'),
              onTap: () {
                Navigator.of(ctx).pop();
                ref.read(favoritesProvider.notifier).toggle(item);
              },
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final favorites = ref.watch(favoritesProvider);
    final visible = _filtered(favorites);
    final colorScheme = Theme.of(context).colorScheme;

    return CommonScaffold(
      title: 'Favourites',
      iconActions: [
        if (favorites.isNotEmpty)
          IconButtonData(
            glyph: AppGlyphs.clearAll,
            tooltip: 'Clear Favourites',
            onPressed: () async {
              final confirm = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  shape: AppShape.all(AppCorner.alert),
                  title: const Text('Clear Favourites'),
                  content: const Text('Remove all saved titles?'),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(ctx).pop(false),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: colorScheme.error,
                      ),
                      onPressed: () => Navigator.of(ctx).pop(true),
                      child: const Text('Clear All'),
                    ),
                  ],
                ),
              );
              if (confirm == true) {
                await ref.read(favoritesProvider.notifier).clear();
              }
            },
          ),
      ],
      body: favorites.isEmpty
          ? Padding(
              padding: EdgeInsets.only(top: context.contentTopPadding),
              child: FensyEmptyStatus(
                glyph: AppGlyphs.heart,
                title: 'No Favourites',
                action: FilledButton.icon(
                  onPressed: () =>
                      ref.read(selectedIndexProvider.notifier).state = 0,
                  icon: const Icon(Icons.explore_outlined),
                  label: const Text('Explore Home'),
                  style: FilledButton.styleFrom(shape: AppShape.full),
                ),
              ),
            )
          : LayoutBuilder(
              builder: (context, constraints) {
                final width = constraints.maxWidth;
                final crossAxisCount = width > 1100
                    ? 6
                    : width > 800
                        ? 4
                        : width > 500
                            ? 3
                            : 2;

                return CustomScrollView(
                  slivers: [
                    if (favorites.length > 1)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            16,
                            context.contentTopPadding + 8,
                            16,
                            10,
                          ),
                          child: Wrap(
                            spacing: 8,
                            children: [
                              for (final (f, label) in const [
                                (_WatchlistFilter.all, 'All'),
                                (_WatchlistFilter.movies, 'Movies'),
                                (_WatchlistFilter.series, 'Series'),
                              ])
                                InkWell(
                                  customBorder: AppShape.full,
                                  onTap: () => setState(() => _filter = f),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 6,
                                    ),
                                    decoration: ShapeDecoration(
                                      shape: AppShape.full,
                                      color: _filter == f
                                          ? colorScheme.primary
                                          : SurfaceLevel.card
                                              .colorOf(colorScheme),
                                    ),
                                    child: Text(
                                      label,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: _filter == f
                                            ? colorScheme.onPrimary
                                            : colorScheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    SliverPadding(
                      padding: EdgeInsets.only(
                        left: 16,
                        right: 16,
                        top: favorites.length > 1
                            ? 2
                            : context.contentTopPadding + 8,
                        bottom: 16 + context.bottomInset,
                      ),
                      sliver: SliverGrid(
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: crossAxisCount,
                          childAspectRatio: 2 / 3,
                          crossAxisSpacing: 14,
                          mainAxisSpacing: 14,
                        ),
                        delegate: SliverChildBuilderDelegate(
                          (context, index) {
                            final item = visible[index];
                            return GestureDetector(
                              onLongPress: () => _showItemActions(context, item),
                              child: MediaCard(
                                key: ValueKey(item.id),
                                item: item,
                                onTap: () => WatchView.push(context, item),
                              ),
                            );
                          },
                          childCount: visible.length,
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
    );
  }
}
