import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fensy/catalog/media_badge_formatter.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/downloads/downloads_state.dart';

class MediaCard extends ConsumerStatefulWidget {
  final MediaItem item;
  final VoidCallback onTap;
  final double aspectRatio;

  const MediaCard({
    super.key,
    required this.item,
    required this.onTap,
    this.aspectRatio = 2 / 3,
  });

  @override
  ConsumerState<MediaCard> createState() => _MediaCardState();
}

class _MediaCardState extends ConsumerState<MediaCard> {
  bool _isHovered = false;
  bool _isFocused = false;
  bool _isPressed = false;

  static const _posterGradient = BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [
        Colors.transparent,
        Color(0x33000000),
        Color(0xD9000000),
      ],
      stops: [0.5, 0.7, 1.0],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final cardColor = SurfaceLevel.card.colorOf(colorScheme);
    final (isDownloaded, localThumbPath) = ref.watch(
      downloadMediaStatusProvider(widget.item.id),
    );
    final hasLocalThumb =
        localThumbPath != null && localThumbPath.isNotEmpty;

    final isActive = _isHovered || _isFocused;
    final scale = _isPressed ? 0.97 : (isActive ? 1.02 : 1.0);

    return RepaintBoundary(
      child: Focus(
        onFocusChange: (focused) {
          if (mounted && _isFocused != focused) {
            setState(() => _isFocused = focused);
          }
        },
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) {
            if (mounted && !_isHovered) setState(() => _isHovered = true);
          },
          onExit: (_) {
            if (mounted && _isHovered) setState(() => _isHovered = false);
          },
          child: Listener(
            onPointerDown: (_) {
              if (mounted && !_isPressed) setState(() => _isPressed = true);
            },
            onPointerUp: (_) {
              if (mounted && _isPressed) setState(() => _isPressed = false);
            },
            onPointerCancel: (_) {
              if (mounted && _isPressed) setState(() => _isPressed = false);
            },
            child: AnimatedScale(
              scale: scale,
              duration: context.motionDuration(kMotionFast),
              curve: kEaseOutStrong,
              child: InkWell(
                onTap: widget.onTap,
                customBorder: AppShape.md,
                child: Container(
                  decoration: ShapeDecoration(
                    shape: AppShape.md,
                    color: cardColor,
                    shadows: DashboardShadows.e1(context),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: AspectRatio(
                    aspectRatio: widget.aspectRatio,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                      if (hasLocalThumb)
                        Image.file(
                          File(localThumbPath),
                          fit: widget.item.type == MediaType.live
                              ? BoxFit.contain
                              : BoxFit.cover,
                          alignment: widget.item.type == MediaType.live
                              ? Alignment.center
                              : Alignment.topCenter,
                          cacheWidth: 480,
                          errorBuilder: (_, __, ___) => _buildFallback(context),
                        )
                    else if (widget.item.posterUrl != null &&
                        widget.item.posterUrl!.isNotEmpty)
                      widget.item.type == MediaType.live
                          ? Container(
                              color: SurfaceLevel.block.colorOf(colorScheme),
                              padding: const EdgeInsets.fromLTRB(12, 12, 12, 42),
                              child: CachedThumbnailImage(
                                url: widget.item.posterUrl!,
                                fit: BoxFit.contain,
                                alignment: Alignment.center,
                                cacheWidth: 480,
                                errorBuilder: _buildFallback,
                                placeholderBuilder: _buildPlaceholder,
                              ),
                            )
                          : CachedThumbnailImage(
                              url: widget.item.posterUrl!,
                              fit: BoxFit.cover,
                              alignment: Alignment.topCenter,
                              cacheWidth: 480,
                              errorBuilder: _buildFallback,
                              placeholderBuilder: _buildPlaceholder,
                            )
                    else
                      _buildFallback(context),

                  Positioned.fill(
                    child: const DecoratedBox(
                      decoration: _posterGradient,
                    ),
                  ),

                  if (isDownloaded)
                    Positioned(
                      top: 8,
                      left: 8,
                      child: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: ShapeDecoration(
                          shape: AppShape.xs,
                          color: colorScheme.primary,
                        ),
                        child: const Icon(
                          Icons.download_done,
                          color: Colors.white,
                          size: 13,
                        ),
                      ),
                    )
                  else if (widget.item.alternateSources.length > 1)
                    Positioned(
                      top: 8,
                      left: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2.5,
                        ),
                        decoration: ShapeDecoration(
                          shape: AppShape.xs,
                          color: colorScheme.primary.withValues(alpha: 0.85),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.layers_rounded,
                              color: Colors.white,
                              size: 11,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              '${widget.item.alternateSources.length}',
                              style: AppTextStyle.caption2
                                  .of(context, emphasized: true)
                                  .copyWith(
                                    color: Colors.white,
                                    fontSize: 9.5,
                                    fontFamily: 'JetBrainsMono',
                                  ),
                            ),
                          ],
                        ),
                      ),
                    ),

                  if (MediaBadgeFormatter.parse(widget.item.quality)
                          .posterStamp
                      case final stamp?)
                    Positioned(
                      top: 8,
                      right: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: ShapeDecoration(
                          shape: AppShape.xs,
                          color: Colors.black.withValues(alpha: 0.60),
                        ),
                        child: Text(
                          stamp,
                          style: AppTextStyle.caption2
                              .of(context, emphasized: true)
                              .copyWith(
                                color: Colors.white.withValues(alpha: 0.92),
                                fontSize: 9.5,
                                fontFamily: 'JetBrainsMono',
                                letterSpacing: 0.4,
                              ),
                        ),
                      ),
                    ),

                    Positioned(
                      left: 10,
                      right: 10,
                      bottom: 10,
                      child: Text(
                        widget.item.title,
                        style: AppTextStyle.subheadline
                            .of(context, emphasized: true)
                            .copyWith(color: Colors.white),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),

                    if (isActive)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: Container(
                            decoration: ShapeDecoration(
                              shape: AppShape.md.copyWith(
                                side: BorderSide(
                                  color: colorScheme.primary
                                      .withValues(alpha: 0.65),
                                  width: 1.5,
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
          ),
        ),
      ),
    ),
  ),
  );
}

  Widget _buildPlaceholder(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      color: SurfaceLevel.block.colorOf(colorScheme),
      child: Center(
        child: Icon(
          Icons.movie_outlined,
          size: 26,
          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.35),
        ),
      ),
    );
  }

  Widget _buildFallback(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      color: SurfaceLevel.block.colorOf(colorScheme),
      child: Center(
        child: Icon(
          Icons.movie_outlined,
          size: 36,
          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
        ),
      ),
    );
  }
}
