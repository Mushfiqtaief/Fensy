import 'dart:ui' show ImageFilter, PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';

class _RailDragScrollBehavior extends MaterialScrollBehavior {
  const _RailDragScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
      };
}

/// Horizontal item rail with mouse-drag scrolling and frosted left/right
/// navigation arrows that appear on desktop hover when overflowing.
class DesktopHorizontalRail extends StatefulWidget {
  const DesktopHorizontalRail({
    super.key,
    required this.height,
    required this.itemCount,
    required this.horizontalPadding,
    required this.itemSpacing,
    required this.itemBuilder,
  });

  final double height;
  final int itemCount;
  final double horizontalPadding;
  final double itemSpacing;
  final IndexedWidgetBuilder itemBuilder;

  @override
  State<DesktopHorizontalRail> createState() => _DesktopHorizontalRailState();
}

class _DesktopHorizontalRailState extends State<DesktopHorizontalRail> {
  final ScrollController _controller = ScrollController();
  bool _hovered = false;
  bool _canScrollLeft = false;
  bool _canScrollRight = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_syncEdges);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncEdges());
  }

  @override
  void didUpdateWidget(covariant DesktopHorizontalRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.itemCount != widget.itemCount ||
        oldWidget.horizontalPadding != widget.horizontalPadding) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncEdges());
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_syncEdges);
    _controller.dispose();
    super.dispose();
  }

  void _syncEdges() {
    if (!mounted || !_controller.hasClients) return;
    final pos = _controller.position;
    if (!pos.hasContentDimensions) return;
    final left = pos.pixels > 8.0;
    final right = pos.maxScrollExtent - pos.pixels > 8.0;
    if (left != _canScrollLeft || right != _canScrollRight) {
      setState(() {
        _canScrollLeft = left;
        _canScrollRight = right;
      });
    }
  }

  void _scrollByDirection(int direction) {
    if (!_controller.hasClients) return;
    final pos = _controller.position;
    final step = (pos.viewportDimension * 0.72).clamp(240.0, 960.0);
    final target = (pos.pixels + direction * step).clamp(
      0.0,
      pos.maxScrollExtent,
    );
    _controller.animateTo(
      target,
      duration: context.motionDuration(kMotionMedium),
      curve: kEaseOutStrong,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = MediaQuery.sizeOf(context).width >= 720;

    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
        _syncEdges();
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: SizedBox(
        height: widget.height,
        child: Stack(
          children: [
            NotificationListener<ScrollMetricsNotification>(
              onNotification: (_) {
                _syncEdges();
                return false;
              },
              child: ScrollConfiguration(
                behavior: const _RailDragScrollBehavior(),
                child: ListView.separated(
                  controller: _controller,
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.symmetric(
                    horizontal: widget.horizontalPadding,
                  ),
                  itemCount: widget.itemCount,
                  separatorBuilder: (_, __) =>
                      SizedBox(width: widget.itemSpacing),
                  itemBuilder: widget.itemBuilder,
                ),
              ),
            ),
            if (isDesktop && _hovered && _canScrollLeft)
              Positioned(
                left: (widget.horizontalPadding - 18) < 8.0
                    ? 8.0
                    : widget.horizontalPadding - 18,
                top: 0,
                bottom: 0,
                child: Center(
                  child: _RailArrowButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Scroll left',
                    onTap: () => _scrollByDirection(-1),
                  ),
                ),
              ),
            if (isDesktop && _hovered && _canScrollRight)
              Positioned(
                right: (widget.horizontalPadding - 18) < 8.0
                    ? 8.0
                    : widget.horizontalPadding - 18,
                top: 0,
                bottom: 0,
                child: Center(
                  child: _RailArrowButton(
                    icon: Icons.chevron_right_rounded,
                    tooltip: 'Scroll right',
                    onTap: () => _scrollByDirection(1),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _RailArrowButton extends StatelessWidget {
  const _RailArrowButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = colorScheme.brightness == Brightness.dark;
    final bg = (isDark ? SurfaceLevel.block : SurfaceLevel.card)
        .colorOf(colorScheme)
        .withValues(alpha: 0.78);

    return Tooltip(
      message: tooltip,
      child: ClipRSuperellipse(
        borderRadius: AppRadius.full,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
          child: Material(
            color: bg,
            shape: AppShape.circle,
            child: InkWell(
              customBorder: AppShape.circle,
              onTap: onTap,
              child: SizedBox(
                width: 40,
                height: 40,
                child: Icon(icon, size: 24, color: colorScheme.onSurface),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
