import 'dart:math' as math;

import 'package:fensy/core/network/network_watcher.dart';
import 'package:fensy/player/ui/mini_player_dock.dart';
import 'package:fensy/plugins/models/plugin_sync_state.dart';
import 'package:fensy/plugins/plugin_sync_service.dart';
import 'package:fensy/views/downloads/downloads_state.dart';
import 'package:fensy/providers/providers.dart';
import 'package:fensy/ui/context.dart';
import 'package:fensy/ui/fixed_navigation_bar.dart';
import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/ui/inherited.dart';
import 'package:fensy/ui/motion.dart';
import 'package:fensy/ui/navigation_dock.dart';
import 'package:fensy/ui/shape.dart';
import 'package:fensy/ui/sidebar.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/home/nav_pages.dart';
import 'package:fensy/views/search/search_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Desktop breakpoint: at and above this the sidebar shows, below it the dock.
const double kDesktopBreakpoint = 720;

class FensyDestination {
  const FensyDestination({
    required this.glyph,
    required this.label,
    required this.builder,
  });

  final Glyph glyph;
  final String label;
  final Widget Function() builder;
}

final destinationsProvider = Provider<List<FensyDestination>>((ref) {
  return [
    FensyDestination(
      glyph: NavGlyphs.home,
      label: 'Home',
      builder: () => const LibraryPage(),
    ),
    FensyDestination(
      glyph: NavGlyphs.downloads,
      label: 'Downloads',
      builder: () => const DownloadsPage(),
    ),
    FensyDestination(
      glyph: NavGlyphs.favourites,
      label: 'Favourites',
      builder: () => const FavouritesPage(),
    ),
    FensyDestination(
      glyph: NavGlyphs.settings,
      label: 'Settings',
      builder: () => const SettingsPage(),
    ),
  ];
});

final selectedIndexProvider = StateProvider<int>((ref) => 0);
final sidebarExpandedProvider = StateProvider<bool>((ref) => true);

class _SelectTabIntent extends Intent {
  const _SelectTabIntent(this.index);
  final int index;
}

class _OpenSearchIntent extends Intent {
  const _OpenSearchIntent();
}

class HomeShell extends ConsumerWidget {
  const HomeShell({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final destinations = ref.watch(destinationsProvider);
    final rawIndex = ref.watch(selectedIndexProvider);
    final selectedIndex = rawIndex.clamp(
      0,
      math.max(0, destinations.length - 1),
    ).toInt();
    final expanded = ref.watch(sidebarExpandedProvider);
    final colorScheme = Theme.of(context).colorScheme;
    final networkStatus = ref.watch(networkStatusProvider);
    final isOffline = networkStatus == NetworkStatus.offline;

    final shortcuts = <ShortcutActivator, Intent>{
      const SingleActivator(LogicalKeyboardKey.digit1, control: true):
          const _SelectTabIntent(0),
      const SingleActivator(LogicalKeyboardKey.digit2, control: true):
          const _SelectTabIntent(1),
      const SingleActivator(LogicalKeyboardKey.digit3, control: true):
          const _SelectTabIntent(2),
      const SingleActivator(LogicalKeyboardKey.digit4, control: true):
          const _SelectTabIntent(3),
      const SingleActivator(LogicalKeyboardKey.keyF, control: true):
          const _OpenSearchIntent(),
      const SingleActivator(LogicalKeyboardKey.digit1, meta: true):
          const _SelectTabIntent(0),
      const SingleActivator(LogicalKeyboardKey.digit2, meta: true):
          const _SelectTabIntent(1),
      const SingleActivator(LogicalKeyboardKey.digit3, meta: true):
          const _SelectTabIntent(2),
      const SingleActivator(LogicalKeyboardKey.digit4, meta: true):
          const _SelectTabIntent(3),
      const SingleActivator(LogicalKeyboardKey.keyF, meta: true):
          const _OpenSearchIntent(),
    };

    final actions = <Type, Action<Intent>>{
      _SelectTabIntent: CallbackAction<_SelectTabIntent>(
        onInvoke: (intent) =>
            ref.read(selectedIndexProvider.notifier).state = intent.index,
      ),
      _OpenSearchIntent: CallbackAction<_OpenSearchIntent>(
        onInvoke: (intent) => SearchDialog.show(context),
      ),
    };

    return Focus(
      autofocus: true,
      child: Shortcuts(
        shortcuts: shortcuts,
        child: Actions(
          actions: actions,
          child: LayoutBuilder(
            builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= kDesktopBreakpoint;

        final body = Column(
          children: [
            AnimatedSize(
              duration: context.motionDuration(kMotionMedium),
              curve: kEaseOutStrong,
              alignment: Alignment.topCenter,
              child: isOffline
                  ? Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 6,
                      ),
                      color: colorScheme.errorContainer,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.wifi_off,
                            size: 16,
                            color: colorScheme.onErrorContainer,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            'Offline',
                            style: AppTextStyle.caption1.of(context).copyWith(
                                  color: colorScheme.onErrorContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                          ),
                        ],
                      ),
                    )
                  : const SizedBox(width: double.infinity, height: 0),
            ),
            const _BackgroundSyncHairline(),
            Expanded(
              child: _HomeTabStack(
                selectedIndex: selectedIndex,
                destinations: destinations,
              ),
            ),
          ],
        );

        if (isDesktop) {
          final page = SurfaceLevel.page.colorOf(colorScheme);
          final chrome = colorScheme.chromeSurface;

          return ViewScope(
            size: constraints.biggest,
            isMobile: false,
            child: Material(
              color: page,
              child: Row(
                children: [
                  Material(
                    color: chrome,
                    shape: BorderDirectional(
                      end: Divider.createBorderSide(context),
                    ),
                    child: _HomeSidebar(
                      destinations: destinations,
                      selectedIndex: selectedIndex,
                      expanded: expanded,
                    ),
                  ),
                  Expanded(
                    child: Material(
                      color: page,
                      child: Stack(
                        children: [
                          Positioned.fill(child: RepaintBoundary(child: body)),
                          const Positioned(
                            right: 20,
                            bottom: 20,
                            width: 360,
                            child: RepaintBoundary(child: MiniPlayerDock()),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final floatingNavBar = ref.watch(
          appSettingProvider.select((s) => s.floatingNavigationBar),
        );
        final bottomInset = floatingNavBar
            ? NavigationDock.insetOf(context)
            : FixedNavigationBar.heightOf(context);

        return ViewScope(
          size: constraints.biggest,
          isMobile: true,
          child: Material(
            color: SurfaceLevel.page.colorOf(colorScheme),
            child: Stack(
              children: [
                Positioned.fill(
                  child: BottomInsetScope(
                    inset: bottomInset,
                    child: RepaintBoundary(child: body),
                  ),
                ),
                PositionedDirectional(
                  start: 12,
                  end: 12,
                  bottom: bottomInset + 8,
                  child: const RepaintBoundary(child: MiniPlayerDock()),
                ),
                PositionedDirectional(
                  start: 0,
                  end: 0,
                  bottom: 0,
                  child: _HomeBottomNav(
                    destinations: destinations,
                    selectedIndex: selectedIndex,
                    floatingNavBar: floatingNavBar,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
    ),
    ),
    );
  }
}

class _HomeTabStack extends StatefulWidget {
  final int selectedIndex;
  final List<FensyDestination> destinations;

  const _HomeTabStack({
    required this.selectedIndex,
    required this.destinations,
  });

  @override
  State<_HomeTabStack> createState() => _HomeTabStackState();
}

class _HomeTabStackState extends State<_HomeTabStack>
    with SingleTickerProviderStateMixin {
  final Set<String> _activatedTabs = <String>{};

  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: kMotionFast,
    value: 1.0,
  );
  late final Animation<double> _opacity = CurvedAnimation(
    parent: _controller,
    curve: kEaseOutStrong,
  ).drive(Tween<double>(begin: 0.35, end: 1.0));

  void _markSelectedActivated() {
    if (widget.selectedIndex >= 0 &&
        widget.selectedIndex < widget.destinations.length) {
      _activatedTabs.add(widget.destinations[widget.selectedIndex].label);
    }
  }

  @override
  void initState() {
    super.initState();
    _markSelectedActivated();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _controller.duration = context.motionDuration(kMotionFast);
  }

  @override
  void didUpdateWidget(covariant _HomeTabStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    _markSelectedActivated();
    if (oldWidget.selectedIndex != widget.selectedIndex) {
      final duration = context.motionDuration(kMotionFast);
      _controller.duration = duration;
      if (duration == Duration.zero) {
        _controller.value = 1.0;
      } else {
        _controller.forward(from: 0.0);
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _markSelectedActivated();
    return FadeTransition(
      opacity: _opacity,
      child: IndexedStack(
        index: widget.selectedIndex,
        children: [
          for (final d in widget.destinations)
            RepaintBoundary(
              key: ValueKey(d.label),
              child: _activatedTabs.contains(d.label)
                  ? d.builder()
                  : const SizedBox.shrink(),
            ),
        ],
      ),
    );
  }
}

class _HomeSidebar extends ConsumerWidget {
  final List<FensyDestination> destinations;
  final int selectedIndex;
  final bool expanded;

  const _HomeSidebar({
    required this.destinations,
    required this.selectedIndex,
    required this.expanded,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activeDownloads = ref.watch(
      downloadsProvider.select(
        (tasks) => tasks.where((t) => t.isDownloading).length,
      ),
    );

    return NavigationSidebar(
      destinations: [
        for (final d in destinations)
          SidebarDestination(
            glyph: d.glyph,
            label: d.label == 'Downloads' && activeDownloads > 0
                ? 'Downloads ($activeDownloads)'
                : d.label,
          ),
      ],
      selectedIndex: selectedIndex,
      expanded: expanded,
      onSelected: (index) =>
          ref.read(selectedIndexProvider.notifier).state = index,
      onToggle: () => ref
          .read(sidebarExpandedProvider.notifier)
          .state = !expanded,
    );
  }
}

class _HomeBottomNav extends ConsumerWidget {
  final List<FensyDestination> destinations;
  final int selectedIndex;
  final bool floatingNavBar;

  const _HomeBottomNav({
    required this.destinations,
    required this.selectedIndex,
    required this.floatingNavBar,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activeDownloads = ref.watch(
      downloadsProvider.select(
        (tasks) => tasks.where((t) => t.isDownloading).length,
      ),
    );

    final destList = [
      for (final d in destinations)
        NavigationDockDestination(
          glyph: d.glyph,
          label: d.label == 'Downloads' && activeDownloads > 0
              ? 'Downloads ($activeDownloads)'
              : d.label,
        ),
    ];

    if (floatingNavBar) {
      return NavigationDock(
        destinations: destList,
        selectedIndex: selectedIndex,
        onSelected: (index) =>
            ref.read(selectedIndexProvider.notifier).state = index,
      );
    }
    return FixedNavigationBar(
      destinations: destList,
      selectedIndex: selectedIndex,
      onSelected: (index) =>
          ref.read(selectedIndexProvider.notifier).state = index,
    );
  }
}

/// Quiet 2px top progress hairline shown only while a plugin DB downloads
/// silently in the background. Zero text, zero layout shift.
class _BackgroundSyncHairline extends ConsumerWidget {
  const _BackgroundSyncHairline();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activeProgress = ref.watch(
      pluginSyncProvider.select((map) {
        double? best;
        for (final s in map.values) {
          if (s.status == PluginSyncStatus.syncing &&
              s.progress > 0.0 &&
              s.progress < 1.0) {
            best = best == null ? s.progress : (s.progress > best ? s.progress : best);
          }
        }
        return best;
      }),
    );
    final isVisible = activeProgress != null;
    final colorScheme = Theme.of(context).colorScheme;

    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: isVisible ? 1.0 : 0.0,
        duration: context.motionDuration(kMotionFast),
        curve: kEaseOutStrong,
        child: SizedBox(
          height: 2,
          width: double.infinity,
          child: isVisible
              ? LinearProgressIndicator(
                  value: activeProgress,
                  minHeight: 2,
                  backgroundColor: Colors.transparent,
                  valueColor: AlwaysStoppedAnimation(colorScheme.primary),
                )
              : const SizedBox.shrink(),
        ),
      ),
    );
  }
}

/// Empty-state placeholder matching SiX's hollow status presentation.
class FensyEmptyStatus extends StatelessWidget {
  const FensyEmptyStatus({
    super.key,
    required this.title,
    this.message,
    this.glyph,
    this.action,
  });

  final String title;
  final String? message;
  final Glyph? glyph;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final hasMessage = message != null && message!.trim().isNotEmpty;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (glyph != null) ...[
                Container(
                  width: 72,
                  height: 72,
                  decoration: ShapeDecoration(
                    shape: AppShape.xl,
                    color: SurfaceLevel.block.colorOf(colorScheme),
                  ),
                  child: Center(
                    child: GlyphIcon(
                      glyph!,
                      size: 32,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
              ],
              Text(
                title,
                textAlign: TextAlign.center,
                style: AppTextStyle.title3.of(context, emphasized: true),
              ),
              if (hasMessage) ...[
                const SizedBox(height: 8),
                Text(
                  message!,
                  textAlign: TextAlign.center,
                  style: AppTextStyle.subheadline
                      .of(context)
                      .copyWith(color: colorScheme.onSurfaceVariant),
                ),
              ],
              if (action != null) ...[
                const SizedBox(height: 24),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}



