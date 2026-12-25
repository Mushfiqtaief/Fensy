import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';

class SkeletonMediaCard extends StatefulWidget {
  const SkeletonMediaCard({super.key});

  @override
  State<SkeletonMediaCard> createState() => _SkeletonMediaCardState();
}

class _SkeletonMediaCardState extends State<SkeletonMediaCard>
    with SingleTickerProviderStateMixin {
  static const _period = Duration(milliseconds: 1600);

  late final AnimationController _controller;
  late final Animation<double> _opacity = _controller.drive(const _CardPulse());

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

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final cardColor = SurfaceLevel.card.colorOf(colorScheme);
    final blockColor = colorScheme.surfaceContainerHighest.withValues(alpha: 0.5);

    final card = Container(
      decoration: ShapeDecoration(
        shape: AppShape.md,
        color: cardColor,
      ),
      clipBehavior: Clip.antiAlias,
      child: AspectRatio(
        aspectRatio: 2 / 3,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Container(color: SurfaceLevel.block.colorOf(colorScheme)),
            Positioned(
              left: 10,
              right: 24,
              bottom: 24,
              child: Container(
                height: 12,
                decoration: ShapeDecoration(
                  shape: AppShape.full,
                  color: blockColor,
                ),
              ),
            ),
            Positioned(
              left: 10,
              right: 48,
              bottom: 10,
              child: Container(
                height: 10,
                decoration: ShapeDecoration(
                  shape: AppShape.full,
                  color: blockColor,
                ),
              ),
            ),
          ],
        ),
      ),
    );

    return RepaintBoundary(
      child: ExcludeSemantics(
        child: context.disableAnimations
            ? card
            : FadeTransition(opacity: _opacity, child: card),
      ),
    );
  }
}

class _CardPulse extends Animatable<double> {
  const _CardPulse();

  @override
  double transform(double t) => 0.70 + 0.30 * math.cos(2 * math.pi * t);
}
