import 'dart:io';
import 'package:fensy/common/common.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/models.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/downloads/downloads_state.dart';
import 'package:fensy/views/home/home_shell.dart';
import 'package:fensy/views/player/watch_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum _DownloadFilter { all, active, completed }

String _formatByteSize(int bytes) {
  if (bytes <= 0) return '0 MB';
  if (bytes >= 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

void _playDownloadTask(
  BuildContext context,
  DownloadTask task, {
  String? overrideMediaTitle,
}) {
  final mId = task.canonicalMediaId;
  final mTitle = overrideMediaTitle ??
      task.mediaTitle ??
      (task.title.contains(' - ')
          ? task.title.split(' - ').first.trim()
          : task.title);
  final mediaItem = MediaItem(
    id: mId,
    title: mTitle,
    type: task.mediaType,
    posterUrl: task.posterUrl,
    bannerUrl: task.bannerUrl,
    pluginId: task.pluginId,
  );
  if (task.isCompleted &&
      task.localFilePath != null &&
      File(task.localFilePath!).existsSync()) {
    WatchView.push(
      context,
      mediaItem,
      initialStreamUrl: task.localFilePath,
      initialSeasonNum: task.seasonNum,
      initialEpisodeNum: task.episodeNum,
    );
  } else if (task.url.isNotEmpty) {
    WatchView.push(
      context,
      mediaItem,
      initialStreamUrl: task.url,
      initialSeasonNum: task.seasonNum,
      initialEpisodeNum: task.episodeNum,
    );
  }
}

class DownloadsView extends ConsumerStatefulWidget {
  const DownloadsView({super.key});

  @override
  ConsumerState<DownloadsView> createState() => _DownloadsViewState();
}

class _DownloadsViewState extends ConsumerState<DownloadsView> {
  _DownloadFilter _filter = _DownloadFilter.all;

  List<DownloadTask> _filteredTasks(List<DownloadTask> tasks) {
    return switch (_filter) {
      _DownloadFilter.all => tasks,
      _DownloadFilter.active => tasks.where((t) => !t.isCompleted).toList(),
      _DownloadFilter.completed => tasks.where((t) => t.isCompleted).toList(),
    };
  }

  @override
  Widget build(BuildContext context) {
    final tasks = ref.watch(downloadsProvider);
    final visibleTasks = _filteredTasks(tasks);
    final displayEntries = groupDownloadTasks(visibleTasks);
    final hasCompleted = tasks.any((t) => t.isCompleted);
    final colorScheme = Theme.of(context).colorScheme;

    return CommonScaffold(
      title: 'Downloads',
      iconActions: [
        if (hasCompleted)
          IconButtonData(
            glyph: AppGlyphs.clearAll,
            tooltip: 'Clear completed',
            onPressed: () =>
                ref.read(downloadsProvider.notifier).clearCompleted(),
          ),
      ],
      body: AnimatedSwitcher(
        duration: context.motionDuration(kMotionMedium),
        switchInCurve: kEaseOutStrong,
        switchOutCurve: kEaseInFast,
        child: tasks.isEmpty
            ? Padding(
                key: const ValueKey('downloads-empty'),
                padding: EdgeInsets.only(top: context.contentTopPadding),
                child: const FensyEmptyStatus(
                  glyph: AppGlyphs.cloudDownload,
                  title: 'No Downloads',
                ),
              )
            : ListView(
                key: const ValueKey('downloads-list'),
                padding: EdgeInsets.only(
                  top: context.contentTopPadding + 8,
                  bottom: 16 + context.bottomInset,
                ),
                children: [
                  _buildStorageBar(context, tasks, colorScheme),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                    child: Wrap(
                      spacing: 8,
                      children: [
                        for (final (f, label) in const [
                          (_DownloadFilter.all, 'All'),
                          (_DownloadFilter.active, 'Active'),
                          (_DownloadFilter.completed, 'Completed'),
                        ])
                          InkWell(
                            customBorder: AppShape.full,
                            onTap: () => setState(() => _filter = f),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 5,
                              ),
                              decoration: ShapeDecoration(
                                shape: AppShape.full,
                                color: _filter == f
                                    ? colorScheme.primary
                                    : SurfaceLevel.card.colorOf(colorScheme),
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
                  if (displayEntries.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 48),
                      child: FensyEmptyStatus(
                        glyph: AppGlyphs.cloudDownload,
                        title: _filter == _DownloadFilter.active
                            ? 'No Active Downloads'
                            : 'No Completed Downloads',
                      ),
                    )
                  else
                    for (final entry in displayEntries) ...[
                      switch (entry) {
                        DownloadMovieEntry(:final task) => RepaintBoundary(
                            key: ValueKey('movie-${task.id}'),
                            child: _DownloadTaskCard(task: task),
                          ),
                        DownloadSeriesPlaylistEntry() => RepaintBoundary(
                            key: ValueKey('playlist-${entry.groupKey}'),
                            child: _DownloadPlaylistCard(playlist: entry),
                          ),
                      },
                      const SizedBox(height: 6),
                    ],
                ],
              ),
      ),
    );
  }

  Widget _buildStorageBar(
    BuildContext context,
    List<DownloadTask> tasks,
    ColorScheme colorScheme,
  ) {
    final totalDownloaded =
        tasks.fold<int>(0, (sum, t) => sum + t.downloadedBytes);
    final activeTasks =
        tasks.where((t) => !t.isCompleted && t.totalBytes > 0).toList();
    final activeKnownTotal =
        activeTasks.fold<int>(0, (sum, t) => sum + t.totalBytes);
    final activeKnownDone =
        activeTasks.fold<int>(0, (sum, t) => sum + t.downloadedBytes);
    final completedCount = tasks.where((t) => t.isCompleted).length;
    final activeCount = tasks.length - completedCount;
    final storedLabel = totalDownloaded >= 1024 * 1024 * 1024
        ? '${(totalDownloaded / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB'
        : '${(totalDownloaded / (1024 * 1024)).toStringAsFixed(0)} MB';

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: ShapeDecoration(
        shape: AppShape.sm,
        color: SurfaceLevel.card.colorOf(colorScheme),
      ),
      child: Row(
        children: [
          Icon(Icons.storage_outlined, size: 20, color: colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Downloads Storage',
                      style: AppTextStyle.caption1.of(context, emphasized: true),
                    ),
                    Text(
                      activeCount > 0
                          ? '$completedCount done · $activeCount active · $storedLabel'
                          : '$completedCount files · $storedLabel stored',
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontFamily: 'JetBrainsMono',
                          ),
                    ),
                  ],
                ),
                if (activeKnownTotal > 0) ...[
                  const SizedBox(height: 6),
                  ClipRSuperellipse(
                    borderRadius: AppRadius.full,
                    child: LinearProgressIndicator(
                      value: (activeKnownDone / activeKnownTotal).clamp(0.0, 1.0),
                      minHeight: 4,
                      backgroundColor: SurfaceLevel.inset.colorOf(colorScheme),
                      valueColor: AlwaysStoppedAnimation(colorScheme.primary),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DownloadThumbnail extends StatelessWidget {
  const _DownloadThumbnail({
    required this.localThumbnailPath,
    required this.imageUrl,
    required this.fallbackIcon,
  });

  final String? localThumbnailPath;
  final String? imageUrl;
  final IconData fallbackIcon;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    Widget fallback() => Container(
          color: SurfaceLevel.block.colorOf(colorScheme),
          child: Center(child: Icon(fallbackIcon, size: 24)),
        );

    if (localThumbnailPath != null && localThumbnailPath!.isNotEmpty) {
      return Image.file(
        File(localThumbnailPath!),
        fit: BoxFit.cover,
        cacheWidth: 260,
        errorBuilder: (_, __, ___) {
          if (imageUrl != null && imageUrl!.isNotEmpty) {
            return CachedThumbnailImage(
              url: imageUrl!,
              fit: BoxFit.cover,
              cacheWidth: 260,
              errorBuilder: (_) => fallback(),
            );
          }
          return fallback();
        },
      );
    }
    if (imageUrl != null && imageUrl!.isNotEmpty) {
      return CachedThumbnailImage(
        url: imageUrl!,
        fit: BoxFit.cover,
        cacheWidth: 260,
        errorBuilder: (_) => fallback(),
      );
    }
    return fallback();
  }
}

/// YouTube-style stacked playlist card grouping all episodes of a series.
class _DownloadPlaylistCard extends ConsumerWidget {
  const _DownloadPlaylistCard({required this.playlist});

  final DownloadSeriesPlaylistEntry playlist;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;
    final imageUrl = playlist.bannerUrl ?? playlist.posterUrl;
    final speed = formatTransferSpeed(playlist.combinedSpeedBytesPerSec);
    final totalDownloadedLabel = _formatByteSize(playlist.totalDownloadedBytes);
    final totalSizeLabel = playlist.totalBytes > 0
        ? _formatByteSize(playlist.totalBytes)
        : totalDownloadedLabel;

    final statusText = playlist.hasActiveDownloads
        ? '${playlist.completedCount}/${playlist.totalEpisodes} · ${(playlist.overallProgress * 100).toInt()}%${speed.isNotEmpty ? " · $speed" : ""}'
        : playlist.allCompleted
            ? totalSizeLabel
            : '${playlist.completedCount}/${playlist.totalEpisodes} · $totalDownloadedLabel';

    void openPlaylist() {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => DownloadPlaylistView(
            groupKey: playlist.groupKey,
            initialTitle: playlist.seriesTitle,
          ),
        ),
      );
    }

    return InkWell(
      onTap: openPlaylist,
      customBorder: AppShape.sm,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // YouTube-style stacked deck preview (2 subtle offset layers + main card)
            SizedBox(
              width: 126,
              height: 76,
              child: Stack(
                alignment: Alignment.bottomCenter,
                children: [
                  Positioned(
                    top: 0,
                    left: 10,
                    right: 10,
                    height: 16,
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: AppShape.xs,
                        color: SurfaceLevel.inset.colorOf(colorScheme),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 4,
                    left: 5,
                    right: 5,
                    height: 18,
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: AppShape.sm,
                        color: SurfaceLevel.block.colorOf(colorScheme),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 8,
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: ClipRSuperellipse(
                      borderRadius: AppRadius.sm,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          _DownloadThumbnail(
                            localThumbnailPath: playlist.localThumbnailPath,
                            imageUrl: imageUrl,
                            fallbackIcon: Icons.video_library_outlined,
                          ),
                          Positioned(
                            bottom: 4,
                            right: 4,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: ShapeDecoration(
                                shape: AppShape.xs,
                                color: Colors.black.withValues(alpha: 0.82),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    Icons.playlist_play_rounded,
                                    size: 13,
                                    color: Colors.white,
                                  ),
                                  const SizedBox(width: 2),
                                  Text(
                                    '${playlist.totalEpisodes} ${playlist.totalEpisodes == 1 ? "ep" : "episodes"}',
                                    style: const TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.white,
                                      fontFamily: 'JetBrainsMono',
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          if (!playlist.allCompleted && playlist.overallProgress > 0)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: LinearProgressIndicator(
                                value: playlist.overallProgress,
                                minHeight: 3,
                                backgroundColor:
                                    Colors.black.withValues(alpha: 0.45),
                                valueColor:
                                    AlwaysStoppedAnimation(colorScheme.primary),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),

            // Series Metadata & Status
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 6),
                  Text(
                    playlist.seriesTitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.subheadline
                        .of(context, emphasized: true)
                        .copyWith(fontSize: 14, height: 1.25),
                  ),
                  if (playlist.seasons.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      '${playlist.seasons.length} ${playlist.seasons.length == 1 ? "Season" : "Seasons"}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                    ),
                  ],
                  const SizedBox(height: 4),
                  Text(
                    statusText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.caption2.of(context).copyWith(
                          color: playlist.hasActiveDownloads
                              ? colorScheme.primary
                              : colorScheme.onSurfaceVariant,
                          fontWeight: playlist.hasActiveDownloads
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),

            // Quick Play / Batch Pause + Chevron
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (playlist.hasActiveDownloads)
                  IconButton(
                    tooltip: 'Pause all episodes',
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .pauseAll(playlist.episodes.map((e) => e.id)),
                    icon: Icon(
                      Icons.pause_circle_outline_rounded,
                      color: colorScheme.primary,
                      size: 22,
                    ),
                  )
                else
                  IconButton(
                    tooltip: 'Play playlist',
                    onPressed: () => _playDownloadTask(
                      context,
                      playlist.primaryPlayableEpisode,
                      overrideMediaTitle: playlist.seriesTitle,
                    ),
                    icon: Icon(
                      Icons.play_circle_filled_rounded,
                      color: colorScheme.primary,
                      size: 24,
                    ),
                  ),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: colorScheme.onSurfaceVariant,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Dedicated YouTube-style Series Playlist page listing all downloaded/downloading
/// episodes grouped by season with Play All, Pause/Resume All, and Delete All.
class DownloadPlaylistView extends ConsumerStatefulWidget {
  const DownloadPlaylistView({
    super.key,
    required this.groupKey,
    required this.initialTitle,
  });

  final String groupKey;
  final String initialTitle;

  @override
  ConsumerState<DownloadPlaylistView> createState() =>
      _DownloadPlaylistViewState();
}

class _DownloadPlaylistViewState extends ConsumerState<DownloadPlaylistView> {
  int? _selectedSeason;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final allTasks = ref.watch(downloadsProvider);
    final entries = groupDownloadTasks(allTasks);
    final playlist = entries
        .whereType<DownloadSeriesPlaylistEntry>()
        .where((p) => p.groupKey == widget.groupKey)
        .firstOrNull;

    if (playlist == null) {
      return CommonScaffold(
        title: widget.initialTitle,
        body: Padding(
          padding: EdgeInsets.only(top: context.contentTopPadding),
          child: const FensyEmptyStatus(
            glyph: AppGlyphs.cloudDownload,
            title: 'Playlist Empty',
            message: 'All episodes in this series have been removed.',
          ),
        ),
      );
    }

    final seasons = playlist.seasons;
    final activeSeason =
        (_selectedSeason != null && seasons.contains(_selectedSeason))
            ? _selectedSeason
            : null;
    final visibleEpisodes = activeSeason == null
        ? playlist.episodes
        : playlist.episodes.where((e) => e.seasonNum == activeSeason).toList();
    final heroImg = playlist.bannerUrl ?? playlist.posterUrl;
    final speed = formatTransferSpeed(playlist.combinedSpeedBytesPerSec);

    return CommonScaffold(
      title: playlist.seriesTitle,
      body: ListView(
        padding: EdgeInsets.only(
          top: context.contentTopPadding + 8,
          bottom: 24 + context.bottomInset,
        ),
        children: [
          // YouTube-style Playlist Hero Header Card
          Container(
            margin: const EdgeInsets.fromLTRB(16, 4, 16, 14),
            padding: const EdgeInsets.all(14),
            decoration: ShapeDecoration(
              shape: AppShape.lg,
              color: SurfaceLevel.card.colorOf(colorScheme),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 112,
                      child: AspectRatio(
                        aspectRatio: 16 / 9,
                        child: ClipRSuperellipse(
                          borderRadius: AppRadius.md,
                          child: _DownloadThumbnail(
                            localThumbnailPath: playlist.localThumbnailPath,
                            imageUrl: heroImg,
                            fallbackIcon: Icons.video_library_outlined,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            playlist.seriesTitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppTextStyle.title3
                                .of(context, emphasized: true),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${playlist.totalEpisodes} ${playlist.totalEpisodes == 1 ? "episode" : "episodes"} · ${playlist.completedCount} ready · ${_formatByteSize(playlist.totalDownloadedBytes)}',
                            style: AppTextStyle.caption1.of(context).copyWith(
                                  color: colorScheme.onSurfaceVariant,
                                ),
                          ),
                          if (playlist.hasActiveDownloads) ...[
                            const SizedBox(height: 6),
                            Text(
                              'Downloading ${(playlist.overallProgress * 100).toInt()}%${speed.isNotEmpty ? " · $speed" : ""}',
                              style: AppTextStyle.caption2.of(context).copyWith(
                                    color: colorScheme.primary,
                                    fontWeight: FontWeight.w600,
                                  ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
                if (!playlist.allCompleted && playlist.overallProgress > 0) ...[
                  const SizedBox(height: 12),
                  ClipRSuperellipse(
                    borderRadius: AppRadius.full,
                    child: LinearProgressIndicator(
                      value: playlist.overallProgress,
                      minHeight: 5,
                      backgroundColor: SurfaceLevel.inset.colorOf(colorScheme),
                      valueColor: AlwaysStoppedAnimation(colorScheme.primary),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        shape: AppShape.full,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () {
                        final firstPlayable = visibleEpisodes
                                .where((e) => e.isCompleted)
                                .firstOrNull ??
                            (visibleEpisodes.isNotEmpty
                                ? visibleEpisodes.first
                                : playlist.primaryPlayableEpisode);
                        _playDownloadTask(
                          context,
                          firstPlayable,
                          overrideMediaTitle: playlist.seriesTitle,
                        );
                      },
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: const Text('Play All'),
                    ),
                    if (playlist.hasActiveDownloads)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          shape: AppShape.full,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                        ),
                        onPressed: () => ref
                            .read(downloadsProvider.notifier)
                            .pauseAll(playlist.episodes.map((e) => e.id)),
                        icon: const Icon(Icons.pause_rounded, size: 18),
                        label: const Text('Pause All'),
                      )
                    else if (playlist.hasPausedOrFailedDownloads)
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          shape: AppShape.full,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                        ),
                        onPressed: () => ref
                            .read(downloadsProvider.notifier)
                            .resumeAll(playlist.episodes.map((e) => e.id)),
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: const Text('Resume All'),
                      ),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        shape: AppShape.full,
                        foregroundColor: colorScheme.error,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                      ),
                      onPressed: () async {
                        final ids = playlist.episodes.map((e) => e.id).toList();
                        await ref
                            .read(downloadsProvider.notifier)
                            .deleteAll(ids);
                        if (context.mounted) {
                          Navigator.of(context).pop();
                        }
                      },
                      icon: const Icon(Icons.delete_outline_rounded, size: 18),
                      label: const Text('Delete All'),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // Season Filter Pills when series spans multiple seasons
          if (seasons.length > 1)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _SeasonChip(
                      label: 'All Seasons',
                      selected: activeSeason == null,
                      onTap: () => setState(() => _selectedSeason = null),
                    ),
                    const SizedBox(width: 8),
                    for (final s in seasons) ...[
                      _SeasonChip(
                        label: 'Season $s',
                        selected: activeSeason == s,
                        onTap: () => setState(() => _selectedSeason = s),
                      ),
                      const SizedBox(width: 8),
                    ],
                  ],
                ),
              ),
            ),

          // Ordered Episode Rows
          for (var i = 0; i < visibleEpisodes.length; i++) ...[
            _PlaylistEpisodeTile(
              index: i + 1,
              seriesTitle: playlist.seriesTitle,
              task: visibleEpisodes[i],
            ),
            const SizedBox(height: 6),
          ],
        ],
      ),
    );
  }
}

class _SeasonChip extends StatelessWidget {
  const _SeasonChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      customBorder: AppShape.full,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
        decoration: ShapeDecoration(
          shape: AppShape.full,
          color: selected
              ? colorScheme.primary
              : SurfaceLevel.card.colorOf(colorScheme),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: selected
                ? colorScheme.onPrimary
                : colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class _PlaylistEpisodeTile extends ConsumerWidget {
  const _PlaylistEpisodeTile({
    required this.index,
    required this.seriesTitle,
    required this.task,
  });

  final int index;
  final String seriesTitle;
  final DownloadTask task;

  String get _episodeBadge {
    if (task.seasonNum != null && task.episodeNum != null) {
      return 'S${task.seasonNum} E${task.episodeNum}';
    }
    if (task.episodeNum != null) {
      return 'E${task.episodeNum}';
    }
    return '#$index';
  }

  String get _displayTitle {
    final epTitle = task.episodeTitle?.trim();
    if (epTitle != null && epTitle.isNotEmpty) return epTitle;
    return task.title;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;
    final speed = formatTransferSpeed(task.speedBytesPerSec);
    final mbTotal = (task.totalBytes / (1024 * 1024)).toStringAsFixed(1);

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16),
      decoration: ShapeDecoration(
        shape: AppShape.md,
        color: SurfaceLevel.card.colorOf(colorScheme),
      ),
      child: InkWell(
        customBorder: AppShape.md,
        onTap: () => _playDownloadTask(
          context,
          task,
          overrideMediaTitle: seriesTitle,
        ),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              SizedBox(
                width: 34,
                child: Text(
                  '$index',
                  textAlign: TextAlign.center,
                  style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontFamily: 'JetBrainsMono',
                      ),
                ),
              ),
              SizedBox(
                width: 96,
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: ClipRSuperellipse(
                    borderRadius: AppRadius.sm,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _DownloadThumbnail(
                          localThumbnailPath: task.localThumbnailPath,
                          imageUrl: task.bannerUrl ?? task.posterUrl,
                          fallbackIcon: Icons.play_circle_outline_rounded,
                        ),
                        Positioned(
                          bottom: 3,
                          right: 3,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 1.5,
                            ),
                            decoration: ShapeDecoration(
                              shape: AppShape.xs,
                              color: Colors.black.withValues(alpha: 0.8),
                            ),
                            child: Text(
                              _episodeBadge,
                              style: const TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                                fontFamily: 'JetBrainsMono',
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _displayTitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppTextStyle.subheadline
                          .of(context, emphasized: true)
                          .copyWith(fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    if (task.isDownloading)
                      Text(
                        '${(task.progress * 100).toInt()}%${speed.isNotEmpty ? " · $speed" : ""}',
                        style: AppTextStyle.caption2.of(context).copyWith(
                              color: colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                      )
                    else if (task.isQueued)
                      Text(
                        'Queued',
                        style: AppTextStyle.caption2.of(context).copyWith(
                              color: colorScheme.onSurfaceVariant,
                              fontWeight: FontWeight.w500,
                            ),
                      )
                    else if (task.isPaused)
                      Text(
                        'Paused · ${(task.progress * 100).toInt()}%',
                        style: AppTextStyle.caption2.of(context).copyWith(
                              color: colorScheme.tertiary,
                            ),
                      )
                    else if (task.isFailed)
                      Text(
                        'Failed',
                        style: AppTextStyle.caption2.of(context).copyWith(
                              color: colorScheme.error,
                            ),
                      )
                    else
                      Text(
                        mbTotal,
                        style: AppTextStyle.caption2.of(context).copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                      ),
                    if (task.isDownloading || task.isPaused) ...[
                      const SizedBox(height: 5),
                      ClipRSuperellipse(
                        borderRadius: AppRadius.full,
                        child: LinearProgressIndicator(
                          value: task.progress > 0 ? task.progress : null,
                          minHeight: 3,
                          backgroundColor: SurfaceLevel.inset.colorOf(colorScheme),
                          valueColor:
                              AlwaysStoppedAnimation(colorScheme.primary),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),
              if (task.isDownloading || task.isQueued)
                IconButton(
                  tooltip: 'Pause episode',
                  onPressed: () => ref
                      .read(downloadsProvider.notifier)
                      .togglePause(task.id),
                  icon: Icon(Icons.pause_rounded,
                      color: task.isQueued
                          ? colorScheme.onSurfaceVariant
                          : colorScheme.primary,
                      size: 20),
                )
              else if (task.isPaused)
                IconButton(
                  tooltip: 'Resume episode',
                  onPressed: () => ref
                      .read(downloadsProvider.notifier)
                      .togglePause(task.id),
                  icon: Icon(Icons.play_arrow_rounded,
                      color: colorScheme.tertiary, size: 22),
                )
              else if (task.isFailed)
                IconButton(
                  tooltip: 'Retry episode',
                  onPressed: () => ref
                      .read(downloadsProvider.notifier)
                      .resumeDownload(task.id),
                  icon: Icon(Icons.refresh_rounded,
                      color: colorScheme.error, size: 20),
                ),
              IconButton(
                tooltip: 'Delete episode',
                onPressed: () =>
                    ref.read(downloadsProvider.notifier).cancelTask(task.id),
                icon: Icon(Icons.delete_outline_rounded,
                    color: colorScheme.error, size: 20),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DownloadTaskCard extends ConsumerWidget {
  const _DownloadTaskCard({required this.task});

  final DownloadTask task;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;

    final mbTotal = (task.totalBytes / (1024 * 1024)).toStringAsFixed(1);
    final speed = formatTransferSpeed(task.speedBytesPerSec);
    final imageUrl = task.bannerUrl ?? task.posterUrl;

    return InkWell(
      onTap: () => _playDownloadTask(context, task),
      customBorder: AppShape.sm,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 1. 16:9 Thumbnail with Duration / Quality Badge
            SizedBox(
              width: 126,
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: ClipRSuperellipse(
                  borderRadius: AppRadius.sm,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _DownloadThumbnail(
                        localThumbnailPath: task.localThumbnailPath,
                        imageUrl: imageUrl,
                        fallbackIcon: Icons.movie_outlined,
                      ),
                      if ((task.duration != null &&
                              task.duration!.isNotEmpty) ||
                          task.isCompleted)
                        Positioned(
                          bottom: 4,
                          right: 4,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            decoration: ShapeDecoration(
                              shape: AppShape.xs,
                              color: Colors.black.withValues(alpha: 0.8),
                            ),
                            child: Text(
                              task.duration != null && task.duration!.isNotEmpty
                                  ? task.duration!
                                  : '$mbTotal MB',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                                fontFamily: 'JetBrainsMono',
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 12),

            // 2. Middle Details Column (Title, Channel, Status)
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 1),
                  Text(
                    task.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.subheadline
                        .of(context, emphasized: true)
                        .copyWith(
                          fontSize: 13.5,
                          height: 1.25,
                        ),
                  ),
                  const SizedBox(height: 4),
                  if (task.isDownloading)
                    Text(
                      '${(task.progress * 100).toInt()}%${speed.isNotEmpty ? " · $speed" : ""}',
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                    )
                  else if (task.isQueued)
                    Text(
                      'Queued',
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w500,
                          ),
                    )
                  else if (task.isPaused)
                    Text(
                      'Paused · ${(task.progress * 100).toInt()}%',
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.tertiary,
                            fontWeight: FontWeight.w600,
                          ),
                    )
                  else if (task.isFailed)
                    Text(
                      'Failed',
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.error,
                            fontWeight: FontWeight.w600,
                          ),
                    )
                  else
                    Text(
                      '$mbTotal MB',
                      style: AppTextStyle.caption2.of(context).copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),

            // 3. Trailing Action Buttons
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (task.isDownloading) ...[
                  IconButton(
                    tooltip: 'Pause download',
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .togglePause(task.id),
                    icon: SizedBox(
                      width: 28,
                      height: 28,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          CircularProgressIndicator(
                            value: task.progress > 0 ? task.progress : null,
                            strokeWidth: 2.2,
                            color: colorScheme.primary,
                            backgroundColor:
                                colorScheme.primary.withValues(alpha: 0.2),
                          ),
                          Icon(
                            Icons.pause,
                            size: 14,
                            color: colorScheme.primary,
                          ),
                        ],
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Cancel download',
                    icon: Icon(
                      Icons.close,
                      color: colorScheme.error,
                      size: 20,
                    ),
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .cancelTask(task.id),
                  ),
                ] else if (task.isQueued) ...[
                  IconButton(
                    tooltip: 'Pause download',
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .togglePause(task.id),
                    icon: Icon(
                      Icons.pause_rounded,
                      color: colorScheme.onSurfaceVariant,
                      size: 22,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Cancel download',
                    icon: Icon(
                      Icons.close,
                      color: colorScheme.error,
                      size: 20,
                    ),
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .cancelTask(task.id),
                  ),
                ] else if (task.isPaused) ...[
                  IconButton(
                    tooltip: 'Resume download',
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .togglePause(task.id),
                    icon: Icon(
                      Icons.play_arrow,
                      color: colorScheme.tertiary,
                      size: 24,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Cancel download',
                    icon: Icon(
                      Icons.close,
                      color: colorScheme.error,
                      size: 20,
                    ),
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .cancelTask(task.id),
                  ),
                ] else if (task.isFailed) ...[
                  IconButton(
                    tooltip: 'Retry download',
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .resumeDownload(task.id),
                    icon: Icon(
                      Icons.refresh,
                      color: colorScheme.error,
                      size: 22,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Remove',
                    icon: Icon(
                      Icons.close,
                      color: colorScheme.onSurfaceVariant,
                      size: 20,
                    ),
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .cancelTask(task.id),
                  ),
                ] else ...[
                  IconButton(
                    tooltip: 'Delete downloaded file',
                    icon: Icon(
                      Icons.delete_outline,
                      color: colorScheme.error,
                      size: 20,
                    ),
                    onPressed: () => ref
                        .read(downloadsProvider.notifier)
                        .cancelTask(task.id),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}
