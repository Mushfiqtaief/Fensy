import 'dart:math' as math;
import 'dart:ui' show ImageFilter, PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fensy/catalog/media_badge_formatter.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';

class HomeHeroBanner extends ConsumerStatefulWidget {
  const HomeHeroBanner({
    super.key,
    required this.items,
    required this.onPlay,
    this.topSafePadding = 0,
    this.horizontalGutter = 28,
  });

  static double computeHeight({
    required double maxWidth,
    required double screenHeight,
  }) {
    final isDesktop = maxWidth >= 720;
    return isDesktop
        ? (maxWidth * 0.21).clamp(420.0, 480.0)
        : (screenHeight * 0.56).clamp(400.0, 510.0);
  }

  final List<MediaItem> items;
  final ValueChanged<MediaItem> onPlay;
  final double topSafePadding;
  final double horizontalGutter;

  @override
  ConsumerState<HomeHeroBanner> createState() => _HomeHeroBannerState();
}

class _HeroDragScrollBehavior extends MaterialScrollBehavior {
  const _HeroDragScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };
}

class _HomeHeroBannerState extends ConsumerState<HomeHeroBanner> {
  final PageController _pageController = PageController();
  int _currentPage = 0;

  @override
  void didUpdateWidget(covariant HomeHeroBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.items.isNotEmpty && _currentPage >= widget.items.length) {
      _currentPage = 0;
      if (_pageController.hasClients) {
        _pageController.jumpToPage(0);
      }
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _goToPage(int index) {
    if (!_pageController.hasClients ||
        index < 0 ||
        index >= widget.items.length) {
      return;
    }
    _pageController.animateToPage(
      index,
      duration: context.motionDuration(kMotionMedium),
      curve: kEaseOutStrong,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    final colorScheme = Theme.of(context).colorScheme;
    final screenHeight = MediaQuery.sizeOf(context).height;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= 720;
        final heroHeight = HomeHeroBanner.computeHeight(
          maxWidth: constraints.maxWidth,
          screenHeight: screenHeight,
        );
        final activeIndex = _currentPage.clamp(0, widget.items.length - 1);
        final arrowInset = 12.0;
        final arrowTop = widget.topSafePadding +
            ((heroHeight - widget.topSafePadding - 44) * 0.45);

        return SizedBox(
          height: heroHeight,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ScrollConfiguration(
                behavior: const _HeroDragScrollBehavior(),
                child: PageView.builder(
                  controller: _pageController,
                  itemCount: widget.items.length,
                  onPageChanged: (index) {
                    if (_currentPage != index) {
                      setState(() => _currentPage = index);
                    }
                  },
                  itemBuilder: (context, index) {
                    final slideItem = widget.items[index];
                    return _HeroSpotlightSlide(
                      key: ValueKey('hero_slide_${slideItem.pluginId ?? ''}_${slideItem.id}'),
                      item: slideItem,
                      isActiveSlide: index == activeIndex,
                      isDesktop: isDesktop,
                      slideWidth: constraints.maxWidth,
                      topSafePadding: widget.topSafePadding,
                      horizontalGutter: widget.horizontalGutter,
                      onPlay: () => widget.onPlay(slideItem),
                    );
                  },
                ),
              ),
              if (widget.items.length > 1)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 6,
                  child: IgnorePointer(
                    ignoring: !isDesktop,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        for (var i = 0; i < widget.items.length; i++)
                          GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _goToPage(i),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 3,
                                vertical: 4,
                              ),
                              child: AnimatedContainer(
                                duration: context.motionDuration(kMotionFast),
                                curve: kEaseOutStrong,
                                width: i == activeIndex ? 18 : 6,
                                height: 5,
                                decoration: ShapeDecoration(
                                  shape: AppShape.full,
                                  color: i == activeIndex
                                      ? colorScheme.primary
                                      : colorScheme.onSurface
                                          .withValues(alpha: 0.30),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              if (isDesktop && widget.items.length > 1 && activeIndex > 0)
                Positioned(
                  left: arrowInset,
                  top: arrowTop,
                  child: _FrostedHeroAction(
                    buttonKey: const ValueKey('hero_prev_button'),
                    tooltip: 'Previous spotlight',
                    icon: Icons.chevron_left_rounded,
                    iconColor: colorScheme.onSurface,
                    onTap: () => _goToPage(activeIndex - 1),
                  ),
                ),
              if (isDesktop &&
                  widget.items.length > 1 &&
                  activeIndex < widget.items.length - 1)
                Positioned(
                  right: arrowInset,
                  top: arrowTop,
                  child: _FrostedHeroAction(
                    buttonKey: const ValueKey('hero_next_button'),
                    tooltip: 'Next spotlight',
                    icon: Icons.chevron_right_rounded,
                    iconColor: colorScheme.onSurface,
                    onTap: () => _goToPage(activeIndex + 1),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _HeroSpotlightSlide extends ConsumerStatefulWidget {
  const _HeroSpotlightSlide({
    super.key,
    required this.item,
    required this.isActiveSlide,
    required this.isDesktop,
    required this.slideWidth,
    required this.topSafePadding,
    required this.horizontalGutter,
    required this.onPlay,
  });

  final MediaItem item;
  final bool isActiveSlide;
  final bool isDesktop;
  final double slideWidth;
  final double topSafePadding;
  final double horizontalGutter;
  final VoidCallback onPlay;

  @override
  ConsumerState<_HeroSpotlightSlide> createState() =>
      _HeroSpotlightSlideState();
}

class _HeroSpotlightSlideState extends ConsumerState<_HeroSpotlightSlide> {
  bool _playPressed = false;

  List<String> _parseGenres(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const [];
    final seen = <String>{};
    final out = <String>[];
    for (final part in raw.split(RegExp(r'[,/|•·]+'))) {
      final clean = part.trim();
      if (clean.isEmpty) continue;
      final key = clean.toLowerCase();
      if (seen.add(key)) {
        out.add(clean);
        if (out.length >= 4) break;
      }
    }
    return out;
  }

  String _primaryBadge(MediaItem item) {
    final badge = MediaBadgeFormatter.parse(item.quality, title: item.title);
    if (badge.heroPill != null) {
      return badge.heroPill!;
    }
    if (item.year != null && item.year!.trim().isNotEmpty) {
      return item.year!.trim();
    }
    return switch (item.type) {
      MediaType.series => 'Series',
      MediaType.live => 'Live',
      _ => 'Featured',
    };
  }

  String? _secondaryMeta(MediaItem item, String primaryBadge) {
    final parts = <String>[];
    final year = item.year?.trim() ?? '';
    if (year.isNotEmpty && year != primaryBadge) {
      parts.add(year);
    }
    if (item.rating != null && item.rating! > 0) {
      parts.add('★ ${item.rating!.toStringAsFixed(1)}');
    }
    final duration = item.duration?.trim() ?? '';
    if (duration.isNotEmpty) {
      parts.add(duration);
    }
    return parts.isEmpty ? null : parts.join('  •  ');
  }

  void _showMediaInfoSheet(BuildContext context, MediaItem item) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (sheetCtx) => _HeroInfoSheet(
        item: item,
        genres: _parseGenres(item.genres),
        onWatch: () {
          Navigator.of(sheetCtx).pop();
          widget.onPlay();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final pageColor = SurfaceLevel.page.colorOf(colorScheme);
    final item = widget.item;
    final isDesktop = widget.isDesktop;
    final rawBanner = item.bannerUrl?.trim();
    final rawPoster = item.posterUrl?.trim();
    final hasBanner = rawBanner != null && rawBanner.isNotEmpty;
    final hasPoster = rawPoster != null && rawPoster.isNotEmpty;
    final hasDistinctWideBanner = hasBanner && rawBanner != rawPoster;
    final imageUrl = hasBanner ? rawBanner : (hasPoster ? rawPoster : null);
    final showcasePosterUrl = hasPoster ? rawPoster : imageUrl;

    final isFavorite = ref.watch(
      favoritesProvider.select(
        (_) => ref.read(favoritesProvider.notifier).isFavorite(
              item.id,
              item: item,
            ),
      ),
    );

    final badge = _primaryBadge(item);
    final secondaryMeta = _secondaryMeta(item, badge);
    final synopsis = item.synopsis?.trim() ?? '';

    Widget buildHeroBackdrop() {
      if (imageUrl == null) {
        return _HeroFallbackSurface(
          colorScheme: colorScheme,
          pageColor: pageColor,
        );
      }
      if (isDesktop && !hasDistinctWideBanner) {
        // Portrait 2:3 posters stretched across ultrawide screens crop only
        // the top ~15%; render a soft ambient glow backdrop instead and show
        // the sharp poster card in the foreground showcase slot.
        return ClipRect(
          child: Transform.scale(
            scale: 1.12,
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 34, sigmaY: 34),
              child: Opacity(
                opacity: 0.72,
                child: CachedThumbnailImage(
                  url: imageUrl,
                  fit: BoxFit.cover,
                  alignment: Alignment.center,
                  cacheWidth: 720,
                  errorBuilder: (_) => _HeroFallbackSurface(
                    colorScheme: colorScheme,
                    pageColor: pageColor,
                  ),
                  placeholderBuilder: (_) => _HeroFallbackSurface(
                    colorScheme: colorScheme,
                    pageColor: pageColor,
                  ),
                ),
              ),
            ),
          ),
        );
      }
      return CachedThumbnailImage(
        url: imageUrl,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        cacheWidth: isDesktop ? 1600 : 1080,
        errorBuilder: (_) => _HeroFallbackSurface(
          colorScheme: colorScheme,
          pageColor: pageColor,
        ),
        placeholderBuilder: (_) => _HeroFallbackSurface(
          colorScheme: colorScheme,
          pageColor: pageColor,
        ),
      );
    }

    Widget buildSpotlightTextCluster() {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Tooltip(
                message: 'Play ${item.title}',
                child: Semantics(
                  button: true,
                  label: 'Play ${item.title}',
                  child: Listener(
                    onPointerDown: (_) {
                      if (!_playPressed) {
                        setState(() => _playPressed = true);
                      }
                    },
                    onPointerUp: (_) {
                      if (_playPressed) {
                        setState(() => _playPressed = false);
                      }
                    },
                    onPointerCancel: (_) {
                      if (_playPressed) {
                        setState(() => _playPressed = false);
                      }
                    },
                    child: AnimatedScale(
                      scale: _playPressed ? 0.92 : 1.0,
                      duration: context.motionDuration(kMotionFast),
                      curve: kEaseOutStrong,
                      child: Material(
                        color: Colors.transparent,
                        shape: AppShape.circle,
                        child: InkWell(
                          key: widget.isActiveSlide
                              ? const ValueKey('hero_play_button')
                              : null,
                          customBorder: AppShape.circle,
                          onTap: () {
                            HapticFeedback.mediumImpact();
                            widget.onPlay();
                          },
                          child: Ink(
                            width: 58,
                            height: 58,
                            decoration: ShapeDecoration(
                              shape: AppShape.circle,
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  colorScheme.primary,
                                  colorScheme.tertiary,
                                ],
                              ),
                              shadows: [
                                BoxShadow(
                                  color: colorScheme.primary
                                      .withValues(alpha: 0.45),
                                  blurRadius: 22,
                                  offset: const Offset(0, 6),
                                ),
                              ],
                            ),
                            child: Center(
                              child: Icon(
                                Icons.play_arrow_rounded,
                                size: 34,
                                color: colorScheme.onPrimary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: (isDesktop
                              ? AppTextStyle.title1
                              : AppTextStyle.title2)
                          .of(context, emphasized: true)
                          .copyWith(
                            color: colorScheme.onSurface,
                            height: 1.12,
                          ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 3,
                          ),
                          decoration: ShapeDecoration(
                            shape: AppShape.full,
                            color: colorScheme.primary,
                          ),
                          child: Text(
                            badge,
                            style: AppTextStyle.caption2
                                .of(context, emphasized: true)
                                .copyWith(
                                  color: colorScheme.onPrimary,
                                  fontSize: 11,
                                  letterSpacing: 0.3,
                                ),
                          ),
                        ),
                        if (secondaryMeta != null)
                          Text(
                            secondaryMeta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTextStyle.caption1.of(context).copyWith(
                                  color: colorScheme.onSurface
                                      .withValues(alpha: 0.74),
                                  fontFamily: 'JetBrainsMono',
                                ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (synopsis.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              synopsis,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppTextStyle.footnote.of(context).copyWith(
                    color: colorScheme.onSurface.withValues(alpha: 0.80),
                    height: 1.4,
                  ),
            ),
          ],
          if (isDesktop) ...[
            const SizedBox(height: 14),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _FrostedHeroAction(
                  buttonKey: widget.isActiveSlide
                      ? const ValueKey('hero_favorite_button')
                      : ValueKey('hero_fav_inactive_${item.id}'),
                  tooltip: isFavorite
                      ? 'Remove from Favourites'
                      : 'Add to Favourites',
                  icon: isFavorite ? Icons.check_rounded : Icons.add_rounded,
                  iconColor:
                      isFavorite ? colorScheme.primary : colorScheme.onSurface,
                  onTap: () {
                    HapticFeedback.lightImpact();
                    ref.read(favoritesProvider.notifier).toggle(item);
                  },
                ),
                const SizedBox(width: 10),
                _FrostedHeroAction(
                  buttonKey: widget.isActiveSlide
                      ? const ValueKey('hero_info_button')
                      : ValueKey('hero_info_inactive_${item.id}'),
                  tooltip: 'More info',
                  icon: Icons.info_outline_rounded,
                  iconColor: colorScheme.onSurface,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    _showMediaInfoSheet(context, item);
                  },
                ),
              ],
            ),
          ],
        ],
      );
    }

    final desktopStagePad = math.max(widget.horizontalGutter, 62.0);
    final showDesktopPoster =
        isDesktop && widget.slideWidth >= 820 && showcasePosterUrl != null;

    return Stack(
      fit: StackFit.expand,
      children: [
        // 1. Edge-to-edge backdrop artwork (blurred ambient glow when only a portrait poster exists)
        buildHeroBackdrop(),

        // 2. Top readability scrim behind the translucent floating bar
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: widget.topSafePadding + 72,
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withValues(alpha: 0.62),
                    Colors.black.withValues(alpha: 0.24),
                    Colors.transparent,
                  ],
                  stops: const [0.0, 0.55, 1.0],
                ),
              ),
            ),
          ),
        ),

        // 3. Desktop left-side directional readability scrim
        if (isDesktop)
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    colors: [
                      pageColor.withValues(alpha: 0.80),
                      pageColor.withValues(alpha: 0.42),
                      Colors.transparent,
                    ],
                    stops: const [0.0, 0.44, 0.78],
                  ),
                ),
              ),
            ),
          ),

        // 4. Multi-stop bottom fade seamlessly into SurfaceLevel.page
        Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.transparent,
                    pageColor.withValues(alpha: 0.28),
                    pageColor.withValues(alpha: 0.78),
                    pageColor.withValues(alpha: 0.96),
                    pageColor,
                  ],
                  stops: const [0.22, 0.48, 0.74, 0.90, 1.0],
                ),
              ),
            ),
          ),
        ),

        // 5. Spotlight foreground
        if (isDesktop)
          Positioned(
            left: desktopStagePad,
            right: desktopStagePad,
            top: widget.topSafePadding + 16,
            bottom: 28,
            child: Align(
              alignment: Alignment.bottomLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1320),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 640),
                          child: buildSpotlightTextCluster(),
                        ),
                      ),
                    ),
                    if (showDesktopPoster) ...[
                      const SizedBox(width: 40),
                      Align(
                        alignment: Alignment.centerRight,
                        child: AspectRatio(
                          aspectRatio: 2 / 3,
                          child: Material(
                            color: Colors.transparent,
                            shape: AppShape.lg,
                            child: InkWell(
                              onTap: () {
                                HapticFeedback.mediumImpact();
                                widget.onPlay();
                              },
                              customBorder: AppShape.lg,
                              child: Container(
                                decoration: ShapeDecoration(
                                  shape: AppShape.lg,
                                  color: SurfaceLevel.card.colorOf(colorScheme),
                                  shadows: DashboardShadows.e2(context),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: CachedThumbnailImage(
                                  url: showcasePosterUrl,
                                  fit: BoxFit.cover,
                                  alignment: Alignment.topCenter,
                                  cacheWidth: 640,
                                  errorBuilder: (_) => _HeroFallbackSurface(
                                    colorScheme: colorScheme,
                                    pageColor: pageColor,
                                  ),
                                  placeholderBuilder: (_) =>
                                      _HeroFallbackSurface(
                                    colorScheme: colorScheme,
                                    pageColor: pageColor,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          )
        else ...[
          Positioned(
            left: 20,
            right: 76,
            bottom: 24,
            child: buildSpotlightTextCluster(),
          ),
          // Right-edge Variant 1 frosted vertical quick actions on mobile
          Positioned(
            right: 16,
            bottom: 24,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _FrostedHeroAction(
                  buttonKey: widget.isActiveSlide
                      ? const ValueKey('hero_favorite_button')
                      : ValueKey('hero_fav_inactive_${item.id}'),
                  tooltip: isFavorite
                      ? 'Remove from Favourites'
                      : 'Add to Favourites',
                  icon: isFavorite ? Icons.check_rounded : Icons.add_rounded,
                  iconColor:
                      isFavorite ? colorScheme.primary : colorScheme.onSurface,
                  onTap: () {
                    HapticFeedback.lightImpact();
                    ref.read(favoritesProvider.notifier).toggle(item);
                  },
                ),
                const SizedBox(height: 10),
                _FrostedHeroAction(
                  buttonKey: widget.isActiveSlide
                      ? const ValueKey('hero_info_button')
                      : ValueKey('hero_info_inactive_${item.id}'),
                  tooltip: 'More info',
                  icon: Icons.info_outline_rounded,
                  iconColor: colorScheme.onSurface,
                  onTap: () {
                    HapticFeedback.selectionClick();
                    _showMediaInfoSheet(context, item);
                  },
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _HeroFallbackSurface extends StatelessWidget {
  const _HeroFallbackSurface({
    required this.colorScheme,
    required this.pageColor,
  });

  final ColorScheme colorScheme;
  final Color pageColor;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colorScheme.primary.withValues(alpha: 0.28),
            SurfaceLevel.block.colorOf(colorScheme),
            pageColor,
          ],
          stops: const [0.0, 0.55, 1.0],
        ),
      ),
      child: Align(
        alignment: const Alignment(0, -0.25),
        child: Icon(
          Icons.movie_creation_outlined,
          size: 54,
          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.25),
        ),
      ),
    );
  }
}

class _FrostedHeroAction extends StatefulWidget {
  const _FrostedHeroAction({
    required this.buttonKey,
    required this.tooltip,
    required this.icon,
    required this.iconColor,
    required this.onTap,
  });

  final Key buttonKey;
  final String tooltip;
  final IconData icon;
  final Color iconColor;
  final VoidCallback onTap;

  @override
  State<_FrostedHeroAction> createState() => _FrostedHeroActionState();
}

class _FrostedHeroActionState extends State<_FrostedHeroAction> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = colorScheme.brightness == Brightness.dark;
    final tint = (isDark ? SurfaceLevel.block : SurfaceLevel.card)
        .colorOf(colorScheme)
        .withValues(alpha: isDark ? 0.56 : 0.78);

    return Tooltip(
      message: widget.tooltip,
      child: Listener(
        onPointerDown: (_) {
          if (!_pressed) setState(() => _pressed = true);
        },
        onPointerUp: (_) {
          if (_pressed) setState(() => _pressed = false);
        },
        onPointerCancel: (_) {
          if (_pressed) setState(() => _pressed = false);
        },
        child: AnimatedScale(
          scale: _pressed ? 0.90 : 1.0,
          duration: context.motionDuration(kMotionFast),
          curve: kEaseOutStrong,
          child: ClipRSuperellipse(
            borderRadius: AppRadius.md,
            child: !context.isMobileView
                ? BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                    child: Material(
                      color: tint,
                      shape: AppShape.md,
                      child: InkWell(
                        key: widget.buttonKey,
                        customBorder: AppShape.md,
                        onTap: widget.onTap,
                        child: SizedBox(
                          width: 44,
                          height: 44,
                          child: Center(
                            child: Icon(
                              widget.icon,
                              size: 22,
                              color: widget.iconColor,
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                : Material(
                    color: (isDark ? SurfaceLevel.block : SurfaceLevel.card)
                        .colorOf(colorScheme)
                        .withValues(alpha: 0.92),
                    shape: AppShape.md,
                    child: InkWell(
                      key: widget.buttonKey,
                      customBorder: AppShape.md,
                      onTap: widget.onTap,
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: Icon(
                            widget.icon,
                            size: 22,
                            color: widget.iconColor,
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
}

class _HeroInfoSheet extends ConsumerWidget {
  const _HeroInfoSheet({
    required this.item,
    required this.genres,
    required this.onWatch,
  });

  final MediaItem item;
  final List<String> genres;
  final VoidCallback onWatch;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;
    final isFavorite = ref.watch(
      favoritesProvider.select(
        (_) => ref.read(favoritesProvider.notifier).isFavorite(
              item.id,
              item: item,
            ),
      ),
    );
    final thumbUrl =
        (item.posterUrl != null && item.posterUrl!.trim().isNotEmpty)
            ? item.posterUrl!.trim()
            : item.bannerUrl?.trim();

    return LiquidGlassSheetContainer(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.75,
      ),
      padding: EdgeInsets.fromLTRB(
        20,
        14,
        20,
        20 + MediaQuery.paddingOf(context).bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRSuperellipse(
                  borderRadius: AppRadius.md,
                  child: SizedBox(
                    width: 84,
                    height: 126,
                    child: thumbUrl != null && thumbUrl.isNotEmpty
                        ? CachedThumbnailImage(
                            url: thumbUrl,
                            fit: BoxFit.cover,
                            alignment: Alignment.topCenter,
                            cacheWidth: 220,
                            errorBuilder: (_) => Container(
                              color: SurfaceLevel.block.colorOf(colorScheme),
                              child: const Center(
                                child: Icon(Icons.movie_outlined),
                              ),
                            ),
                          )
                        : Container(
                            color: SurfaceLevel.block.colorOf(colorScheme),
                            child: const Center(
                              child: Icon(Icons.movie_outlined),
                            ),
                          ),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        style: AppTextStyle.title3.of(context, emphasized: true),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          if (MediaBadgeFormatter.parse(item.quality,
                                  title: item.title)
                              case final info) ...[
                            if (info.heroPill != null)
                              _InfoChip(
                                label: info.heroPill!,
                                background: colorScheme.primary,
                                foreground: colorScheme.onPrimary,
                              ),
                            if (info.audioSummary != null)
                              _InfoChip(
                                label: info.audioSummary!,
                                background:
                                    SurfaceLevel.block.colorOf(colorScheme),
                                foreground: colorScheme.onSurface,
                              ),
                          ],
                          if (item.year != null && item.year!.trim().isNotEmpty)
                            _InfoChip(
                              label: item.year!.trim(),
                              background: SurfaceLevel.block.colorOf(colorScheme),
                              foreground: colorScheme.onSurface,
                            ),
                          if (item.rating != null && item.rating! > 0)
                            _InfoChip(
                              label: '★ ${item.rating!.toStringAsFixed(1)}',
                              background: SurfaceLevel.block.colorOf(colorScheme),
                              foreground: colorScheme.onSurface,
                            ),
                          if (item.duration != null &&
                              item.duration!.trim().isNotEmpty)
                            _InfoChip(
                              label: item.duration!.trim(),
                              background: SurfaceLevel.block.colorOf(colorScheme),
                              foreground: colorScheme.onSurfaceVariant,
                            ),
                        ],
                      ),
                      if (genres.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final g in genres)
                              _InfoChip(
                                label: g,
                                background:
                                    SurfaceLevel.inset.colorOf(colorScheme),
                                foreground: colorScheme.onSurfaceVariant,
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            if (item.synopsis != null && item.synopsis!.trim().isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                item.synopsis!.trim(),
                style: AppTextStyle.subheadline.of(context).copyWith(
                      color: colorScheme.onSurfaceVariant,
                      height: 1.45,
                    ),
              ),
            ],
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: onWatch,
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('Watch'),
                    style: FilledButton.styleFrom(
                      shape: AppShape.full,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.tonalIcon(
                  onPressed: () {
                    HapticFeedback.lightImpact();
                    ref.read(favoritesProvider.notifier).toggle(item);
                  },
                  icon: Icon(
                    isFavorite ? Icons.check_rounded : Icons.add_rounded,
                  ),
                  label: Text(isFavorite ? 'Saved' : 'Favourite'),
                  style: FilledButton.styleFrom(
                    shape: AppShape.full,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 14,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _InfoChip extends StatelessWidget {
  const _InfoChip({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: ShapeDecoration(
        shape: AppShape.full,
        color: background,
      ),
      child: Text(
        label,
        style: AppTextStyle.caption2.of(context, emphasized: true).copyWith(
              color: foreground,
            ),
      ),
    );
  }
}

/// Exact-height placeholder matching [HomeHeroBanner] so content below
/// (category chips, Continue Watching, Popular) does not shift when items load.
class HomeHeroBannerSkeleton extends StatefulWidget {
  const HomeHeroBannerSkeleton({
    super.key,
    this.topSafePadding = 0,
    this.horizontalGutter = 28,
  });

  final double topSafePadding;
  final double horizontalGutter;

  @override
  State<HomeHeroBannerSkeleton> createState() => _HomeHeroBannerSkeletonState();
}

class _HomeHeroBannerSkeletonState extends State<HomeHeroBannerSkeleton>
    with SingleTickerProviderStateMixin {
  static const _period = Duration(milliseconds: 1600);

  late final AnimationController _controller;
  late final Animation<double> _opacity = _controller.drive(const _HeroPulse());

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: _period,
      value: (DateTime.now().millisecondsSinceEpoch % _period.inMilliseconds) /
          _period.inMilliseconds,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.disableAnimations) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Widget _bar({
    required double width,
    required double height,
    required Color color,
    OutlinedBorder shape = AppShape.full,
  }) {
    return Container(
      width: width,
      height: height,
      decoration: ShapeDecoration(
        shape: shape,
        color: color,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final pageColor = SurfaceLevel.page.colorOf(colorScheme);
    final baseColor = SurfaceLevel.card.colorOf(colorScheme);
    final blockColor = SurfaceLevel.block.colorOf(colorScheme);
    final insetColor = SurfaceLevel.inset.colorOf(colorScheme);
    final screenHeight = MediaQuery.sizeOf(context).height;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= 720;
        final heroHeight = HomeHeroBanner.computeHeight(
          maxWidth: constraints.maxWidth,
          screenHeight: screenHeight,
        );
        final hPad = isDesktop ? widget.horizontalGutter : 16.0;

        final foreground = Padding(
          padding: EdgeInsets.fromLTRB(
            hPad,
            widget.topSafePadding + (isDesktop ? 24 : 16),
            hPad,
            24,
          ),
          child: Align(
            alignment: Alignment.bottomLeft,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          _bar(
                            width: isDesktop ? 56 : 52,
                            height: isDesktop ? 56 : 52,
                            color: insetColor,
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _bar(
                                  width: isDesktop ? 280 : 190,
                                  height: isDesktop ? 24 : 20,
                                  color: insetColor,
                                  shape: AppShape.sm,
                                ),
                                const SizedBox(height: 8),
                                _bar(
                                  width: isDesktop ? 190 : 140,
                                  height: 18,
                                  color: blockColor,
                                  shape: AppShape.sm,
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    _bar(
                                      width: 44,
                                      height: 18,
                                      color: insetColor,
                                    ),
                                    const SizedBox(width: 10),
                                    _bar(
                                      width: 112,
                                      height: 12,
                                      color: blockColor,
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      _bar(
                        width: isDesktop ? 420 : 250,
                        height: 12,
                        color: blockColor,
                      ),
                      const SizedBox(height: 8),
                      _bar(
                        width: isDesktop ? 310 : 185,
                        height: 12,
                        color: blockColor,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _bar(width: 42, height: 42, color: insetColor),
                    const SizedBox(height: 10),
                    _bar(width: 42, height: 42, color: insetColor),
                  ],
                ),
              ],
            ),
          ),
        );

        return ExcludeSemantics(
          child: SizedBox(
            height: heroHeight,
            width: double.infinity,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: baseColor),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        blockColor.withValues(alpha: 0.45),
                        pageColor.withValues(alpha: 0.25),
                        pageColor,
                      ],
                      stops: const [0.0, 0.62, 1.0],
                    ),
                  ),
                ),
                context.disableAnimations
                    ? foreground
                    : FadeTransition(opacity: _opacity, child: foreground),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 6,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _bar(width: 18, height: 5, color: insetColor),
                      const SizedBox(width: 6),
                      _bar(width: 6, height: 5, color: blockColor),
                      const SizedBox(width: 6),
                      _bar(width: 6, height: 5, color: blockColor),
                      const SizedBox(width: 6),
                      _bar(width: 6, height: 5, color: blockColor),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _HeroPulse extends Animatable<double> {
  const _HeroPulse();

  @override
  double transform(double t) => 0.68 + 0.32 * math.cos(2 * math.pi * t);
}
