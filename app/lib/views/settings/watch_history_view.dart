import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fensy/common/context.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/ui/card.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/models.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/home/home_shell.dart';
import 'package:fensy/views/player/watch_view.dart';

enum HistoryFilter {
  all,
  inProgress,
  completed,
  movies,
  series,
}

String _formatWatchedDate(DateTime dt) {
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
  ];
  final m = (dt.month >= 1 && dt.month <= 12) ? months[dt.month - 1] : '';
  final hour = dt.hour == 0 ? 12 : (dt.hour > 12 ? dt.hour - 12 : dt.hour);
  final min = dt.minute.toString().padLeft(2, '0');
  final ampm = dt.hour >= 12 ? 'PM' : 'AM';
  return '$m ${dt.day}, $hour:$min $ampm';
}

class WatchHistoryView extends ConsumerStatefulWidget {
  const WatchHistoryView({super.key});

  @override
  ConsumerState<WatchHistoryView> createState() => _WatchHistoryViewState();
}

class _WatchHistoryViewState extends ConsumerState<WatchHistoryView> {
  bool _searchActive = false;
  final _searchController = TextEditingController();
  String _searchQuery = '';
  HistoryFilter _selectedFilter = HistoryFilter.all;

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _showClearHistoryDialog(BuildContext context, int count) {
    final colorScheme = Theme.of(context).colorScheme;

    showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: AppShape.all(AppCorner.alert),
        title: Row(
          children: [
            Icon(Icons.delete_sweep_outlined, color: colorScheme.error, size: 24),
            const SizedBox(width: 10),
            Text(
              'Clear History',
              style: AppTextStyle.headline.of(ctx, emphasized: true),
            ),
          ],
        ),
        content: Text(
          'Delete all $count records?',
          style: AppTextStyle.body.of(ctx),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: colorScheme.error,
              foregroundColor: colorScheme.onError,
              shape: AppShape.full,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Clear All'),
          ),
        ],
      ),
    ).then((confirm) {
      if (confirm == true) {
        ref.read(watchHistoryProvider.notifier).clearHistory();
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Watch history cleared.'),
              duration: Duration(seconds: 2),
            ),
          );
        }
      }
    });
  }

  List<WatchHistoryItem>? _lastHistory;
  String? _lastSearchQuery;
  HistoryFilter? _lastFilter;
  Map<String, List<WatchHistoryItem>> _cachedGrouped = const {};

  Map<String, List<WatchHistoryItem>> _groupAndFilterHistory(
      List<WatchHistoryItem> items) {
    if (identical(_lastHistory, items) &&
        _lastSearchQuery == _searchQuery &&
        _lastFilter == _selectedFilter) {
      return _cachedGrouped;
    }
    _lastHistory = items;
    _lastSearchQuery = _searchQuery;
    _lastFilter = _selectedFilter;

    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = today.subtract(const Duration(days: 1));
    final thisWeek = today.subtract(const Duration(days: 7));

    final groups = <String, List<WatchHistoryItem>>{
      'Today': [],
      'Yesterday': [],
      'This Week': [],
      'Older': [],
    };

    final seenKeys = <String>{};

    for (final item in items) {
      // Deduplicate items on canonicalId + season + episode + base title
      final rawMId = item.mediaId.isNotEmpty ? item.mediaId : item.id;
      final canonId = WatchHistoryItem.extractBaseMediaId(rawMId);
      final s = item.seasonNum ?? 0;
      final e = item.episodeNum ?? 0;
      final normTitle = item.title.toLowerCase().trim();
      final baseTitle = normTitle.contains(' - ')
          ? normTitle.split(' - ').first.trim()
          : normTitle;
      final dedupeKey = '$canonId#$s#$e#$baseTitle';

      if (!seenKeys.add(dedupeKey)) continue;

      // 1. Text Search Filter
      if (_searchQuery.isNotEmpty) {
        final q = _searchQuery.toLowerCase();
        final matchTitle = item.title.toLowerCase().contains(q);
        final matchEp = (item.episodeTitle ?? '').toLowerCase().contains(q);
        if (!matchTitle && !matchEp) continue;
      }

      // 2. Segment Filter
      if (_selectedFilter == HistoryFilter.inProgress &&
          (item.isCompleted || item.progress >= 0.90)) {
        continue;
      }
      if (_selectedFilter == HistoryFilter.completed && !item.isCompleted) {
        continue;
      }
      if (_selectedFilter == HistoryFilter.movies &&
          item.mediaType != MediaType.movie) {
        continue;
      }
      if (_selectedFilter == HistoryFilter.series &&
          item.mediaType != MediaType.series) {
        continue;
      }

      final date = item.lastWatchedAt;
      final itemDate = DateTime(date.year, date.month, date.day);

      if (itemDate.isAtSameMomentAs(today) || itemDate.isAfter(today)) {
        groups['Today']!.add(item);
      } else if (itemDate.isAtSameMomentAs(yesterday)) {
        groups['Yesterday']!.add(item);
      } else if (itemDate.isAfter(thisWeek)) {
        groups['This Week']!.add(item);
      } else {
        groups['Older']!.add(item);
      }
    }

    groups.removeWhere((_, list) => list.isEmpty);
    _cachedGrouped = groups;
    return groups;
  }

  @override
  Widget build(BuildContext context) {
    final history = ref.watch(watchHistoryProvider);
    final colorScheme = Theme.of(context).colorScheme;
    final grouped = _groupAndFilterHistory(history);

    return CommonScaffold(
      title: 'Watch History',
      backgroundColor: SurfaceLevel.page.colorOf(colorScheme),
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.search,
          tooltip: 'Search History',
          onPressed: () {
            setState(() {
              _searchActive = !_searchActive;
              if (!_searchActive) {
                _searchController.clear();
                _searchQuery = '';
              }
            });
          },
        ),
        if (history.isNotEmpty)
          IconButtonData(
            glyph: AppGlyphs.clearAll,
            tooltip: 'Clear Watch History',
            onPressed: () => _showClearHistoryDialog(context, history.length),
          ),
      ],
      body: ListView(
        padding: EdgeInsets.only(
          top: context.contentTopPadding + 8,
          bottom: 24 + context.bottomInset,
        ),
        children: [
          // Inline Search Bar (if activated)
          AnimatedSize(
            duration: context.motionDuration(kMotionMedium),
            curve: kEaseOutStrong,
            alignment: Alignment.topCenter,
            child: _searchActive
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Container(
                      decoration: ShapeDecoration(
                        shape: AppShape.md,
                        color: SurfaceLevel.card.colorOf(colorScheme),
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: TextField(
                        controller: _searchController,
                        autofocus: true,
                        onChanged: (val) =>
                            setState(() => _searchQuery = val.trim()),
                        style: const TextStyle(fontSize: 14),
                        decoration: InputDecoration(
                          hintText: 'Search...',
                          icon: const Icon(Icons.search, size: 20),
                          border: InputBorder.none,
                          suffixIcon: _searchQuery.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(Icons.clear, size: 18),
                                  onPressed: () {
                                    _searchController.clear();
                                    setState(() => _searchQuery = '');
                                  },
                                )
                              : null,
                        ),
                      ),
                    ),
                  )
                : const SizedBox(width: double.infinity, height: 0),
          ),

          if (history.isNotEmpty) ...[
            // Quick Filter Segment Chips
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  _buildFilterChip(
                    label: 'All',
                    filter: HistoryFilter.all,
                    colorScheme: colorScheme,
                  ),
                  const SizedBox(width: 8),
                  _buildFilterChip(
                    label: 'In Progress',
                    filter: HistoryFilter.inProgress,
                    colorScheme: colorScheme,
                  ),
                  const SizedBox(width: 8),
                  _buildFilterChip(
                    label: 'Completed',
                    filter: HistoryFilter.completed,
                    colorScheme: colorScheme,
                  ),
                  const SizedBox(width: 8),
                  _buildFilterChip(
                    label: 'Movies',
                    filter: HistoryFilter.movies,
                    colorScheme: colorScheme,
                  ),
                  const SizedBox(width: 8),
                  _buildFilterChip(
                    label: 'Series',
                    filter: HistoryFilter.series,
                    colorScheme: colorScheme,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
          ],

          // Content rendering
          if (history.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 48),
              child: FensyEmptyStatus(
                glyph: AppGlyphs.clock,
                title: 'No Watch History',
              ),
            )
          else if (grouped.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 40),
              child: FensyEmptyStatus(
                glyph: AppGlyphs.search,
                title: 'No Matching Results',
              ),
            )
          else
            for (final groupTitle in grouped.keys) ...[
              InfoHeader(
                info: Info(
                  label: groupTitle,
                  glyph: AppGlyphs.clock,
                ),
                actions: [
                  Text(
                    '${grouped[groupTitle]!.length}',
                    style: AppTextStyle.caption1
                        .of(context, emphasized: true)
                        .copyWith(color: colorScheme.primary),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
                child: Column(
                  children: [
                    for (int i = 0; i < grouped[groupTitle]!.length; i++)
                      RepaintBoundary(
                        child: _WatchHistoryCard(
                          key: ValueKey(
                              'history_card_${grouped[groupTitle]![i].id}_${grouped[groupTitle]![i].lastWatchedAt.millisecondsSinceEpoch}_$i'),
                          item: grouped[groupTitle]![i],
                          index: i,
                        ),
                      ),
                  ],
                ),
              ),
            ],
        ],
      ),
    );
  }

  Widget _buildFilterChip({
    required String label,
    required HistoryFilter filter,
    required ColorScheme colorScheme,
  }) {
    final isSelected = _selectedFilter == filter;

    return InkWell(
      onTap: () => setState(() => _selectedFilter = filter),
      customBorder: AppShape.full,
      child: AnimatedContainer(
        duration: context.motionDuration(kMotionFast),
        curve: kEaseOutStrong,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: ShapeDecoration(
          shape: AppShape.full,
          color: isSelected
              ? colorScheme.primary
              : SurfaceLevel.card.colorOf(colorScheme),
        ),
        child: Text(
          label,
          style: AppTextStyle.caption1.of(context, emphasized: isSelected).copyWith(
                color: isSelected ? colorScheme.onPrimary : colorScheme.onSurface,
              ),
        ),
      ),
    );
  }
}

class _WatchHistoryCard extends ConsumerWidget {
  const _WatchHistoryCard({
    super.key,
    required this.item,
    this.index = 0,
  });

  final WatchHistoryItem item;
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    try {
      return _buildCard(context, ref);
    } catch (_) {
      return const SizedBox.shrink();
    }
  }

  Widget _buildCard(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;
    final thumbUrl = (item.posterUrl != null && item.posterUrl!.trim().isNotEmpty)
        ? item.posterUrl!.trim()
        : ((item.bannerUrl != null && item.bannerUrl!.trim().isNotEmpty)
            ? item.bannerUrl!.trim()
            : null);

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Dismissible(
        key: ValueKey(
            'dismiss_${item.id}_${item.lastWatchedAt.millisecondsSinceEpoch}_$index'),
        direction: DismissDirection.endToStart,
        background: Container(
          decoration: ShapeDecoration(
            color: colorScheme.error,
            shape: AppShape.md,
          ),
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child:
              const Icon(Icons.delete_outline, color: Colors.white, size: 24),
        ),
        onDismissed: (_) {
          ref.read(watchHistoryProvider.notifier).removeItem(item.id);
        },
        child: Container(
          decoration: ShapeDecoration(
            color: SurfaceLevel.card.colorOf(colorScheme),
            shape: AppShape.md,
          ),
          clipBehavior: Clip.antiAlias,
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
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  // Poster Thumbnail with 2:3 ratio
                  ClipRSuperellipse(
                    borderRadius: AppRadius.xs,
                    child: SizedBox(
                      width: 60,
                      height: 86,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          if (thumbUrl != null)
                            CachedThumbnailImage(
                              url: thumbUrl,
                              fit: BoxFit.cover,
                              cacheWidth: 160,
                              errorBuilder: (_) => Container(
                                color: SurfaceLevel.block.colorOf(colorScheme),
                                child: const Center(
                                    child: Icon(Icons.movie_outlined, size: 22)),
                              ),
                            )
                          else
                            Container(
                              color: SurfaceLevel.block.colorOf(colorScheme),
                              child: const Center(
                                  child: Icon(Icons.movie_outlined, size: 22)),
                            ),
                          if (item.isCompleted)
                            Positioned(
                              top: 5,
                              right: 5,
                              child: Container(
                                padding: const EdgeInsets.all(3),
                                decoration: const ShapeDecoration(
                                  color: Colors.black87,
                                  shape: AppShape.circle,
                                ),
                                child: Icon(Icons.check_circle,
                                    size: 14, color: colorScheme.secondary),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),

                  // Metadata & Progress Information
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.title.isNotEmpty ? item.title : 'Untitled',
                          style: AppTextStyle.subheadline
                              .of(context, emphasized: true),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (item.seasonNum != null ||
                            item.episodeNum != null ||
                            (item.episodeTitle != null &&
                                item.episodeTitle!.isNotEmpty)) ...[
                          const SizedBox(height: 3),
                          Text(
                            [
                              if (item.seasonNum != null) 'S${item.seasonNum}',
                              if (item.episodeNum != null) 'E${item.episodeNum}',
                              if (item.episodeTitle != null &&
                                  item.episodeTitle!.isNotEmpty)
                                item.episodeTitle!,
                            ].join(' • '),
                            style: AppTextStyle.caption1.of(context).copyWith(
                                  color: colorScheme.primary,
                                  fontWeight: FontWeight.w500,
                                ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                        const SizedBox(height: 10),

                        // Progress Bar
                        ClipRSuperellipse(
                          borderRadius: AppRadius.xs,
                          child: SizedBox(
                            height: 4,
                            child: LinearProgressIndicator(
                              value: item.progress.clamp(0.0, 1.0),
                              backgroundColor:
                                  SurfaceLevel.block.colorOf(colorScheme),
                              valueColor: AlwaysStoppedAnimation<Color>(
                                item.isCompleted
                                    ? colorScheme.secondary
                                    : colorScheme.primary,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),

                        // Bottom status info
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                item.remainingText.isNotEmpty
                                    ? item.remainingText
                                    : (item.isCompleted
                                        ? 'Completed'
                                        : 'In progress'),
                                style: AppTextStyle.caption2
                                    .of(context, emphasized: true)
                                    .copyWith(
                                      color: item.isCompleted
                                          ? colorScheme.secondary
                                          : colorScheme.primary,
                                    ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              _formatWatchedDate(item.lastWatchedAt),
                              style: AppTextStyle.caption2.of(context).copyWith(
                                    color: colorScheme.onSurfaceVariant
                                        .withValues(alpha: 0.7),
                                  ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(width: 4),

                  // Delete Button (card tap itself resumes playback)
                  IconButton(
                    constraints:
                        const BoxConstraints(minWidth: 36, minHeight: 36),
                    padding: EdgeInsets.zero,
                    icon: Icon(Icons.close,
                        size: 18,
                        color: colorScheme.onSurfaceVariant
                            .withValues(alpha: 0.65)),
                    tooltip: 'Remove from history',
                        onPressed: () {
                          ref
                              .read(watchHistoryProvider.notifier)
                              .removeItem(item.id);
                        },
                      ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
