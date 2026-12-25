import 'package:fensy/common/common.dart';
import 'package:fensy/enum/enum.dart';
import 'package:fensy/providers/providers.dart';
import 'package:fensy/ui/card.dart';
import 'package:fensy/ui/color.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/list.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/views/theme/theme_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class ThemeView extends StatelessWidget {
  const ThemeView({super.key});

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;

    return CommonScaffold(
      title: appLocalizations.theme,
      body: ListView(
        padding: EdgeInsets.only(
          top: context.contentTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: const [
          ThemeLivePreview(),
          SizedBox(height: 16),
          _ThemeModeItem(),
          SizedBox(height: 16),
          _PureBlackItem(),
          SizedBox(height: 16),
          _PrimaryColorItem(),
          SizedBox(height: 16),
          _NavigationBarItem(),
          SizedBox(height: 16),
          _LiquidGlassItem(),
          SizedBox(height: 16),
          _TabAnimationItem(),
        ],
      ),
    );
  }
}

class _ThemeModeItem extends ConsumerWidget {
  const _ThemeModeItem();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final themeMode = ref.watch(themeModeProvider);
    final floatingBar = ref.watch(
      appSettingProvider.select((state) => state.floatingNavigationBar),
    );

    final light = MiniScreen(
      colorScheme: ref.watch(genColorSchemeProvider(Brightness.light)),
      floatingBar: floatingBar,
    );
    final dark = MiniScreen(
      colorScheme: ref.watch(genColorSchemeProvider(Brightness.dark)),
      floatingBar: floatingBar,
    );

    return PreviewChoiceGroup<ThemeMode>(
      info: Info(label: appLocalizations.themeMode, glyph: AppGlyphs.sun),
      value: themeMode,
      choices: [
        PreviewChoice(
          value: ThemeMode.system,
          label: appLocalizations.auto,
          pictogram: MiniScreenThumb(
            screen: MiniSplitScreen(light: light, dark: dark),
          ),
        ),
        PreviewChoice(
          value: ThemeMode.light,
          label: appLocalizations.light,
          pictogram: MiniScreenThumb(screen: light),
        ),
        PreviewChoice(
          value: ThemeMode.dark,
          label: appLocalizations.dark,
          pictogram: MiniScreenThumb(screen: dark),
        ),
      ],
      onChanged: (value) {
        ref.read(themeSettingsProvider.notifier).setThemeMode(value);
      },
    );
  }
}

class _PureBlackItem extends ConsumerWidget {
  const _PureBlackItem();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final pureBlack = ref.watch(pureBlackProvider);
    final floatingBar = ref.watch(
      appSettingProvider.select((state) => state.floatingNavigationBar),
    );
    final currentSeed = ref.watch(seedColorProvider);
    final currentStyle = ref.watch(colorStyleProvider);

    Widget preview(bool isPureBlack) => MiniScreenThumb(
          screen: MiniScreen(
            colorScheme: generateCustomScheme(
              brightness: Brightness.dark,
              seedColor: currentSeed,
              style: currentStyle,
              pureBlack: isPureBlack,
            ),
            floatingBar: floatingBar,
          ),
        );

    return PreviewChoiceGroup<bool>(
      info: Info(
        label: appLocalizations.pureBlackMode,
        glyph: AppGlyphs.pureBlack,
      ),
      value: pureBlack,
      choices: [
        PreviewChoice(
          value: false,
          label: appLocalizations.standard,
          pictogram: preview(false),
        ),
        PreviewChoice(
          value: true,
          label: appLocalizations.pureBlack,
          pictogram: preview(true),
        ),
      ],
      onChanged: (value) {
        ref.read(themeSettingsProvider.notifier).setPureBlack(value);
      },
    );
  }
}

class _PrimaryColorItem extends ConsumerWidget {
  const _PrimaryColorItem();

  void _showCustomColorDialog(BuildContext context, WidgetRef ref) {
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: AppShape.all(AppCorner.alert),
        title: const Text('Custom Accent Color'),
        content: TextField(
          controller: controller,
          decoration: InputDecoration(
            hintText: 'Enter HEX (e.g. #FF5722 or E91E63)',
            prefixIcon: const Icon(Icons.colorize),
            border: AppShape.input.copyWith(borderRadius: AppRadius.sm),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
            FilledButton(
              onPressed: () {
                var hex = controller.text.trim().replaceAll('#', '');
                if (hex.length == 6) hex = 'FF$hex';
                final val = int.tryParse(hex, radix: 16);
                if (val != null) {
                  ref
                      .read(themeSettingsProvider.notifier)
                      .setPrimaryColor(Color(val));
                  Navigator.of(ctx).pop();
                }
              },
              child: const Text('Apply'),
            ),
          ],
        ),
      ).whenComplete(controller.dispose);
    }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appLocalizations = context.appLocalizations;
    final primaryColor = ref.watch(seedColorProvider);
    final primaryColors = ref.watch(
      themeSettingsProvider.select((s) => s.primaryColors),
    );
    final colorStyle = ref.watch(colorStyleProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InfoHeader(
          info: Info(
            label: appLocalizations.themeColor,
            glyph: AppGlyphs.palette,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _ColorSwatches(
                colors: primaryColors,
                selected: primaryColor.toARGB32(),
                onSelect: (colorInt) {
                  ref
                      .read(themeSettingsProvider.notifier)
                      .setPrimaryColor(Color(colorInt));
                },
                onCustomTap: () => _showCustomColorDialog(context, ref),
              ),
              const SizedBox(height: 12),
              generateGroup([
                ListItem<ColorStyle>.options(
                  title: Text(appLocalizations.colorStyle),
                  options: ColorStyle.values,
                  value: colorStyle,
                  textBuilder: (style) => switch (style) {
                    ColorStyle.vivid => 'Vivid',
                    ColorStyle.tinted => 'Tinted',
                    ColorStyle.soft => 'Soft',
                    ColorStyle.monochrome => 'Monochrome',
                  },
                  onChanged: (style) {
                    ref.read(themeSettingsProvider.notifier).setColorStyle(style);
                  },
                ),
              ]),
            ],
          ),
        ),
      ],
    );
  }
}

class _ColorSwatches extends StatelessWidget {
  const _ColorSwatches({
    required this.colors,
    required this.selected,
    required this.onSelect,
    required this.onCustomTap,
  });

  final List<int> colors;
  final int selected;
  final ValueChanged<int> onSelect;
  final VoidCallback onCustomTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: ShapeDecoration(
        shape: AppShape.md,
        color: SurfaceLevel.card.colorOf(colorScheme),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 12,
        children: [
          for (final colorInt in colors)
            _ColorDot(
              color: Color(colorInt),
              isSelected: colorInt == selected,
              onTap: () => onSelect(colorInt),
            ),
          Tooltip(
            message: 'Custom Hex Color',
            child: InkWell(
              onTap: onCustomTap,
              borderRadius: AppRadius.full,
              child: Container(
                width: 32,
                height: 32,
                decoration: ShapeDecoration(
                  shape: AppShape.full,
                  color: SurfaceLevel.block.colorOf(colorScheme),
                ),
                child: Icon(Icons.add, size: 18, color: colorScheme.onSurface),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ColorDot extends StatelessWidget {
  const _ColorDot({
    required this.color,
    required this.isSelected,
    required this.onTap,
  });

  final Color color;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: isSelected
              ? Border.all(color: Colors.white, width: 3)
              : null,
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.2),
              blurRadius: 4,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: isSelected
            ? const Icon(Icons.check, color: Colors.white, size: 20)
            : null,
      ),
    );
  }
}

class _NavigationBarItem extends ConsumerWidget {
  const _NavigationBarItem();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final floating = ref.watch(
      appSettingProvider.select((state) => state.floatingNavigationBar),
    );
    final colorScheme = Theme.of(context).colorScheme;

    Widget preview(bool floating) => MiniScreenThumb(
          screen: MiniScreen(
            colorScheme: colorScheme,
            floatingBar: floating,
          ),
        );

    return PreviewChoiceGroup<bool>(
      info: const Info(label: 'Navigation Style', glyph: AppGlyphs.toggle),
      value: floating,
      choices: [
        PreviewChoice(
          value: true,
          label: 'Floating Dock',
          pictogram: preview(true),
        ),
        PreviewChoice(
          value: false,
          label: 'Fixed Bar',
          pictogram: preview(false),
        ),
      ],
      onChanged: (value) {
        ref.read(appSettingProvider.notifier).update(
              (state) => state.copyWith(floatingNavigationBar: value),
            );
      },
    );
  }
}

class _LiquidGlassItem extends ConsumerWidget {
  const _LiquidGlassItem();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(
      appSettingProvider.select((state) => state.liquidGlass),
    );
    final colorScheme = Theme.of(context).colorScheme;
    // Floating either way — a docked bar stays a fill, as the app's does.
    Widget preview(bool glass) => MiniScreenThumb(
          screen: MiniScreen(
            colorScheme: colorScheme,
            floatingBar: true,
            liquidGlass: glass,
            selected: 1,
          ),
        );
    return PreviewChoiceGroup<LiquidGlassMode>(
      info: const Info(
        label: 'Liquid Glass',
        glyph: AppGlyphs.liquidGlass,
      ),
      value: mode,
      choices: [
        PreviewChoice(
          value: LiquidGlassMode.none,
          label: 'None',
          pictogram: preview(false),
        ),
        PreviewChoice(
          value: LiquidGlassMode.standard,
          label: 'Standard',
          pictogram: preview(true),
        ),
        PreviewChoice(
          value: LiquidGlassMode.ultra,
          label: 'Ultra',
          pictogram: preview(true),
        ),
      ],
      onChanged: (value) {
        ref.read(appSettingProvider.notifier).update(
              (state) => state.copyWith(liquidGlass: value),
            );
      },
    );
  }
}

class _TabAnimationItem extends ConsumerWidget {
  const _TabAnimationItem();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final animation = ref.watch(
      appSettingProvider.select((state) => state.tabAnimation),
    );
    final colorScheme = Theme.of(context).colorScheme;

    Widget preview(TabAnimation animation) => MiniScreenThumb(
          screen: MiniScreen(
            colorScheme: colorScheme,
            floatingBar: true,
            tabAnimation: animation,
          ),
        );

    return PreviewChoiceGroup<TabAnimation>(
      info: const Info(label: 'Tab Animation', glyph: AppGlyphs.motion),
      value: animation,
      choices: [
        PreviewChoice(
          value: TabAnimation.fade,
          label: 'Fade',
          pictogram: preview(TabAnimation.fade),
        ),
        PreviewChoice(
          value: TabAnimation.slide,
          label: 'Slide',
          pictogram: preview(TabAnimation.slide),
        ),
      ],
      onChanged: (value) {
        ref.read(appSettingProvider.notifier).update(
              (state) => state.copyWith(tabAnimation: value),
            );
      },
    );
  }
}
