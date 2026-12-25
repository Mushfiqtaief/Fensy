import 'dart:async';

import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/network/service_probe_engine.dart';
import 'package:fensy/core/providers/mihomo_telemetry_providers.dart';
import 'package:fensy/enum/enum.dart';
import 'package:fensy/models/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

export 'package:fensy/core/providers/mihomo_telemetry_providers.dart';
export 'package:fensy/core/providers/service_status_provider.dart';
export 'package:fensy/providers/developer_mode_provider.dart';
export 'package:fensy/providers/theme_providers.dart';

// --- App Shell & Layout ---

final viewSizeProvider = StateProvider<Size>((ref) => const Size(1280, 800));
final sideWidthProvider = StateProvider<double>((ref) => 200.0);
final viewModeProvider = Provider<ViewMode>((ref) {
  final size = ref.watch(viewSizeProvider);
  return size.width < 720 ? ViewMode.mobile : ViewMode.desktop;
});
final isMobileViewProvider = Provider<bool>((ref) {
  return ref.watch(viewModeProvider) == ViewMode.mobile;
});
final windowBlurProvider = StateProvider<double?>((ref) => null);
final safeModeProvider = Provider<bool>((ref) => false);
final versionProvider = Provider<int>((ref) => 11);

// --- Core Status & Lifecycle ---

final isStartProvider = Provider<bool>((ref) {
  return ref.watch(currentCoreStatusProvider) == MihomoStatus.running;
});

final suspendProvider = StateProvider<bool>((ref) => false);

final runTimeProvider = Provider<int>((ref) {
  // Approximate uptime counter in ms
  return 3600000;
});

// --- Profiles ---

final profilesProvider = Provider<List<Profile>>((ref) {
  return [
    Profile(
      id: 'six_profile_default',
      name: 'SiX6',
      type: ProfileType.url,
      url: 'https://six.network/subscription',
      updatedAt: DateTime.now(),
      total: 0,
      upload: 0,
      download: 0,
    ),
  ];
});

final currentProfileProvider = Provider<Profile?>((ref) {
  final profiles = ref.watch(profilesProvider);
  return profiles.isNotEmpty ? profiles.first : null;
});

// --- Service Targets ---


final enabledServiceTargetsProvider = Provider<List<String>>((ref) {
  return kAllServiceTargets.map((t) => t.id).toList();
});

final serviceTargetsProvider = Provider<List<ServiceTargetInfo>>((ref) {
  return kAllServiceTargets;
});

// --- Dashboard State & Settings ---

class DashboardState {
  const DashboardState({
    required this.dashboardWidgets,
  });

  final List<DashboardWidget> dashboardWidgets;
}

final dashboardStateProvider = Provider<DashboardState>((ref) {
  return const DashboardState(
    dashboardWidgets: [
      DashboardWidget.currentOutbound,
      DashboardWidget.networkSpeed,
      DashboardWidget.outboundMode,
      DashboardWidget.networkTakeover,
      DashboardWidget.intranetIp,
      DashboardWidget.profiles,
      DashboardWidget.serviceStatus,
      DashboardWidget.memoryInfo,
      DashboardWidget.connectionStats,
      DashboardWidget.proxyGroups,
    ],
  );
});

class AppSettingState {
  const AppSettingState({
    this.hideIp = false,
    this.sidebarExpanded = true,
    this.tabAnimation = TabAnimation.fade,
    this.floatingNavigationBar = true,
    this.liquidGlass = LiquidGlassMode.standard,
    this.locale = 'en',
    this.autoLaunch = false,
    this.dashboardWidgets = const [
      DashboardWidget.currentOutbound,
      DashboardWidget.networkSpeed,
      DashboardWidget.outboundMode,
      DashboardWidget.networkTakeover,
      DashboardWidget.intranetIp,
      DashboardWidget.profiles,
      DashboardWidget.serviceStatus,
      DashboardWidget.memoryInfo,
      DashboardWidget.connectionStats,
      DashboardWidget.proxyGroups,
    ],
  });

  final bool hideIp;
  final bool sidebarExpanded;
  final TabAnimation tabAnimation;
  final bool floatingNavigationBar;
  final LiquidGlassMode liquidGlass;
  final String locale;
  final bool autoLaunch;
  final List<DashboardWidget> dashboardWidgets;

  AppSettingState copyWith({
    bool? hideIp,
    bool? sidebarExpanded,
    TabAnimation? tabAnimation,
    bool? floatingNavigationBar,
    LiquidGlassMode? liquidGlass,
    String? locale,
    bool? autoLaunch,
    List<DashboardWidget>? dashboardWidgets,
  }) {
    return AppSettingState(
      hideIp: hideIp ?? this.hideIp,
      sidebarExpanded: sidebarExpanded ?? this.sidebarExpanded,
      tabAnimation: tabAnimation ?? this.tabAnimation,
      floatingNavigationBar: floatingNavigationBar ?? this.floatingNavigationBar,
      liquidGlass: liquidGlass ?? this.liquidGlass,
      locale: locale ?? this.locale,
      autoLaunch: autoLaunch ?? this.autoLaunch,
      dashboardWidgets: dashboardWidgets ?? this.dashboardWidgets,
    );
  }
}

class AppSettingNotifier extends StateNotifier<AppSettingState> {
  AppSettingNotifier() : super(const AppSettingState()) {
    _initFuture = _loadFromPrefs();
  }

  Future<void>? _initFuture;
  bool _hasUpdated = false;

  static const _keyFloatingNavBar = 'setting_floating_nav_bar';
  static const _keyTabAnimation = 'setting_tab_animation';
  static const _keyLiquidGlass = 'setting_liquid_glass';

  Future<void> _loadFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_hasUpdated) return;

      final floating = prefs.getBool(_keyFloatingNavBar) ?? true;
      final animStr = prefs.getString(_keyTabAnimation);
      final anim = TabAnimation.values.firstWhere(
        (a) => a.name == animStr,
        orElse: () => TabAnimation.fade,
      );
      final glassStr = prefs.getString(_keyLiquidGlass);
      final glass = LiquidGlassMode.values.firstWhere(
        (m) => m.name == glassStr,
        orElse: () => LiquidGlassMode.standard,
      );

      if (!_hasUpdated) {
        state = state.copyWith(
          floatingNavigationBar: floating,
          tabAnimation: anim,
          liquidGlass: glass,
        );
      }
    } catch (_) {}
  }

  Future<void> update(AppSettingState Function(AppSettingState) fn) async {
    _hasUpdated = true;
    if (_initFuture != null) {
      await _initFuture;
    }
    state = fn(state);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_keyFloatingNavBar, state.floatingNavigationBar);
      await prefs.setString(_keyTabAnimation, state.tabAnimation.name);
      await prefs.setString(_keyLiquidGlass, state.liquidGlass.name);
    } catch (_) {}
  }
}

final appSettingProvider =
    StateNotifierProvider<AppSettingNotifier, AppSettingState>((ref) {
  return AppSettingNotifier();
});
