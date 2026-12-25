import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:fensy/common/common.dart';
import 'package:fensy/core/auth/auth_config.dart';
import 'package:fensy/core/auth/quic_presence_service.dart';
import 'package:fensy/plugins/local_index_builder.dart';
import 'package:fensy/providers/app_mode_provider.dart';
import 'package:fensy/providers/auth_provider.dart';
import 'package:fensy/providers/developer_mode_provider.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/list.dart';
import 'package:fensy/ui/scaffold.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/views/logs_view.dart';
import 'package:fensy/views/plugins/plugin_manager_view.dart';
import 'package:fensy/views/settings/app_settings_view.dart';
import 'package:fensy/views/settings/fenzy_core_manager_view.dart';
import 'package:fensy/views/settings/watch_history_view.dart';
import 'package:fensy/views/theme/theme_view.dart';

class SettingsView extends ConsumerStatefulWidget {
  const SettingsView({super.key});

  @override
  ConsumerState<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends ConsumerState<SettingsView> {
  int _versionTapCount = 0;
  DateTime? _lastVersionTap;

  void _onVersionTap(bool isDevMode) {
    final now = DateTime.now();
    if (_lastVersionTap != null &&
        now.difference(_lastVersionTap!).inSeconds > 3) {
      _versionTapCount = 0;
    }
    _lastVersionTap = now;
    _versionTapCount++;

    if (isDevMode) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Developer options are already active.'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }

    if (_versionTapCount >= 7) {
      ref.read(developerModeProvider.notifier).setEnabled(true);
      _versionTapCount = 0;
      HapticFeedback.heavyImpact();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Developer Mode enabled.',
          ),
          duration: Duration(seconds: 3),
        ),
      );
    } else if (_versionTapCount >= 3) {
      final remaining = 7 - _versionTapCount;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Tap $remaining more time${remaining > 1 ? "s" : ""} to enable Developer Mode',
          ),
          duration: const Duration(seconds: 1),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDevMode = ref.watch(developerModeProvider);
    final indexing = ref.watch(localIndexBuildProvider);
    final auth = ref.watch(authProvider);
    final appMode = ref.watch(appModeProvider);

    final (quicLabel, quicColor) = switch (auth.quicStatus) {
      QuicPresenceStatus.connected => ('Online', colorScheme.primary),
      QuicPresenceStatus.connecting => (
          'Connecting',
          colorScheme.tertiary,
        ),
      QuicPresenceStatus.disconnected => (
          'Offline',
          colorScheme.onSurfaceVariant,
        ),
    };

    return CommonScaffold(
      title: 'Settings',
      body: ListView(
        padding: EdgeInsets.only(
          left: 16,
          right: 16,
          top: context.contentTopPadding,
          bottom: 16 + context.bottomInset,
        ),
        children: [
          if (auth.user != null) ...[
            generateSection(
              title: 'Account',
              items: [
                ListItem(
                  leading: Container(
                    width: 38,
                    height: 38,
                    decoration: ShapeDecoration(
                      shape: AppShape.md,
                      color: colorScheme.primaryContainer,
                    ),
                    child: Center(
                      child: Text(
                        auth.user!.effectiveName.trim().isNotEmpty
                            ? auth.user!.effectiveName.trim()[0].toUpperCase()
                            : 'F',
                        style: TextStyle(
                          color: colorScheme.onPrimaryContainer,
                          fontWeight: FontWeight.w700,
                          fontSize: 16,
                        ),
                      ),
                    ),
                  ),
                  title: Text(auth.user!.effectiveName),
                  subtitle: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          '@${auth.user!.username}',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colorScheme.onSurfaceVariant,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        width: 7,
                        height: 7,
                        decoration: ShapeDecoration(
                          shape: AppShape.circle,
                          color: quicColor,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        quicLabel,
                        style: TextStyle(color: quicColor, fontSize: 12),
                      ),
                    ],
                  ),
                  trailing: TextButton(
                    onPressed: () => ref.read(authProvider.notifier).logout(),
                    child: const Text('Sign Out'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],
          // Section 1: Appearance
          generateSection(
            title: 'Appearance',
            items: [
              ListItem.open(
                leading: const GlyphIcon(AppGlyphs.palette),
                title: const Text('Theme'),
                widget: const ThemeView(),
              ),
              ListItem.open(
                leading: GlyphIcon(AppGlyphs.sidebar(1.0)),
                title: const Text('Preferences'),
                widget: const AppSettingsView(),
              ),
            ],
          ),
          const SizedBox(height: 16),

          // Section 2: Library
          generateSection(
            title: 'Library',
            items: [
              ListItem(
                leading: Icon(
                  appMode == AppContentMode.liveTv
                      ? Icons.live_tv_rounded
                      : Icons.movie_outlined,
                  size: 20,
                ),
                title: const Text('Mode'),
                trailing: Container(
                  padding: const EdgeInsets.all(3),
                  decoration: ShapeDecoration(
                    shape: AppShape.sm,
                    color: SurfaceLevel.block.colorOf(colorScheme),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final mode in AppContentMode.values)
                        GestureDetector(
                          onTap: () {
                            if (appMode == mode) return;
                            HapticFeedback.selectionClick();
                            ref.read(appModeProvider.notifier).setMode(mode);
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Switched App Mode to ${mode.shortLabel}',
                                ),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: ShapeDecoration(
                              shape: AppShape.xs,
                              color: appMode == mode
                                  ? colorScheme.primary
                                  : Colors.transparent,
                            ),
                            child: Text(
                              mode.shortLabel,
                              style: AppTextStyle.caption2
                                  .of(context, emphasized: appMode == mode)
                                  .copyWith(
                                    color: appMode == mode
                                        ? colorScheme.onPrimary
                                        : colorScheme.onSurfaceVariant,
                                    fontFamily: 'JetBrainsMono',
                                    fontSize: 11,
                                  ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (indexing.status == LocalIndexBuildStatus.building)
                ListItem(
                  leading: SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(
                      value: indexing.progress > 0.02 ? indexing.progress : null,
                      strokeWidth: 2.4,
                    ),
                  ),
                  title: const Text('Indexing…'),
                  trailing: Text(
                    '${(indexing.progress * 100).round()}%',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: colorScheme.primary,
                      fontFamily: 'JetBrainsMono',
                    ),
                  ),
                ),
              ListItem.open(
                leading: const GlyphIcon(AppGlyphs.clock),
                title: const Text('Watch History'),
                widget: const WatchHistoryView(),
              ),
            ],
          ),
          const SizedBox(height: 16),

          // Section 3: Developer (unlocked via 7-tap on version)
          if (isDevMode) ...[
            generateSection(
              title: 'Developer',
              items: [
                ListItem.open(
                  leading: const GlyphIcon(AppGlyphs.puzzle),
                  title: const Text('Plugins'),
                  widget: const PluginManagerView(),
                ),
                ListItem.open(
                  leading: const GlyphIcon(AppGlyphs.proxies),
                  title: const Text('Core'),
                  widget: const FenzyCoreManagerView(),
                ),
                ListItem.open(
                  leading: const GlyphIcon(AppGlyphs.logs),
                  title: const Text('Logs'),
                  widget: const LogsView(),
                ),
                ListItem(
                  leading: const Icon(Icons.developer_mode, size: 20),
                  title: const Text('Developer Mode'),
                  trailing: TextButton(
                    onPressed: () {
                      ref.read(developerModeProvider.notifier).setEnabled(false);
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Developer Mode disabled.'),
                          duration: Duration(seconds: 2),
                        ),
                      );
                    },
                    child: const Text('Disable'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
          ],

          // Section 5: About
          generateSection(
            title: 'About',
            items: [
              ListItem(
                leading: const Icon(Icons.info_outline, size: 20),
                title: const Text('Fensy'),
                trailing: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: ShapeDecoration(
                    shape: AppShape.xs,
                    color: isDevMode
                        ? colorScheme.primary.withValues(alpha: 0.15)
                        : colorScheme.surfaceContainerHighest,
                  ),
                  child: Text(
                    isDevMode
                        ? 'v${AuthConfig.appVersion} DEV'
                        : 'v${AuthConfig.appVersion}',
                    style: TextStyle(
                      color: isDevMode
                          ? colorScheme.primary
                          : colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.bold,
                      fontSize: 11,
                      fontFamily: 'JetBrainsMono',
                    ),
                  ),
                ),
                onTap: () => _onVersionTap(isDevMode),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
