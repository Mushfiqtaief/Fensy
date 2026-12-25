import 'dart:async';

import 'package:fensy/core/app_paths.dart';
import 'package:fensy/enum/enum.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/core/sync/remote_config_sync_service.dart';
import 'package:fensy/plugins/models/plugin_sync_state.dart';
import 'package:fensy/plugins/plugin_sync_service.dart';
import 'package:fensy/providers/app_mode_provider.dart';
import 'package:fensy/providers/auth_provider.dart';
import 'package:fensy/providers/providers.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/font.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/liquid_glass.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/navigator.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/auth/login_view.dart';
import 'package:fensy/views/home/home_shell.dart';
import 'package:fensy/widgets/window_header.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const _pageTransitionsTheme = PageTransitionsTheme(
  builders: <TargetPlatform, PageTransitionsBuilder>{
    TargetPlatform.android: commonSharedXPageTransitions,
    TargetPlatform.windows: commonSharedXPageTransitions,
    TargetPlatform.linux: commonSharedXPageTransitions,
    TargetPlatform.macOS: commonSharedXPageTransitions,
  },
);

const _actionIconTheme = ActionIconThemeData(
  backButtonIconBuilder: _backButtonIcon,
  closeButtonIconBuilder: _closeButtonIcon,
);

Widget _backButtonIcon(BuildContext context) =>
    GlyphIcon(AppGlyphs.backFor(Theme.of(context).platform));

Widget _closeButtonIcon(BuildContext context) =>
    const GlyphIcon(AppGlyphs.close);

/// A rebuilt ThemeData never equals the last, and ThemeCrossFade fades on that.
final _appThemes = <Brightness, ({Object inputs, ThemeData theme})>{};

ThemeData watchAppTheme(WidgetRef ref, Brightness brightness) {
  final colorScheme = ref.watch(genColorSchemeProvider(brightness));
  final locales = WidgetsBinding.instance.platformDispatcher.locales.toList();
  // SiX6 defaults to the platform system UI font (null fontFamily);
  // JetBrainsMono stays available for code surfaces via its own family.
  const String? fontFamily = null;
  final inputs = (
    platform: defaultTargetPlatform,
    fontFamily: fontFamily,
    colorScheme: colorScheme,
    locales: locales.join(','),
  );
  if (_appThemes[brightness] case (
    inputs: final cached,
    :final theme,
  ) when cached == inputs) {
    return theme;
  }
  final theme = ThemeData(
    useMaterial3: true,
    pageTransitionsTheme: _pageTransitionsTheme,
    actionIconTheme: _actionIconTheme,
    colorScheme: colorScheme,
    fontFamily: fontFamily,
    fontFamilyFallback: appFontFamilyFallback(
      platform: defaultTargetPlatform,
      locales: locales,
      fontFamily: fontFamily,
    ),
    extensions: [
      if (brightness == Brightness.dark)
        ElevatedColorScheme(colorScheme.elevated),
    ],
  ).withAppShapes.withAppSurfaces.withAppTypography;
  _appThemes[brightness] = (inputs: inputs, theme: theme);
  return theme;
}

class FensyApp extends ConsumerStatefulWidget {
  const FensyApp({super.key});

  @override
  ConsumerState<FensyApp> createState() => _FensyAppState();
}

class _FensyAppState extends ConsumerState<FensyApp> {
  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(themeModeProvider);
    final liquidGlass = ref.watch(
      appSettingProvider.select((state) => state.liquidGlass),
    );

    return MaterialApp(
      title: 'Fensy',
      debugShowCheckedModeBanner: false,
      themeMode: themeMode,
      theme: watchAppTheme(ref, Brightness.light),
      darkTheme: watchAppTheme(ref, Brightness.dark),
      builder: (context, child) {
        final mediaQuery = MediaQuery.of(context);
        final glassOn = liquidGlass != LiquidGlassMode.none;
        return ViewScope(
          size: mediaQuery.size,
          isMobile: mediaQuery.size.width < 720,
          child: WindowHeaderContainer(
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: LiquidGlassScope(
                enabled: glassOn,
                quality: liquidGlass == LiquidGlassMode.ultra
                    ? LiquidGlassQuality.ultra
                    : LiquidGlassQuality.standard,
                child: LiquidGlassHost(
                  enabled: glassOn,
                  child: child ?? const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
      },
      localizationsDelegates: const [
        AppLocalizations.delegate,
        AppUiLocalizations.delegate,
        DefaultMaterialLocalizations.delegate,
        DefaultWidgetsLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.delegate.supportedLocales,
      home: const _AppRootRouter(),
    );
  }
}

/// Lives inside [MaterialApp]'s navigator route so Riverpod rebuilds always
/// mark the active `OverlayEntry` dirty across desktop and mobile platforms.
class _AppRootRouter extends ConsumerStatefulWidget {
  const _AppRootRouter();

  @override
  ConsumerState<_AppRootRouter> createState() => _AppRootRouterState();
}

class _AppRootRouterState extends ConsumerState<_AppRootRouter> {
  bool _syncBootstrapped = false;

  @override
  void initState() {
    super.initState();
    unawaited(ref.read(appModeProvider.notifier).ensureLoaded());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (ref.read(authProvider).status == AuthStatus.authenticated &&
          !_syncBootstrapped) {
        _syncBootstrapped = true;
        ref.read(pluginSyncProvider);
        ref.read(remoteConfigSyncProvider);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final authStatus = ref.watch(authProvider.select((s) => s.status));
    final bootstrapDone = ref.watch(
      remoteConfigSyncProvider.select((s) => s.bootstrapDone),
    );

    ref.listen<AuthStatus>(
      authProvider.select((s) => s.status),
      (prev, next) {
        if (next == AuthStatus.authenticated && !_syncBootstrapped) {
          _syncBootstrapped = true;
          ref.read(pluginSyncProvider);
          ref.read(remoteConfigSyncProvider);
        }
      },
    );

    return AnimatedSwitcher(
      duration: context.motionDuration(kMotionMedium),
      switchInCurve: kEaseOutStrong,
      switchOutCurve: kEaseInFast,
      child: switch (authStatus) {
        AuthStatus.checking => const _StartupPreparationScreen(
            key: ValueKey('auth-bootstrap'),
          ),
        AuthStatus.unauthenticated => const LoginView(
            key: ValueKey('auth-login'),
          ),
        AuthStatus.authenticated =>
          (!AppPaths.isTestEnvironment && !bootstrapDone)
              ? const _StartupPreparationScreen(
                  key: ValueKey('auth-bootstrap'),
                )
              : const HomeShell(
                  key: ValueKey('auth-home'),
                ),
      },
    );
  }
}

class _StartupPreparationScreen extends ConsumerWidget {
  const _StartupPreparationScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colorScheme = Theme.of(context).colorScheme;
    final syncState = ref.watch(remoteConfigSyncProvider);
    final pluginSyncMap = ref.watch(pluginSyncProvider);

    final activeDownloads = pluginSyncMap.values
        .where(
          (s) => s.status == PluginSyncStatus.syncing && s.progress > 0.0,
        )
        .toList();
    final syncedCount = pluginSyncMap.values
        .where((s) => s.status == PluginSyncStatus.synced && s.hasDatabase)
        .length;
    final totalDbTargets = pluginSyncMap.values
        .where((s) =>
            s.status == PluginSyncStatus.syncing ||
            s.status == PluginSyncStatus.synced ||
            s.status == PluginSyncStatus.failed)
        .length;

    // Only drive a determinate bar while real DB download bytes are flowing
    // or once bootstrap is completely done, preventing 100% -> 0% -> 100% jumps
    // from pre-existing cached DB states before sync verification starts.
    double? overallProgress;
    if (syncState.bootstrapDone) {
      overallProgress = 1.0;
    } else if (activeDownloads.isNotEmpty) {
      final sum =
          activeDownloads.fold<double>(0.0, (acc, s) => acc + s.progress);
      final doneWeight = syncedCount.toDouble();
      final denom = totalDbTargets > 0 ? totalDbTargets : activeDownloads.length;
      overallProgress = ((doneWeight + sum) / denom).clamp(0.02, 0.98);
    }

    return Scaffold(
      backgroundColor: SurfaceLevel.page.colorOf(colorScheme),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 24),
              padding: const EdgeInsets.all(28),
              decoration: ShapeDecoration(
                shape: AppShape.xl,
                color: SurfaceLevel.card.colorOf(colorScheme),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 60,
                    height: 60,
                    decoration: ShapeDecoration(
                      shape: AppShape.lg,
                      color: colorScheme.primaryContainer,
                    ),
                    child: Icon(
                      syncState.bootstrapFailed
                          ? Icons.cloud_off_rounded
                          : Icons.auto_awesome_rounded,
                      size: 30,
                      color: syncState.bootstrapFailed
                          ? colorScheme.error
                          : colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    syncState.bootstrapFailed
                        ? 'Setup Interrupted'
                        : 'Starting Fensy',
                    style: AppTextStyle.title2.of(context, emphasized: true),
                    textAlign: TextAlign.center,
                  ),
                  if (syncState.bootstrapFailed) ...[
                    const SizedBox(height: 8),
                    Text(
                      syncState.errorMessage ??
                          'Could not reach server to finish setup.',
                      style: AppTextStyle.body.of(context).copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                  const SizedBox(height: 22),
                  ClipRSuperellipse(
                    borderRadius: AppRadius.full,
                    child: LinearProgressIndicator(
                      value: syncState.bootstrapFailed
                          ? 0.0
                          : (overallProgress ??
                              (AppPaths.isTestEnvironment ? 0.25 : null)),
                      minHeight: 6,
                      backgroundColor: SurfaceLevel.inset.colorOf(colorScheme),
                      valueColor: AlwaysStoppedAnimation(
                        syncState.bootstrapFailed
                            ? colorScheme.error
                            : colorScheme.primary,
                      ),
                    ),
                  ),
                  if (syncState.bootstrapFailed) ...[
                    const SizedBox(height: 22),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              shape: AppShape.md,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            onPressed: () => ref
                                .read(remoteConfigSyncProvider.notifier)
                                .skipBootstrap(),
                            child: const Text('Continue Offline'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: FilledButton(
                            style: FilledButton.styleFrom(
                              shape: AppShape.md,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            onPressed: () => ref
                                .read(remoteConfigSyncProvider.notifier)
                                .syncNow(force: true),
                            child: const Text('Retry'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: () => ref.read(authProvider.notifier).logout(),
                      child: const Text('Sign Out'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}




