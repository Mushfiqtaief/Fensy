import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:fensy/catalog/media_badge_formatter.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/library/widgets/desktop_horizontal_rail.dart';
import 'package:fensy/widgets/media_card.dart';

class HomePopularCarousel extends StatefulWidget {
  const HomePopularCarousel({
    super.key,
    required this.title,
    required this.items,
    required this.onTap,
    this.desktopHorizontalPadding = 28,
    this.desktopCardWidth = 180,
  });

  final String title;
  final List<MediaItem> items;
  final ValueChanged<MediaItem> onTap;
  final double desktopHorizontalPadding;
  final double desktopCardWidth;

  @override
  State<HomePopularCarousel> createState() => _HomePopularCarouselState();
}

class _HomePopularCarouselState extends State<HomePopularCarousel> {
  late PageController _pageController;
  late int _initialPage;

  @override
  void initState() {
    super.initState();
    _initialPage = widget.items.length >= 3 ? 1 : 0;
    _pageController = PageController(
      viewportFraction: 0.44,
      initialPage: _initialPage,
    );
  }

  @override
  void didUpdateWidget(covariant HomePopularCarousel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.items.length != widget.items.length && widget.items.isNotEmpty) {
      final target = _initialPage.clamp(0, widget.items.length - 1);
      if (_pageController.hasClients && _pageController.position.hasContentDimensions) {
        final current = (_pageController.page ?? _initialPage.toDouble())
            .round()
            .clamp(0, widget.items.length - 1);
        if (current != target) {
          _pageController.jumpToPage(current);
        }
      }
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  double get _currentPage {
    if (_pageController.hasClients &&
        _pageController.position.hasContentDimensions) {
      return _pageController.page ?? _initialPage.toDouble();
    }
    return _initialPage.toDouble();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) {
      return const SizedBox.shrink();
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= 720;

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                isDesktop ? widget.desktopHorizontalPadding : 20,
                6,
                isDesktop ? widget.desktopHorizontalPadding : 20,
                12,
              ),
              child: Text(
                widget.title,
                style: AppTextStyle.title3.of(context, emphasized: true),
              ),
            ),
            if (isDesktop)
              DesktopHorizontalRail(
                height: (widget.desktopCardWidth * 1.5) + 12,
                itemCount: widget.items.length,
                horizontalPadding: widget.desktopHorizontalPadding,
                itemSpacing: 16,
                itemBuilder: (context, index) {
                  final item = widget.items[index];
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: SizedBox(
                      width: widget.desktopCardWidth,
                      child: MediaCard(
                        item: item,
                        onTap: () => widget.onTap(item),
                      ),
                    ),
                  );
                },
              )
            else
              SizedBox(
                height: 268,
                child: PageView.builder(
                  controller: _pageController,
                  clipBehavior: Clip.none,
                  itemCount: widget.items.length,
                  itemBuilder: (context, index) {
                    final item = widget.items[index];
                    return AnimatedBuilder(
                      animation: _pageController,
                      builder: (context, child) {
                        final dist =
                            (_currentPage - index).abs().clamp(0.0, 1.0);
                        final scale = lerpDouble(1.0, 0.84, dist)!;
                        final yOffset = lerpDouble(0.0, 12.0, dist)!;

                        return Transform.translate(
                          offset: Offset(0, yOffset),
                          child: Transform.scale(
                            scale: scale,
                            alignment: Alignment.center,
                            child: child,
                          ),
                        );
                      },
                      child: RepaintBoundary(
                        child: _CarouselPosterTile(
                          item: item,
                          onTap: () => widget.onTap(item),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}

class _CarouselPosterTile extends StatelessWidget {
  const _CarouselPosterTile({
    required this.item,
    required this.onTap,
  });

  final MediaItem item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final hasPoster =
        item.posterUrl != null && item.posterUrl!.trim().isNotEmpty;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      child: Center(
        child: AspectRatio(
          aspectRatio: 2 / 3,
          child: Material(
            color: Colors.transparent,
            shape: AppShape.md,
            child: InkWell(
              onTap: onTap,
              customBorder: AppShape.md,
              child: Container(
                decoration: ShapeDecoration(
                  shape: AppShape.md,
                  color: SurfaceLevel.card.colorOf(colorScheme),
                  shadows: DashboardShadows.e2(context),
                ),
                clipBehavior: Clip.antiAlias,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (hasPoster)
                      CachedThumbnailImage(
                        url: item.posterUrl!.trim(),
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        cacheWidth: 480,
                        errorBuilder: (_) => _PosterFallback(colorScheme: colorScheme),
                        placeholderBuilder: (_) =>
                            _PosterFallback(colorScheme: colorScheme),
                      )
                    else
                      _PosterFallback(colorScheme: colorScheme),
                    const Positioned.fill(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.transparent,
                              Color(0x40000000),
                              Color(0xD9000000),
                            ],
                            stops: [0.52, 0.74, 1.0],
                          ),
                        ),
                      ),
                    ),
                    if (MediaBadgeFormatter.parse(item.quality).posterStamp
                        case final stamp?)
                      Positioned(
                        top: 10,
                        right: 10,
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
                      left: 12,
                      right: 12,
                      bottom: 12,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppTextStyle.subheadline
                                .of(context, emphasized: true)
                                .copyWith(color: Colors.white),
                          ),
                          if (item.year != null && item.year!.trim().isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              item.year!.trim(),
                              style: AppTextStyle.caption2.of(context).copyWith(
                                    color: Colors.white70,
                                    fontFamily: 'JetBrainsMono',
                                  ),
                            ),
                          ],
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

class _PosterFallback extends StatelessWidget {
  const _PosterFallback({required this.colorScheme});

  final ColorScheme colorScheme;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: SurfaceLevel.block.colorOf(colorScheme),
      child: Center(
        child: Icon(
          Icons.movie_outlined,
          size: 32,
          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
        ),
      ),
    );
  }
}
