import 'package:flutter/material.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/navigation_dock.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';

class FixedNavigationBar extends StatelessWidget {
  const FixedNavigationBar({
    super.key,
    required this.destinations,
    required this.selectedIndex,
    required this.onSelected,
  });

  final List<NavigationDockDestination> destinations;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  static double heightOf(BuildContext context) {
    return 58.0 + MediaQuery.paddingOf(context).bottom;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      decoration: BoxDecoration(
        color: SurfaceLevel.card.colorOf(colorScheme),
        border: Border(
          top: Divider.createBorderSide(context, width: 0.5),
        ),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 58,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, item) in destinations.indexed)
                Expanded(
                  child: InkWell(
                    onTap: () => onSelected(index),
                    child: _FixedNavItem(
                      destination: item,
                      selected: index == selectedIndex,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FixedNavItem extends StatelessWidget {
  const _FixedNavItem({
    required this.destination,
    required this.selected,
  });

  final NavigationDockDestination destination;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final color = selected ? colorScheme.primary : colorScheme.onSurfaceVariant;

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        GlyphIcon(
          destination.glyph,
          size: 24,
          color: color,
        ),
        const SizedBox(height: 3),
        Text(
          destination.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppTextStyle.caption2.of(context, emphasized: selected).copyWith(
                color: color,
                fontSize: 10.5,
              ),
        ),
      ],
    );
  }
}
