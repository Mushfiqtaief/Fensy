import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/dashboard/style.dart';
import 'package:fensy/views/player/watch_view.dart';

class MiniPlayerDock extends ConsumerWidget {
  const MiniPlayerDock({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Only render when there is active media and minimized state is active
    final isMinimized = ref.watch(
      playbackProvider.select((s) => s.mediaUrl != null && s.isMinimized),
    );
    final mediaUrl = ref.watch(playbackProvider.select((s) => s.mediaUrl ?? ''));

    return AnimatedSwitcher(
      duration: context.motionDuration(kMotionMedium),
      switchInCurve: kEaseOutStrong,
      switchOutCurve: kEaseInFast,
      transitionBuilder: (child, animation) {
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: animation.drive(
              Tween(begin: const Offset(0, 0.25), end: Offset.zero),
            ),
            child: child,
          ),
        );
      },
      child: !isMinimized
          ? const SizedBox.shrink(key: ValueKey('mini-player-hidden'))
          : _buildDock(context, ref, mediaUrl),
    );
  }

  Widget _buildDock(BuildContext context, WidgetRef ref, String mediaUrl) {
    final notifier = ref.read(playbackProvider.notifier);
    final title = ref.watch(playbackProvider.select((s) => s.title));
    final isBuffering = ref.watch(playbackProvider.select((s) => s.isBuffering));
    final isPlaying = ref.watch(playbackProvider.select((s) => s.isPlaying));
    final volume = ref.watch(playbackProvider.select((s) => s.volume));
    final mediaItem = ref.watch(playbackProvider.select((s) => s.mediaItem));

    final colorScheme = Theme.of(context).colorScheme;

    return Dismissible(
      key: ValueKey(mediaUrl),
      direction: DismissDirection.horizontal,
      onDismissed: (_) => notifier.closePlayer(),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () {
            notifier.restore();
            if (mediaItem != null) {
              WatchView.push(context, mediaItem);
            }
          },
          child: LiquidGlassBox(
            height: 64,
            borderRadius: AppRadius.lg,
            shadows: DashboardShadows.e2(context),
            child: Stack(
              children: [
                // Main Row Content
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  child: Row(
                    children: [
                      // Mini 16:9 Video Texture isolated in RepaintBoundary
                      RepaintBoundary(
                        child: ClipRSuperellipse(
                          borderRadius: AppRadius.sm,
                          child: AspectRatio(
                            aspectRatio: 16 / 9,
                            child: Container(
                              color: Colors.black,
                              child: notifier.videoController != null
                                ? Video(
                                    controller: notifier.videoController!,
                                    controls: NoVideoControls,
                                    subtitleViewConfiguration:
                                        const SubtitleViewConfiguration(
                                      visible: false,
                                    ),
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),

                    // Title & optional buffering status
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title ?? 'Streaming',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTextStyle.subheadline
                                .of(context, emphasized: true),
                          ),
                          if (isBuffering) ...[
                            const SizedBox(height: 2),
                            Text(
                              'Buffering...',
                              maxLines: 1,
                              style: AppTextStyle.caption2
                                  .of(context)
                                  .copyWith(color: colorScheme.onSurfaceVariant),
                            ),
                          ],
                        ],
                      ),
                    ),

                    // Mute/Unmute Action
                    IconButton(
                      tooltip: volume > 0 ? 'Mute' : 'Unmute',
                      icon: Icon(
                        volume > 0
                            ? Icons.volume_up
                            : Icons.volume_off,
                        color: colorScheme.onSurfaceVariant,
                        size: 20,
                      ),
                      onPressed: () {
                        if (volume > 0) {
                          notifier.setVolume(0.0);
                        } else {
                          notifier.setVolume(100.0);
                        }
                      },
                    ),

                    // Play/Pause Action
                    IconButton(
                      tooltip: isPlaying ? 'Pause' : 'Play',
                      icon: Icon(
                        isPlaying
                            ? Icons.pause
                            : Icons.play_arrow,
                        color: colorScheme.onSurface,
                        size: 26,
                      ),
                      onPressed: () => notifier.togglePlayPause(),
                    ),

                    // Close Action
                    IconButton(
                      tooltip: 'Close mini player',
                      icon: GlyphIcon(
                        AppGlyphs.close,
                        color: colorScheme.onSurfaceVariant,
                        size: 18,
                      ),
                      onPressed: () => notifier.closePlayer(),
                    ),
                  ],
                ),
              ),

              // Hairline 2-Layer Scrub & Buffer Progress Indicator along the bottom
              const Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _MiniPlayerProgressBar(),
              ),
            ],
          ),
        ),
        ),
      ),
    );
  }
}

class _MiniPlayerProgressBar extends ConsumerWidget {
  const _MiniPlayerProgressBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final progress = ref.watch(playbackProvider.select((s) {
      if (s.duration.inMilliseconds <= 0) return 0.0;
      return (s.position.inMilliseconds / s.duration.inMilliseconds).clamp(0.0, 1.0);
    }));
    final bufferProgress = ref.watch(playbackProvider.select((s) {
      if (s.duration.inMilliseconds <= 0) return 0.0;
      return (s.buffer.inMilliseconds / s.duration.inMilliseconds)
          .clamp(0.0, 1.0);
    }));

    final colorScheme = Theme.of(context).colorScheme;

    return RepaintBoundary(
      child: SizedBox(
        height: 2.5,
        child: Stack(
          children: [
            LinearProgressIndicator(
              value: bufferProgress,
              backgroundColor: Colors.transparent,
              valueColor: AlwaysStoppedAnimation(
                colorScheme.onSurface.withValues(alpha: 0.22),
              ),
            ),
            LinearProgressIndicator(
              value: progress,
              backgroundColor: Colors.transparent,
              valueColor: AlwaysStoppedAnimation(colorScheme.primary),
            ),
          ],
        ),
      ),
    );
  }
}
