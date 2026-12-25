import 'dart:async';

import 'package:dio/dio.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/auth/auth_config.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/core/profile_generator.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/plugins/plugin_sync_service.dart';
import 'package:fensy/providers/auth_provider.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

class RemoteConfigSyncState {
  final bool isSyncing;
  final bool bootstrapDone;
  final bool bootstrapFailed;
  final String bootstrapStage;
  final DateTime? lastSyncedAt;
  final int mihomoVersion;
  final String? mihomoSha256;
  final int chainHeight;
  final String? chainHash;
  final String? errorMessage;

  const RemoteConfigSyncState({
    this.isSyncing = false,
    this.bootstrapDone = false,
    this.bootstrapFailed = false,
    this.bootstrapStage = 'Preparing your catalog...',
    this.lastSyncedAt,
    this.mihomoVersion = 0,
    this.mihomoSha256,
    this.chainHeight = 0,
    this.chainHash,
    this.errorMessage,
  });

  RemoteConfigSyncState copyWith({
    bool? isSyncing,
    bool? bootstrapDone,
    bool? bootstrapFailed,
    String? bootstrapStage,
    DateTime? lastSyncedAt,
    int? mihomoVersion,
    String? mihomoSha256,
    int? chainHeight,
    String? chainHash,
    String? errorMessage,
    bool clearError = false,
  }) {
    return RemoteConfigSyncState(
      isSyncing: isSyncing ?? this.isSyncing,
      bootstrapDone: bootstrapDone ?? this.bootstrapDone,
      bootstrapFailed: bootstrapFailed ?? this.bootstrapFailed,
      bootstrapStage: bootstrapStage ?? this.bootstrapStage,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
      mihomoVersion: mihomoVersion ?? this.mihomoVersion,
      mihomoSha256: mihomoSha256 ?? this.mihomoSha256,
      chainHeight: chainHeight ?? this.chainHeight,
      chainHash: chainHash ?? this.chainHash,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    );
  }
}

final remoteConfigSyncProvider =
    StateNotifierProvider<RemoteConfigSyncNotifier, RemoteConfigSyncState>(
  (ref) => RemoteConfigSyncNotifier(ref),
);

/// Keeps local plugins and Mihomo YAML synchronized exclusively from the VPS
/// backend whenever authenticated or pushed live over QUIC.
///
/// Returning users with cached plugins enter Home immediately with zero startup
/// blocking; bundle refreshes run silently in the background after a cooldown.
class RemoteConfigSyncNotifier extends StateNotifier<RemoteConfigSyncState> {
  static const String prefLastBundleSyncKey =
      'fensy_remote_bundle_last_synced_at';
  static const Duration bundleSyncCooldown = Duration(minutes: 30);

  RemoteConfigSyncNotifier(this._ref, {Dio? dio})
      : _dio = dio ??
            createProxiedDio(
              baseOptions: BaseOptions(
                baseUrl: AuthConfig.apiBaseUrl,
                connectTimeout: const Duration(seconds: 10),
                receiveTimeout: const Duration(seconds: 15),
                headers: const {'Accept': 'application/json'},
              ),
            ),
        super(
          RemoteConfigSyncState(
            // Open straight into HomeShell whenever cached plugins already exist;
            // only block on the very first run when zero plugins are cached.
            bootstrapDone: AppPaths.isTestEnvironment ||
                PluginManager.instance.sources.isNotEmpty,
            bootstrapStage: 'Preparing your catalog...',
            mihomoVersion: ProfileGenerator.cachedRemoteMihomoVersion,
            mihomoSha256: ProfileGenerator.cachedRemoteMihomoSha,
          ),
        ) {
    _quicConfigSub = _ref.read(quicPresenceProvider).configUpdateStream.listen(
      (scope) {
        AppLogger.info('RemoteSync', 'Received QUIC push update ($scope)');
        unawaited(syncNow(force: true, triggerDbSync: true));
      },
    );
    _authSub = _ref.listen<AuthState>(
      authProvider,
      (prev, next) {
        if (next.status == AuthStatus.authenticated &&
            next.token != null &&
            (prev?.status != AuthStatus.authenticated ||
                prev?.token != next.token)) {
          _scheduleStartupSync();
        } else if (next.status == AuthStatus.unauthenticated &&
            prev?.status == AuthStatus.authenticated &&
            mounted) {
          _deferredSyncTimer?.cancel();
          _deferredSyncTimer = null;
          unawaited(_clearLastBundleSyncTime());
          try {
            _ref.read(pluginSyncProvider.notifier).cancelAll();
          } catch (_) {}
          state = state.copyWith(
            bootstrapDone: AppPaths.isTestEnvironment,
            bootstrapFailed: false,
            bootstrapStage: 'Preparing your catalog...',
          );
        }
      },
    );

    if (!AppPaths.isTestEnvironment) {
      final auth = _ref.read(authProvider);
      if (auth.status == AuthStatus.authenticated && auth.token != null) {
        _scheduleStartupSync();
      }
    }
  }

  final Ref _ref;
  final Dio _dio;
  StreamSubscription<String>? _quicConfigSub;
  ProviderSubscription<AuthState>? _authSub;
  Timer? _deferredSyncTimer;
  Future<void>? _inFlightSync;

  void _scheduleStartupSync() {
    _deferredSyncTimer?.cancel();
    if (AppPaths.isTestEnvironment) return;
    if (PluginManager.instance.sources.isEmpty) {
      // Fresh install / post-login: fetch lightweight plugin manifest bundle now.
      unawaited(syncNow(force: true));
      return;
    }
    // Returning user: keep Home unblocked and check cooldown before syncing.
    unawaited(_maybeScheduleDeferredBundleSync());
  }

  Future<void> _maybeScheduleDeferredBundleSync() async {
    final last = await readLastBundleSyncTime();
    if (!mounted) return;
    if (last != null &&
        DateTime.now().difference(last) < bundleSyncCooldown) {
      AppLogger.info(
        'RemoteSync',
        'Skipping startup bundle sync (last synced ${DateTime.now().difference(last).inMinutes}m ago).',
      );
      return;
    }
    _deferredSyncTimer?.cancel();
    _deferredSyncTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      unawaited(syncNow());
    });
  }

  static Future<DateTime?> readLastBundleSyncTime() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefLastBundleSyncKey);
      return raw != null ? DateTime.tryParse(raw) : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _saveLastBundleSyncTime(DateTime dt) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefLastBundleSyncKey, dt.toIso8601String());
    } catch (_) {}
  }

  static Future<void> _clearLastBundleSyncTime() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(prefLastBundleSyncKey);
    } catch (_) {}
  }

  void skipBootstrap() {
    if (!mounted) return;
    state = state.copyWith(
      bootstrapDone: true,
      bootstrapFailed: false,
      bootstrapStage: 'Ready',
    );
  }

  Future<void> syncNow({
    bool force = false,
    bool triggerDbSync = false,
  }) {
    final existing = _inFlightSync;
    if (existing != null) {
      return existing;
    }
    final future = _syncNowInternal(
      force: force,
      triggerDbSync: triggerDbSync,
    );
    _inFlightSync = future;
    future.whenComplete(() {
      if (identical(_inFlightSync, future)) {
        _inFlightSync = null;
      }
    });
    return future;
  }

  Future<void> _syncNowInternal({
    bool force = false,
    bool triggerDbSync = false,
  }) async {
    final auth = _ref.read(authProvider);
    final token = auth.token;
    if (auth.status != AuthStatus.authenticated ||
        token == null ||
        token.isEmpty) {
      return;
    }
    if (state.isSyncing) return;

    if (!force && PluginManager.instance.sources.isNotEmpty) {
      final last = await readLastBundleSyncTime();
      if (!mounted) return;
      if (last != null &&
          DateTime.now().difference(last) < bundleSyncCooldown) {
        return;
      }
    }

    final blockingBootstrap = !AppPaths.isTestEnvironment &&
        !state.bootstrapDone &&
        PluginManager.instance.sources.isEmpty;

    state = state.copyWith(
      isSyncing: true,
      bootstrapFailed: false,
      bootstrapStage: blockingBootstrap
          ? 'Syncing plugins from server...'
          : state.bootstrapStage,
      clearError: true,
    );
    try {
      final handshake = await SealedHandshake.generate();
      final res = await _dio.get<Map<String, dynamic>>(
        '/api/app/bundle',
        options: Options(
          headers: {
            'Authorization': 'Bearer $token',
            ...handshake.headers,
          },
          validateStatus: (status) => status != null && status < 500,
          extra: const {'skip_retry': true},
        ),
      );
      final rawEnvelope = res.data;
      if (!mounted) return;
      if (res.statusCode == 401) {
        AppLogger.warn('RemoteSync', 'Session rejected (401); signing out.');
        state = state.copyWith(isSyncing: false);
        unawaited(
          _ref
              .read(authProvider.notifier)
              .logout(notice: 'Session expired. Please sign in again.'),
        );
        return;
      }
      if (res.statusCode != 200 || rawEnvelope == null) {
        if (!AppPaths.isTestEnvironment &&
            !state.bootstrapDone &&
            PluginManager.instance.sources.isNotEmpty) {
          try {
            await _ref.read(pluginSyncProvider.notifier).ensureInitialized();
            unawaited(_prewarmLocalIndex());
          } catch (_) {}
          if (mounted) {
            state = state.copyWith(
              isSyncing: false,
              bootstrapDone: true,
              bootstrapFailed: false,
              bootstrapStage: 'Ready (Offline)',
              clearError: true,
            );
          }
          return;
        }
        state = state.copyWith(
          isSyncing: false,
          bootstrapFailed: !state.bootstrapDone,
          bootstrapStage: 'Server connection error',
          errorMessage: 'Unexpected server response (${res.statusCode})',
        );
        return;
      }

      final unsealed = await SealedVault.unsealEnvelope(
        envelope: rawEnvelope,
        handshake: handshake,
        sessionToken: token,
        expectedScope: 'bundle',
        pinnedServerSigningPubKey: AuthConfig.vaultServerSigningPubKey,
      );
      final data = unsealed.payload;

      // 1. Reconcile plugins strictly with server list (stored locally with randomized names)
      final rawPlugins = (data['plugins'] as List?) ?? const [];
      final remotePlugins = <RemotePluginPayload>[];
      for (final entry in rawPlugins) {
        if (entry is Map) {
          remotePlugins.add(
            RemotePluginPayload(
              id: entry['id']?.toString() ?? '',
              name: entry['name']?.toString() ?? '',
              version: entry['version']?.toString() ?? '1.0.0',
              sha256: entry['sha256']?.toString() ?? '',
              yamlContent: entry['yaml_content']?.toString() ?? '',
            ),
          );
        }
      }

      final pluginsChanged =
          await PluginManager.instance.syncFromRemote(remotePlugins);
      if (!mounted) return;

      // 2. Reconcile Mihomo configuration
      final mihomoMap = data['mihomo'] as Map?;
      var mihomoVersion = state.mihomoVersion;
      var mihomoSha = state.mihomoSha256;
      if (mihomoMap != null) {
        final content = mihomoMap['content']?.toString() ?? '';
        mihomoSha = mihomoMap['sha256']?.toString() ?? '';
        mihomoVersion = (mihomoMap['version'] as num?)?.toInt() ?? 0;

        final mihomoChanged = await ProfileGenerator.applyRemoteMihomoConfig(
          yamlContent: content,
          sha256: mihomoSha,
          version: mihomoVersion,
        );
        if (mihomoChanged && !AppPaths.isTestEnvironment) {
          AppLogger.info(
            'RemoteSync',
            'Applying updated Mihomo config v$mihomoVersion; restarting core...',
          );
          await MihomoController.instance.restart();
          if (!mounted) return;
        }
      }

      final syncedAt = DateTime.now();
      await _saveLastBundleSyncTime(syncedAt);

      final pluginSyncNotifier = _ref.read(pluginSyncProvider.notifier);
      await pluginSyncNotifier.ensureInitialized();
      if (!mounted) return;

      if (pluginsChanged) {
        _ref.read(installedSourcesProvider.notifier).state =
            PluginManager.instance.sources;
        _ref.read(enabledPluginIdsProvider.notifier).refresh();
        _ref.read(primarySourceProvider.notifier).refresh();
        _ref.read(activeSourceProvider.notifier).state =
            _ref.read(modePrimarySourceProvider);
        await pluginSyncNotifier.reinitializeAfterRemoteSync(
          awaitInitialDownloads: false,
        );
      }

      // Non-blocking background handoff: avoid double-enqueueing right after
      // reinitializeAfterRemoteSync unless a live push explicitly forced sync.
      if (triggerDbSync || !pluginsChanged) {
        pluginSyncNotifier.scheduleBackgroundSync(force: triggerDbSync);
      }

      if (!AppPaths.isTestEnvironment) {
        final localIndex = _ref.read(localIndexServiceProvider);
        if (!state.bootstrapDone && localIndex.isReady) {
          await _prewarmLocalIndex();
        } else {
          unawaited(_prewarmLocalIndex());
        }
      }

      if (!mounted) return;
      state = state.copyWith(
        isSyncing: false,
        bootstrapDone: true,
        bootstrapFailed: false,
        bootstrapStage: 'Ready',
        lastSyncedAt: syncedAt,
        mihomoVersion: mihomoVersion,
        mihomoSha256: mihomoSha,
        chainHeight: unsealed.chainHeight,
        chainHash: unsealed.chainHash,
        clearError: true,
      );
    } catch (e) {
      if (e is DioException && e.response?.statusCode == 401) {
        AppLogger.warn('RemoteSync', 'Session rejected (401); signing out.');
        if (mounted) {
          state = state.copyWith(isSyncing: false);
        }
        unawaited(
          _ref
              .read(authProvider.notifier)
              .logout(notice: 'Session expired. Please sign in again.'),
        );
        return;
      }
      AppLogger.warn('RemoteSync', 'Server bundle sync failed: $e');
      if (!AppPaths.isTestEnvironment &&
          !state.bootstrapDone &&
          PluginManager.instance.sources.isNotEmpty) {
        try {
          await _ref.read(pluginSyncProvider.notifier).ensureInitialized();
          unawaited(_prewarmLocalIndex());
        } catch (_) {}
        if (mounted) {
          state = state.copyWith(
            isSyncing: false,
            bootstrapDone: true,
            bootstrapFailed: false,
            bootstrapStage: 'Ready (Offline)',
            clearError: true,
          );
        }
        return;
      }
      if (mounted) {
        state = state.copyWith(
          isSyncing: false,
          bootstrapFailed: !state.bootstrapDone,
          bootstrapStage: 'Unable to reach server',
          errorMessage: 'Sync failed: $e',
        );
      }
    }
  }

  Future<void> _prewarmLocalIndex() async {
    final localIndex = _ref.read(localIndexServiceProvider);
    final enabledSources = PluginManager.instance.enabledSources
        .where((s) =>
            !s.manifest.isLiveTv &&
            s.manifest.type.trim().toLowerCase() != 'html-live')
        .toList();
    if (!localIndex.isReady && enabledSources.isNotEmpty) {
      for (final s in enabledSources) {
        await localIndex.ensureMountedForPlugin(
          filename: s.manifest.database?.filename,
          pluginId: s.manifest.id,
          preserveOtherPlugins: true,
        );
      }
    }
    if (!localIndex.isReady) return;
    await Future.wait([
      _ref.read(watchHistoryProvider.notifier).ensureLoaded(),
      _ref.read(favoritesProvider.notifier).ensureLoaded(),
    ]);
    var enabledIds = _ref.read(enabledPluginIdsProvider);
    if (enabledIds.isEmpty && enabledSources.isNotEmpty) {
      _ref.read(enabledPluginIdsProvider.notifier).refresh();
      enabledIds = _ref.read(enabledPluginIdsProvider);
    }
    final history = _ref
        .read(watchHistoryProvider)
        .where((h) =>
            enabledIds.isEmpty ||
            h.pluginId == null ||
            enabledIds.contains(h.pluginId))
        .toList();
    final favIds = _ref
        .read(favoritesProvider)
        .where((f) =>
            enabledIds.isEmpty ||
            f.pluginId == null ||
            enabledIds.contains(f.pluginId))
        .map((f) => f.id)
        .toList();
    await localIndex.prewarmHomeFeed(
      history: history,
      favoriteIds: favIds,
      pluginIds: enabledIds,
    );
  }

  @override
  void dispose() {
    _deferredSyncTimer?.cancel();
    _quicConfigSub?.cancel();
    _authSub?.close();
    try {
      _dio.close(force: true);
    } catch (_) {}
    super.dispose();
  }
}
