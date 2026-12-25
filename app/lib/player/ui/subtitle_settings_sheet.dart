import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';

class SubtitleSettingsSheet extends ConsumerWidget {
  const SubtitleSettingsSheet({super.key});

  static Future<void> show(BuildContext context) {
    return showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      builder: (_) => const SubtitleSettingsSheet(),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final delay = ref.watch(playbackProvider.select((s) => s.subDelay));
    final fontSize = ref.watch(playbackProvider.select((s) => s.subFontSize));
    final hasBackground = ref.watch(playbackProvider.select((s) => s.subHasBackground));
    final notifier = ref.read(playbackProvider.notifier);
    final colorScheme = Theme.of(context).colorScheme;

    final delayText = delay == 0.0
        ? '0.0s'
        : '${delay > 0 ? "+" : ""}${delay.toStringAsFixed(1)}s';

    return LiquidGlassSheetContainer(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      showDragHandle: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(Icons.subtitles_outlined, color: colorScheme.primary, size: 22),
                  const SizedBox(width: 10),
                  Text(
                    'Subtitles',
                    style: AppTextStyle.headline.of(context, emphasized: true),
                  ),
                ],
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const Divider(height: 16),

          // 1. Timing Synchronization
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Sync',
                style: AppTextStyle.subheadline.of(context, emphasized: true),
              ),
              Text(
                delayText,
                style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                      color: delay == 0.0 ? colorScheme.primary : Colors.orangeAccent,
                      fontFamily: 'JetBrainsMono',
                    ),
              ),
            ],
          ),
          const SizedBox(height: 8),

          // Timing Steppers
          Row(
            children: [
              _buildStepButton(
                context,
                label: '-500ms',
                onTap: () => notifier.setSubtitleDelay(
                  (delay - 0.5).clamp(-5.0, 5.0),
                ),
                colorScheme: colorScheme,
              ),
              const SizedBox(width: 6),
              _buildStepButton(
                context,
                label: '-100ms',
                onTap: () => notifier.setSubtitleDelay(
                  (delay - 0.1).clamp(-5.0, 5.0),
                ),
                colorScheme: colorScheme,
              ),
              const SizedBox(width: 6),
              _buildStepButton(
                context,
                label: 'Reset',
                onTap: () => notifier.setSubtitleDelay(0.0),
                colorScheme: colorScheme,
                isPrimary: delay != 0.0,
              ),
              const SizedBox(width: 6),
              _buildStepButton(
                context,
                label: '+100ms',
                onTap: () => notifier.setSubtitleDelay(
                  (delay + 0.1).clamp(-5.0, 5.0),
                ),
                colorScheme: colorScheme,
              ),
              const SizedBox(width: 6),
              _buildStepButton(
                context,
                label: '+500ms',
                onTap: () => notifier.setSubtitleDelay(
                  (delay + 0.5).clamp(-5.0, 5.0),
                ),
                colorScheme: colorScheme,
              ),
            ],
          ),
          const SizedBox(height: 6),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3.5,
              activeTrackColor: colorScheme.primary,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            ),
            child: Slider(
              value: delay.clamp(-5.0, 5.0),
              min: -5.0,
              max: 5.0,
              divisions: 100,
              onChanged: (val) => notifier.setSubtitleDelay(
                double.parse(val.toStringAsFixed(1)),
              ),
            ),
          ),
          const SizedBox(height: 14),

          // 2. Font Size
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Font Size',
                style: AppTextStyle.subheadline.of(context, emphasized: true),
              ),
              Text(
                '${fontSize.toInt()} pt',
                style: AppTextStyle.caption1.of(context, emphasized: true).copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontFamily: 'JetBrainsMono',
                    ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3.5,
              activeTrackColor: colorScheme.primary,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
            ),
            child: Slider(
              value: fontSize.clamp(16.0, 48.0),
              min: 16.0,
              max: 48.0,
              divisions: 16,
              onChanged: (val) => notifier.setSubtitleFontSize(val),
            ),
          ),
          const SizedBox(height: 8),

          // 3. Background Box
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              'Background',
              style: AppTextStyle.subheadline.of(context),
            ),
            value: hasBackground,
            onChanged: (val) => notifier.setSubtitleBackground(val),
          ),
        ],
      ),
    );
  }

  Widget _buildStepButton(
    BuildContext context, {
    required String label,
    required VoidCallback onTap,
    required ColorScheme colorScheme,
    bool isPrimary = false,
  }) {
    final glassEnabled = LiquidGlassScope.of(context);
    final buttonTint = !glassEnabled
        ? (isPrimary
            ? colorScheme.primaryContainer
            : SurfaceLevel.block.colorOf(colorScheme))
        : null;

    return Expanded(
      child: LiquidGlassBox(
        isSelected: isPrimary,
        tint: buttonTint,
        borderRadius: AppRadius.sm,
        blur: 10,
        shadows: const [],
        padding: const EdgeInsets.symmetric(vertical: 8),
        alignment: Alignment.center,
        onTap: onTap,
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: isPrimary ? FontWeight.bold : FontWeight.w500,
            color: isPrimary
                ? (!glassEnabled
                    ? colorScheme.onPrimaryContainer
                    : colorScheme.primary)
                : colorScheme.onSurface,
            fontFamily: 'JetBrainsMono',
          ),
        ),
      ),
    );
  }
}
