import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/auth/auth_config.dart';
import 'package:fensy/core/engine/fensy_engine_bridge.dart';
import 'package:fensy/core/network/network_watcher.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/core/security/encrypted_db_vault.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/local_index_builder.dart';
import 'package:fensy/plugins/models/plugin_sync_state.dart';
import 'package:fensy/plugins/models/source_manifest.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/providers/auth_provider.dart';

class _QueuedSyncJob {
  _QueuedSyncJob({
    required this.manifest,
    required this.priority,
    required this.force,
  });

  final SourceManifest manifest;
  int priority;
  bool force;
  final List<Completer<void>> _waiters = [];

  void addWaiter(Completer<void> c) {
    _waiters.add(c);
  }

  void completeAll() {
    for (final w in _waiters) {
      if (!w.isCompleted) w.complete();
    }
    _waiters.clear();
  }
}

class PluginSyncService extends StateNotifier<Map<String, PluginSyncState>> {
  PluginSyncService({Dio? customDio, Ref? ref})
      : _dio = customDio ?? createProxiedDio(),
        _ownsDio = customDio == null,
        _ref = ref,
        super(const {}) {
    if (_ref != null && !AppPaths.isTestEnvironment) {
      _playbackSub = _ref.listen<bool>(
        playbackProvider.select((s) => s.isPlaying),
        (prev, next) {
          if (prev == true && next == false) {
            unawaited(_pumpQueue());
          }
        },
      );
      _networkSub = _ref.listen<NetworkStatus>(
        networkStatusProvider,
        (prev, next) {
          if (prev == NetworkStatus.offline && next == NetworkStatus.online) {
            _consecutiveFailures.clear();
            _retryAfter.clear();
            scheduleBackgroundSync();
          }
        },
      );
    }
    _initFuture = _initStates();
  }

  static const String _prefCheckedAtPrefix = 'fensy_plugin_checked_at_';
  static const String _prefSyncedAtPrefix = 'fensy_plugin_synced_at_';
  static const List<Duration> _backoffSteps = [
    Duration(minutes: 5),
    Duration(minutes: 15),
    Duration(minutes: 60),
  ];

  final Dio _dio;
  final bool _ownsDio;
  final Ref? _ref;
  Future<void>? _initFuture;
  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, Future<void>> _inFlightSyncs = {};
  final Map<String, DateTime> _lastCheckedAt = {};
  final Map<String, int> _consecutiveFailures = {};
  final Map<String, DateTime> _retryAfter = {};
  final List<_QueuedSyncJob> _queue = [];
  String? _activeQueueJobId;
  bool _pumpingQueue = false;
  Timer? _periodicSyncTimer;
  Timer? _settleTimer;
  ProviderSubscription<bool>? _playbackSub;
  ProviderSubscription<NetworkStatus>? _networkSub;
  bool _autoSyncEnabled = true;
  int _autoSyncIntervalHours = 6;
  bool _isDisposed = false;

  bool _isLiveSource(SourceManifest manifest) =>
      manifest.isLiveTv || manifest.type.trim().toLowerCase() == 'html-live';

  Future<void> enqueueSync(
    SourceManifest manifest, {
    int? priority,
    bool force = false,
  }) =>
      _enqueueSyncJob(manifest, priority: priority, force: force);

  Future<void> ensureInitialized() => _initFuture ?? Future.value();

  Map<String, String> _authHeadersForUrl(String url) {
    if (_ref == null || !url.startsWith(AuthConfig.apiBaseUrl)) {
      return const {};
    }
    final tok = _ref.read(authProvider).token;
    if (tok == null || tok.isEmpty) return const {};
    return {'Authorization': 'Bearer $tok'};
  }

  Future<void> reinitializeAfterRemoteSync({
    bool awaitInitialDownloads = false,
  }) {
    _initFuture = _initStates(awaitInitialDownloads: awaitInitialDownloads);
    return _initFuture!;
  }

  /// Returns true when at least one enabled plugin declares a cloud database
  /// URL that is not yet synced locally on disk.
  bool hasMissingRequiredDatabases() {
    for (final s in PluginManager.instance.enabledSources) {
      final db = s.manifest.database;
      if (db == null || !db.enabled || db.url.isEmpty) continue;
      final st = getState(s.manifest.id);
      if (!st.hasDatabase) {
        return true;
      }
    }
    return false;
  }

  /// Returns true if [manifest] should be checked/synced now based on local DB
  /// presence, auto-sync settings, per-plugin interval, and last checked/synced time.
  bool isSyncDue(
    SourceManifest manifest, {
    DateTime? now,
    Map<String, DateTime>? checkedMap,
  }) {
    final db = manifest.database;
    if (db == null || !db.enabled || db.url.isEmpty) return false;
    final st = getState(manifest.id);
    if (!st.hasDatabase) return true;
    if (!_autoSyncEnabled) return false;
    final effectiveIntervalHours =
        db.syncIntervalHours > 0 ? db.syncIntervalHours : _autoSyncIntervalHours;
    final effectiveNow = now ?? DateTime.now();
    final map = checkedMap ?? _lastCheckedAt;
    final lastTouch = map[manifest.id] ?? st.lastSyncedAt;
    if (lastTouch == null) return true;
    return effectiveNow.difference(lastTouch) >=
        Duration(hours: effectiveIntervalHours);
  }

  bool _isBackedOff(String pluginId, {DateTime? now}) {
    final retryAt = _retryAfter[pluginId];
    if (retryAt == null) return false;
    return (now ?? DateTime.now()).isBefore(retryAt);
  }

  void _recordFailureBackoff(String pluginId) {
    final count = (_consecutiveFailures[pluginId] ?? 0) + 1;
    _consecutiveFailures[pluginId] = count;
    final step = _backoffSteps[(count - 1).clamp(0, _backoffSteps.length - 1)];
    _retryAfter[pluginId] = DateTime.now().add(step);
  }

  void _clearBackoff(String pluginId) {
    _consecutiveFailures.remove(pluginId);
    _retryAfter.remove(pluginId);
  }

  int _priorityFor(SourceManifest manifest, {required bool force}) {
    if (force) return 0;
    final st = getState(manifest.id);
    if (st.hasDatabase) return 3;
    final primary = _ref?.read(modePrimarySourceProvider) ??
        PluginManager.instance.activeSource;
    if (primary != null && primary.manifest.id == manifest.id) return 0;
    final modeSources = _ref?.read(modeSourcesProvider);
    if (modeSources != null &&
        modeSources.any((s) => s.manifest.id == manifest.id)) {
      return 1;
    }
    return 2;
  }

  Future<void> _enqueueSyncJob(
    SourceManifest manifest, {
    int? priority,
    bool force = false,
    bool pump = true,
  }) {
    final db = manifest.database;
    if (db == null || !db.enabled || db.url.isEmpty) {
      return Future.value();
    }
    final pluginId = manifest.id;
    final effectivePriority = priority ?? _priorityFor(manifest, force: force);

    if (force) {
      _clearBackoff(pluginId);
    }

    // If this plugin is already executing, attach to its in-flight future.
    final active = _inFlightSyncs[pluginId];
    if (active != null && _activeQueueJobId == pluginId) {
      return active;
    }

    final completer = Completer<void>();
    final existingIdx =
        _queue.indexWhere((j) => j.manifest.id == pluginId);
    if (existingIdx >= 0) {
      final existing = _queue[existingIdx];
      if (effectivePriority < existing.priority) {
        existing.priority = effectivePriority;
      }
      if (force) {
        existing.force = true;
      }
      existing.addWaiter(completer);
    } else {
      final job = _QueuedSyncJob(
        manifest: manifest,
        priority: effectivePriority,
        force: force,
      )..addWaiter(completer);
      _queue.add(job);
    }

    _queue.sort((a, b) => a.priority.compareTo(b.priority));
    if (pump) {
      unawaited(_pumpQueue());
    }
    return completer.future;
  }

  Future<void> _pumpQueue() async {
    if (_isDisposed || _pumpingQueue || _activeQueueJobId != null) return;
    _pumpingQueue = true;
    try {
      while (!_isDisposed && _queue.isNotEmpty && _activeQueueJobId == null) {
        _queue.sort((a, b) => a.priority.compareTo(b.priority));
        final next = _queue.first;

        if (!next.force && _ref != null && !AppPaths.isTestEnvironment) {
          final isOffline =
              _ref.read(networkStatusProvider) == NetworkStatus.offline;
          if (isOffline) {
            break;
          }
          if (next.priority >= 3) {
            final isPlaying = _ref.read(playbackProvider).isPlaying;
            if (isPlaying) {
              break;
            }
          }
        }

        _queue.removeAt(0);
        final pluginId = next.manifest.id;
        _activeQueueJobId = pluginId;
        try {
          await syncDatabase(next.manifest, force: next.force);
        } catch (_) {
          // Errors are already logged and reflected in plugin state/backoff.
        } finally {
          _activeQueueJobId = null;
          next.completeAll();
        }
      }
    } finally {
      _pumpingQueue = false;
    }
  }

  /// Schedules enabled cloud-DB plugins into the prioritized serial background
  /// queue, respecting `isSyncDue` and failure backoff unless [force] is true.
  void scheduleBackgroundSync({
    bool onlyMissing = false,
    bool force = false,
    Duration delay = Duration.zero,
  }) {
    if (_isDisposed) return;
    void run() {
      if (_isDisposed) return;
      final now = DateTime.now();
      var enqueuedAny = false;
      for (final s in PluginManager.instance.enabledSources) {
        final manifest = s.manifest;
        final db = manifest.database;
        if (db == null || !db.enabled || db.url.isEmpty) continue;
        final st = getState(manifest.id);
        if (onlyMissing && st.hasDatabase) continue;
        if (!force) {
          if (!isSyncDue(manifest, now: now)) continue;
          if (_isBackedOff(manifest.id, now: now)) continue;
        }
        enqueuedAny = true;
        unawaited(_enqueueSyncJob(manifest, force: force, pump: false));
      }
      if (enqueuedAny) {
        unawaited(_pumpQueue());
      }
    }

    if (delay > Duration.zero) {
      _settleTimer?.cancel();
      _settleTimer = Timer(delay, run);
    } else {
      run();
    }
  }

  /// Checks and syncs databases for enabled plugins that are missing or due.
  /// All jobs run serially through the priority background queue.
  Future<void> syncAllEnabledDatabases({
    bool awaitCompletion = false,
    bool force = false,
  }) async {
    final now = DateTime.now();
    final futures = <Future<void>>[];
    for (final s in PluginManager.instance.enabledSources) {
      final manifest = s.manifest;
      final db = manifest.database;
      if (db == null || !db.enabled || db.url.isEmpty) continue;
      if (!force) {
        if (!isSyncDue(manifest, now: now)) continue;
        if (_isBackedOff(manifest.id, now: now)) continue;
      }
      final f = _enqueueSyncJob(manifest, force: force, pump: false);
      if (awaitCompletion) {
        futures.add(f);
      } else {
        unawaited(f);
      }
    }
    if (_queue.isNotEmpty) {
      unawaited(_pumpQueue());
    }
    if (awaitCompletion && futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  /// Cancels all pending queue items, deferred timers, and active sync transfers.
  void cancelAll() {
    _settleTimer?.cancel();
    _settleTimer = null;
    for (final job in _queue) {
      job.completeAll();
    }
    _queue.clear();
    for (final token in _cancelTokens.values.toList()) {
      token.cancel('Cancelled');
    }
    _cancelTokens.clear();
    _consecutiveFailures.clear();
    _retryAfter.clear();
  }

  bool get autoSyncEnabled => _autoSyncEnabled;
  int get autoSyncIntervalHours => _autoSyncIntervalHours;

  Future<void> setAutoSyncEnabled(bool enabled) async {
    _autoSyncEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('fensy_auto_sync_db_enabled', enabled);
    if (enabled) {
      _startPeriodicTimer();
    } else {
      _periodicSyncTimer?.cancel();
    }
  }

  Future<void> setAutoSyncIntervalHours(int hours) async {
    _autoSyncIntervalHours = hours;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('fensy_auto_sync_interval_hours', hours);
  }

  void _startPeriodicTimer() {
    _periodicSyncTimer?.cancel();
    if (_isDisposed || AppPaths.isTestEnvironment || !_autoSyncEnabled) return;
    _periodicSyncTimer = Timer.periodic(const Duration(minutes: 30), (_) {
      if (_isDisposed) return;
      scheduleBackgroundSync();
    });
  }

  /// Resolves the active local DB path for a plugin (opaque `.fsv` first,
  /// migrating any legacy plaintext FTP `.db` if needed).
  Future<String?> _resolveLocalPathForPlugin(
    SourceManifest manifest,
    String dbDir,
  ) async {
    final pluginId = manifest.id;
    final opaquePath =
        await EncryptedDbRegistry.resolveOpaquePath(pluginId, customDbDir: dbDir);
    if (opaquePath != null) {
      return opaquePath;
    }

    final dbConfig = manifest.database;
    final safeFilename = (dbConfig != null && dbConfig.filename.isNotEmpty)
        ? p.basename(dbConfig.filename)
        : '$pluginId.db';
    final plainFile = File(p.join(dbDir, safeFilename));
    if (!plainFile.existsSync() || plainFile.lengthSync() <= 1024) {
      return null;
    }

    // If this is an FTP source with a legacy plaintext `.db`, migrate it on
    // startup to a randomized encrypted `.fsv` file and shred the original name.
    if (EncryptedDbRegistry.isFtpSource(manifest)) {
      try {
        final masterKey = await LocalVaultStorage.getOrCreateMasterKeyBytes();
        final newOpaque = EncryptedDbRegistry.generateOpaqueFilename();
        final newOpaquePath = p.join(dbDir, newOpaque);
        await Fsvp1Storage.encryptAndShredPlaintextFile(
          plainFile,
          newOpaquePath,
          masterKey,
        );
        final prefs = await SharedPreferences.getInstance();
        final cachedSha = prefs.getString('fensy_plugin_checksum_$pluginId') ?? '';
        await EncryptedDbRegistry.setEntry(
          pluginId: pluginId,
          opaqueFilename: newOpaque,
          remoteSha256: cachedSha,
          customDbDir: dbDir,
        );
        await EncryptedDbRegistry.cleanupLegacyPlaintextFiles(
          dbDir,
          pluginId,
          safeFilename,
        );
        AppLogger.info(
          'Vault',
          'Migrated legacy FTP database for $pluginId into randomized vault storage.',
        );
        return newOpaquePath;
      } catch (e) {
        AppLogger.warn('Vault', 'Failed migrating legacy FTP DB for $pluginId: $e');
        return null;
      }
    }

    return plainFile.path;
  }

  Future<void> _cleanupStaleTempFiles(String dbDir) async {
    try {
      final dir = Directory(dbDir);
      if (!dir.existsSync()) return;
      final trackedOpaque =
          await EncryptedDbRegistry.listTrackedOpaqueFilenames(customDbDir: dbDir);
      final cutoff = DateTime.now().subtract(const Duration(minutes: 10));
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        final isTemp = name.startsWith('.dl_') ||
            name.startsWith('.zst_') ||
            name.startsWith('.raw_') ||
            name.endsWith('.part') ||
            name.endsWith('.tmp') ||
            name.contains('.fsv.part_');
        final isOrphanVault = name.endsWith('.fsv') &&
            !name.startsWith('.') &&
            !trackedOpaque.contains(name);
        if (!isTemp && !isOrphanVault) continue;
        try {
          if (entity.lastModifiedSync().isBefore(cutoff)) {
            entity.deleteSync();
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _initStates({bool awaitInitialDownloads = false}) async {
    try {
      final sources = PluginManager.instance.sources;
      final dbDir = await AppPaths.databasesDir;
      await _cleanupStaleTempFiles(dbDir);
      final prefs = await SharedPreferences.getInstance();

      _autoSyncEnabled = prefs.getBool('fensy_auto_sync_db_enabled') ?? true;
      _autoSyncIntervalHours = prefs.getInt('fensy_auto_sync_interval_hours') ?? 6;
      _startPeriodicTimer();

      final newStates = <String, PluginSyncState>{};
      final firstLaunchCandidates = <SourceManifest>[];
      final autoSyncCandidates = <SourceManifest>[];
      final selfIndexCandidates = <ContentSource>[];

      for (final s in sources) {
        final dbConfig = s.manifest.database;
        final pluginId = s.manifest.id;
        final isEnabled = PluginManager.instance.isPluginEnabled(pluginId);

        if (_inFlightSyncs.containsKey(pluginId) &&
            state[pluginId]?.isSyncing == true) {
          newStates[pluginId] = state[pluginId]!;
          continue;
        }

        if (dbConfig == null || !dbConfig.enabled || dbConfig.url.isEmpty) {
          final isLiveSource = _isLiveSource(s.manifest);
          final safeFilename = (dbConfig != null && dbConfig.filename.isNotEmpty)
              ? p.basename(dbConfig.filename)
              : '$pluginId.db';
          final dbFile = File(p.join(dbDir, safeFilename));
          final exists = dbFile.existsSync();
          final size = exists ? dbFile.lengthSync() : 0;

          if (isLiveSource) {
            if (exists) {
              try {
                await _ref
                    ?.read(localIndexServiceProvider)
                    .unmountPlugin(pluginId);
              } catch (_) {}
              try {
                dbFile.deleteSync();
              } catch (_) {}
            }
            newStates[pluginId] = PluginSyncState(
              pluginId: pluginId,
              status: PluginSyncStatus.idle,
              message: 'Live TV Portal Mode',
            );
          } else if (exists && size > 4096) {
            if (isEnabled) {
              await _ref
                  ?.read(localIndexServiceProvider)
                  .mountPlugin(pluginId, explicitPath: dbFile.path);
            }
            newStates[pluginId] = PluginSyncState(
              pluginId: pluginId,
              status: PluginSyncStatus.synced,
              databaseSizeBytes: size,
              localDbPath: dbFile.path,
              lastSyncedAt: dbFile.lastModifiedSync(),
              message: 'Local Offline Index Ready',
            );
          } else {
            newStates[pluginId] = PluginSyncState(
              pluginId: pluginId,
              status: PluginSyncStatus.idle,
              message: 'Direct API Mode (No offline DB)',
            );
            if (isEnabled) {
              selfIndexCandidates.add(s);
            }
          }
          continue;
        }

        final resolvedPath = await _resolveLocalPathForPlugin(s.manifest, dbDir);
        final dbFile = resolvedPath != null ? File(resolvedPath) : null;
        final exists = dbFile != null && dbFile.existsSync();
        final size = exists ? dbFile.lengthSync() : 0;

        final lastSyncedStr = prefs.getString('$_prefSyncedAtPrefix$pluginId');
        final lastSynced = lastSyncedStr != null ? DateTime.tryParse(lastSyncedStr) : null;
        final lastCheckedStr = prefs.getString('$_prefCheckedAtPrefix$pluginId');
        final lastChecked = lastCheckedStr != null ? DateTime.tryParse(lastCheckedStr) : null;
        if (lastChecked != null) {
          _lastCheckedAt[pluginId] = lastChecked;
        } else if (lastSynced != null) {
          _lastCheckedAt[pluginId] = lastSynced;
        }
        final regEntry =
            await EncryptedDbRegistry.getEntry(pluginId, customDbDir: dbDir);
        final cachedChecksum =
            (regEntry != null && regEntry.remoteSha256.isNotEmpty)
                ? regEntry.remoteSha256
                : prefs.getString('fensy_plugin_checksum_$pluginId');
        final cachedItems = prefs.getInt('fensy_plugin_items_$pluginId') ?? 0;

        if (exists && size > 1024) {
          if (isEnabled) {
            await _ref
                ?.read(localIndexServiceProvider)
                .mountPlugin(pluginId, explicitPath: dbFile.path);
          }
          newStates[pluginId] = PluginSyncState(
            pluginId: pluginId,
            status: PluginSyncStatus.synced,
            databaseSizeBytes: size,
            localDbPath: dbFile.path,
            lastSyncedAt: lastSynced ?? dbFile.lastModifiedSync(),
            checksum: cachedChecksum,
            totalItems: cachedItems,
            message: Fsvp1Storage.isEncryptedDbFile(dbFile.path)
                ? 'Encrypted Vault Database Ready'
                : 'Offline Database Ready',
          );

          final syncInterval = dbConfig.syncIntervalHours > 0
              ? dbConfig.syncIntervalHours
              : _autoSyncIntervalHours;

          final lastTouch = _lastCheckedAt[pluginId] ?? lastSynced;
          if (_autoSyncEnabled && lastTouch != null && isEnabled) {
            final elapsed = DateTime.now().difference(lastTouch);
            if (elapsed >= Duration(hours: syncInterval)) {
              autoSyncCandidates.add(s.manifest);
            }
          }
        } else {
          newStates[pluginId] = PluginSyncState(
            pluginId: pluginId,
            status: PluginSyncStatus.idle,
            message: 'Database Not Downloaded',
          );
          if (isEnabled) {
            firstLaunchCandidates.add(s.manifest);
          }
        }
      }

      state = newStates;

      if (!AppPaths.isTestEnvironment) {
        final pendingSyncs = <Future<void>>[];
        for (final manifest in firstLaunchCandidates) {
          final f = _enqueueSyncJob(manifest);
          if (awaitInitialDownloads) {
            pendingSyncs.add(f);
          } else {
            unawaited(f);
          }
        }
        if (autoSyncCandidates.isNotEmpty) {
          if (awaitInitialDownloads) {
            for (final manifest in autoSyncCandidates) {
              pendingSyncs.add(_enqueueSyncJob(manifest, priority: 3));
            }
          } else {
            _settleTimer?.cancel();
            _settleTimer = Timer(const Duration(seconds: 2), () {
              if (_isDisposed) return;
              for (final manifest in autoSyncCandidates) {
                if (!_isBackedOff(manifest.id)) {
                  unawaited(_enqueueSyncJob(manifest, priority: 3));
                }
              }
            });
          }
        }
        if (awaitInitialDownloads && pendingSyncs.isNotEmpty) {
          await Future.wait(pendingSyncs);
        }
        for (final source in selfIndexCandidates) {
          final builder = _ref?.read(localIndexBuildProvider.notifier);
          if (builder != null) {
            unawaited(builder.maybeStart(
              () => _ref!.read(localIndexServiceProvider),
              source,
            ));
          }
        }
      }
    } catch (e, st) {
      AppLogger.error('PluginSync', 'Sync state init failed: $e', e, st);
    }
  }

  PluginSyncState getState(String pluginId) {
    return state[pluginId] ??
        PluginSyncState(
          pluginId: pluginId,
          status: PluginSyncStatus.idle,
        );
  }

  Future<void> checkUpdate(SourceManifest manifest) async {
    final dbConfig = manifest.database;
    if (dbConfig == null || !dbConfig.enabled) return;

    final pluginId = manifest.id;
    final current = getState(pluginId);
    _updateState(
        pluginId,
        current.copyWith(
            status: PluginSyncStatus.checking,
            message: 'Checking for updates...'));

    try {
      if (dbConfig.checksumUrl.isEmpty) {
        _updateState(
            pluginId,
            current.copyWith(
                status: PluginSyncStatus.synced, message: 'Up to date'));
        return;
      }

      final res = await _dio.get<String>(
        dbConfig.checksumUrl,
        options: Options(
          receiveTimeout: const Duration(seconds: 10),
          sendTimeout: const Duration(seconds: 6),
          responseType: ResponseType.plain,
          headers: _authHeadersForUrl(dbConfig.checksumUrl),
        ),
      );

      final remoteDigest =
          res.data?.trim().split(RegExp(r'\s+')).first.toLowerCase() ?? '';
      final prefs = await SharedPreferences.getInstance();
      final dbDir = await AppPaths.databasesDir;
      final regEntry =
          await EncryptedDbRegistry.getEntry(pluginId, customDbDir: dbDir);
      final localDigest =
          (regEntry != null && regEntry.remoteSha256.isNotEmpty)
              ? regEntry.remoteSha256
              : (prefs.getString('fensy_plugin_checksum_$pluginId') ?? '');

      final resolvedPath = await _resolveLocalPathForPlugin(manifest, dbDir);
      if (resolvedPath != null &&
          localDigest.isNotEmpty &&
          localDigest == remoteDigest) {
        _updateState(
          pluginId,
          current.copyWith(
            status: PluginSyncStatus.synced,
            checksum: localDigest,
            message: 'Database is up to date',
          ),
        );
      } else {
        _updateState(
          pluginId,
          current.copyWith(
            status: PluginSyncStatus.updateAvailable,
            checksum: remoteDigest,
            message: 'New database update available',
          ),
        );
      }
    } catch (e) {
      AppLogger.warn('PluginSync', 'Update check failed for ${manifest.name}: $e');
      _updateState(
        pluginId,
        current.copyWith(
          status:
              current.hasDatabase ? PluginSyncStatus.synced : PluginSyncStatus.failed,
          error: e.toString(),
          message:
              current.hasDatabase ? 'Offline DB Active (Check failed)' : 'Check failed',
        ),
      );
    }
  }

  Future<void> syncDatabase(SourceManifest manifest, {bool force = false}) {
    final dbConfig = manifest.database;
    if (dbConfig == null || !dbConfig.enabled || dbConfig.url.isEmpty) {
      return Future.value();
    }
    final pluginId = manifest.id;
    final active = _inFlightSyncs[pluginId];
    if (active != null) {
      return active;
    }
    final future = _syncDatabaseInternal(manifest, force: force);
    _inFlightSyncs[pluginId] = future;
    future.whenComplete(() {
      if (identical(_inFlightSyncs[pluginId], future)) {
        _inFlightSyncs.remove(pluginId);
      }
    });
    return future;
  }

  Future<void> _syncDatabaseInternal(
    SourceManifest manifest, {
    bool force = false,
  }) async {
    final dbConfig = manifest.database;
    if (dbConfig == null || !dbConfig.enabled || dbConfig.url.isEmpty) return;

    final pluginId = manifest.id;
    if (getState(pluginId).isSyncing) return;

    final cancelToken = CancelToken();
    _cancelTokens[pluginId] = cancelToken;

    _updateState(
      pluginId,
      getState(pluginId).copyWith(
        status: PluginSyncStatus.syncing,
        progress: 0.0,
        message: 'Connecting to database CDN...',
        clearError: true,
      ),
    );

    File? downloadedFile;
    final List<File> tempFilesToClean = [];
    try {
      final dbDir = await AppPaths.databasesDir;
      final safeFilename = p.basename(dbConfig.filename);
      final rng = Random.secure();
      final tempName = '.dl_${rng.nextInt(1 << 30).toRadixString(16)}.part';
      final tempDownloadPath = p.normalize(p.join(dbDir, tempName));
      downloadedFile = File(tempDownloadPath);
      tempFilesToClean.add(downloadedFile);

      final existingLocalPath = await _resolveLocalPathForPlugin(manifest, dbDir);
      final hasLocalDb = existingLocalPath != null &&
          File(existingLocalPath).existsSync() &&
          File(existingLocalPath).lengthSync() > 1024;

      // Smart pre-check via tiny .sha256 response before downloading full DB
      if (!force && hasLocalDb && dbConfig.checksumUrl.isNotEmpty) {
        try {
          final res = await _dio.get<String>(
            dbConfig.checksumUrl,
            cancelToken: cancelToken,
            options: Options(
              receiveTimeout: const Duration(seconds: 10),
              sendTimeout: const Duration(seconds: 6),
              responseType: ResponseType.plain,
              headers: _authHeadersForUrl(dbConfig.checksumUrl),
            ),
          );
          final remoteDigest =
              res.data?.trim().split(RegExp(r'\s+')).first.toLowerCase() ?? '';
          final prefs = await SharedPreferences.getInstance();
          final regEntry =
              await EncryptedDbRegistry.getEntry(pluginId, customDbDir: dbDir);
          final localDigest =
              (regEntry != null && regEntry.remoteSha256.isNotEmpty)
                  ? regEntry.remoteSha256
                  : (prefs.getString('fensy_plugin_checksum_$pluginId') ?? '');
          if (remoteDigest.isNotEmpty &&
              localDigest.isNotEmpty &&
              remoteDigest == localDigest) {
            AppLogger.info(
              'PluginSync',
              '${manifest.name} database is already up to date ($localDigest); skipping download.',
            );
            final now = DateTime.now();
            _lastCheckedAt[pluginId] = now;
            _clearBackoff(pluginId);
            await prefs.setString(
                '$_prefCheckedAtPrefix$pluginId', now.toIso8601String());
            await prefs.setString(
                '$_prefSyncedAtPrefix$pluginId', now.toIso8601String());
            _cancelTokens.remove(pluginId);
            _updateState(
              pluginId,
              getState(pluginId).copyWith(
                status: PluginSyncStatus.synced,
                progress: 1.0,
                message: 'Database is up to date',
                lastSyncedAt: now,
                checksum: localDigest,
              ),
            );
            return;
          }
        } catch (e) {
          final isOfflineOrTimeout = e is DioException &&
              (e.type == DioExceptionType.connectionTimeout ||
                  e.type == DioExceptionType.receiveTimeout ||
                  e.type == DioExceptionType.sendTimeout ||
                  e.type == DioExceptionType.connectionError);
          if (isOfflineOrTimeout) {
            _recordFailureBackoff(pluginId);
            AppLogger.warn(
              'PluginSync',
              'Offline/timeout checking checksum for ${manifest.name}; keeping existing local DB.',
            );
            _cancelTokens.remove(pluginId);
            _updateState(
              pluginId,
              getState(pluginId).copyWith(
                status: PluginSyncStatus.synced,
                progress: 1.0,
                message: 'Offline DB Ready',
              ),
            );
            return;
          }
          AppLogger.warn(
            'PluginSync',
            'Pre-sync checksum check failed for ${manifest.name}: $e; attempting full download',
          );
        }
      }

      AppLogger.info(
        'PluginSync',
        'Starting database sync for ${manifest.name}: ${dbConfig.url}',
      );

      final isFensyServer = dbConfig.url.startsWith(AuthConfig.apiBaseUrl);
      final handshake = isFensyServer ? await SealedHandshake.generate() : null;

      var lastUiUpdate = DateTime.fromMillisecondsSinceEpoch(0);
      var lastReportedProgress = -1.0;

      // 1. Download file with progress stream (throttled state notifications)
      final dlResp = await _dio.download(
        dbConfig.url,
        tempDownloadPath,
        cancelToken: cancelToken,
        options: Options(
          receiveTimeout: const Duration(minutes: 5),
          sendTimeout: const Duration(seconds: 30),
          followRedirects: true,
          maxRedirects: 8,
          headers: {
            'User-Agent':
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Fensy/${AuthConfig.appVersion}',
            'Accept': '*/*',
            ..._authHeadersForUrl(dbConfig.url),
            if (handshake != null) ...handshake.headers,
          },
        ),
        onReceiveProgress: (received, total) {
          final progress = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
          final now = DateTime.now();
          final elapsedMs = now.difference(lastUiUpdate).inMilliseconds;
          if (progress < 1.0 &&
              elapsedMs < 250 &&
              (progress - lastReportedProgress).abs() < 0.01) {
            return;
          }
          lastUiUpdate = now;
          lastReportedProgress = progress;
          final recMb = (received / (1024 * 1024)).toStringAsFixed(1);
          final totMb =
              total > 0 ? (total / (1024 * 1024)).toStringAsFixed(1) : '?';
          _updateState(
            pluginId,
            getState(pluginId).copyWith(
              progress: progress,
              message:
                  'Downloading: $recMb MB / $totMb MB (${(progress * 100).toInt()}%)',
            ),
          );
        },
      );

      if (cancelToken.isCancelled) return;

      final wireHeader =
          dlResp.headers.value('x-fensy-db-encrypted')?.trim().toUpperCase() ??
              '';
      final wireEncrypted = wireHeader == 'FSVDB1' ||
          await Fsvdb1StreamUnsealer.isFsvdb1File(downloadedFile);

      _updateState(
        pluginId,
        getState(pluginId).copyWith(
          progress: 0.95,
          message: 'Decrypting & sealing into randomized local vault...',
        ),
      );

      final localIndex = _ref?.read(localIndexServiceProvider);
      late final String targetPathOnDisk;
      late final String fileDigest;

      final masterKey = await LocalVaultStorage.getOrCreateMasterKeyBytes();
      final opaqueFilename = EncryptedDbRegistry.generateOpaqueFilename();
      targetPathOnDisk = p.normalize(p.join(dbDir, opaqueFilename));

      if (wireEncrypted) {
        if (handshake == null) {
          throw const VaultSecurityException(
            'Received FSVDB1 stream without handshake',
          );
        }
        final sessionToken = _ref?.read(authProvider).token ?? '';
        if (sessionToken.isEmpty) {
          throw const VaultSecurityException(
            'Session token missing for encrypted vault database',
          );
        }
        var verifiedHeaderSha = '';
        final unsealStream = Fsvdb1StreamUnsealer.unsealFileToStream(
          encryptedFile: downloadedFile,
          handshake: handshake,
          sessionToken: sessionToken,
          expectedScope: 'ftp',
          pinnedServerSigningPubKey: AuthConfig.vaultServerSigningPubKey,
          onVerifiedHeader: (plainSha, _) {
            verifiedHeaderSha = plainSha;
          },
        );
        await _writeDecodedStreamToEncryptedVault(
          sourceStream: unsealStream,
          targetOpaquePath: targetPathOnDisk,
          masterKey: masterKey,
          dbDir: dbDir,
          tempFilesToClean: tempFilesToClean,
        );
        fileDigest = verifiedHeaderSha.isNotEmpty
            ? verifiedHeaderSha
            : await _computeFileSha256Hex(downloadedFile);
      } else {
        // External mirror or compressed artifact: encrypt locally into randomized .fsv
        fileDigest = await _computeFileSha256Hex(downloadedFile);
        await _writeDecodedStreamToEncryptedVault(
          sourceStream: downloadedFile.openRead(),
          targetOpaquePath: targetPathOnDisk,
          masterKey: masterKey,
          dbDir: dbDir,
          tempFilesToClean: tempFilesToClean,
        );
      }

      final itemCount =
          await LocalIndexService.readTotalItemsFromFileAsync(targetPathOnDisk);

      // Zero-flicker atomic hot-swap: mount new opaque vault file FIRST so
      // LocalIndexWorker replaces and closes the old DB handle in-place, then
      // update the registry and delete the now-closed previous `.fsv`.
      final isEnabled = PluginManager.instance.isPluginEnabled(manifest.id);
      if (isEnabled) {
        await localIndex?.mountPlugin(
          manifest.id,
          explicitPath: targetPathOnDisk,
        );
      }

      await EncryptedDbRegistry.setEntry(
        pluginId: pluginId,
        opaqueFilename: opaqueFilename,
        remoteSha256: fileDigest,
        customDbDir: dbDir,
      );
      await EncryptedDbRegistry.cleanupLegacyPlaintextFiles(
        dbDir,
        pluginId,
        safeFilename,
      );

      _clearBackoff(pluginId);
      await _finalizeSyncedState(
        pluginId: pluginId,
        manifest: manifest,
        targetPath: targetPathOnDisk,
        fileDigest: fileDigest,
        itemCount: itemCount,
        localIndex: localIndex,
        isEncrypted: true,
        alreadyMounted: isEnabled,
      );
    } catch (e) {
      _cancelTokens.remove(pluginId);
      for (final f in tempFilesToClean) {
        try {
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      if (e is DioException && CancelToken.isCancel(e)) {
        _updateState(
          pluginId,
          getState(pluginId).copyWith(
            status: PluginSyncStatus.idle,
            message: 'Sync cancelled',
          ),
        );
      } else {
        _recordFailureBackoff(pluginId);
        final dbDir = await AppPaths.databasesDir;
        final existing = await _resolveLocalPathForPlugin(manifest, dbDir);
        final hasLocalDb = existing != null &&
            File(existing).existsSync() &&
            File(existing).lengthSync() > 1024;

        AppLogger.error('PluginSync', 'Database sync failed for ${manifest.name}: $e');
        _updateState(
          pluginId,
          getState(pluginId).copyWith(
            status: hasLocalDb ? PluginSyncStatus.synced : PluginSyncStatus.failed,
            error: e.toString(),
            message: hasLocalDb
                ? 'Offline DB Ready (Sync retry pending)'
                : 'Sync failed: $e',
          ),
        );
      }
    } finally {
      for (final f in tempFilesToClean) {
        try {
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
    }
  }

  Future<void> _writeDecodedStreamToEncryptedVault({
    required Stream<List<int>> sourceStream,
    required String targetOpaquePath,
    required Uint8List masterKey,
    required String dbDir,
    required List<File> tempFilesToClean,
  }) async {
    final iterator = StreamIterator<List<int>>(sourceStream);
    try {
      if (!await iterator.moveNext()) {
        throw const FormatException('Empty database payload');
      }
      final firstChunk = iterator.current;
      Stream<List<int>> concat() async* {
        if (firstChunk.isNotEmpty) yield firstChunk;
        while (await iterator.moveNext()) {
          if (iterator.current.isNotEmpty) yield iterator.current;
        }
      }

      final isGzip = firstChunk.length >= 2 &&
          firstChunk[0] == 0x1F &&
          firstChunk[1] == 0x8B;
      final isZstd = firstChunk.length >= 4 &&
          firstChunk[0] == 0x28 &&
          firstChunk[1] == 0xB5 &&
          firstChunk[2] == 0x2F &&
          firstChunk[3] == 0xFD;

      if (isGzip) {
        await Fsvp1Storage.writeEncryptedFromStream(
          concat().transform(gzip.decoder),
          targetOpaquePath,
          masterKey,
        );
      } else if (isZstd) {
        final rng = Random.secure().nextInt(1 << 30).toRadixString(16);
        final tmpZst = File(p.join(dbDir, '.zst_$rng.tmp'));
        final tmpRaw = File(p.join(dbDir, '.raw_$rng.tmp'));
        tempFilesToClean.add(tmpZst);
        tempFilesToClean.add(tmpRaw);
        final sink = tmpZst.openWrite();
        await sink.addStream(concat());
        await sink.flush();
        await sink.close();

        final unpacked = await FensyEngineBridge.instance.unpackDatabase(
          inputPath: tmpZst.path,
          outputPath: tmpRaw.path,
        );
        if (unpacked == null || !tmpRaw.existsSync()) {
          throw const FormatException('Failed to unpack Zstd FTP database');
        }
        await Fsvp1Storage.encryptAndShredPlaintextFile(
          tmpRaw,
          targetOpaquePath,
          masterKey,
        );
      } else {
        await Fsvp1Storage.writeEncryptedFromStream(
          concat(),
          targetOpaquePath,
          masterKey,
        );
      }
    } finally {
      await iterator.cancel();
    }
  }

  Future<String> _computeFileSha256Hex(File f) async {
    final digest = await sha256.bind(f.openRead()).first;
    return digest.toString().toLowerCase();
  }

  Future<void> _finalizeSyncedState({
    required String pluginId,
    required SourceManifest manifest,
    required String targetPath,
    required String fileDigest,
    required int itemCount,
    required LocalIndexService? localIndex,
    required bool isEncrypted,
    bool alreadyMounted = false,
  }) async {
    final now = DateTime.now();
    _lastCheckedAt[pluginId] = now;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_prefCheckedAtPrefix$pluginId', now.toIso8601String());
    await prefs.setString('$_prefSyncedAtPrefix$pluginId', now.toIso8601String());
    await prefs.setString('fensy_plugin_checksum_$pluginId', fileDigest);
    if (itemCount > 0) {
      await prefs.setInt('fensy_plugin_items_$pluginId', itemCount);
    }

    final finalSize = File(targetPath).lengthSync();
    _cancelTokens.remove(pluginId);

    _updateState(
      pluginId,
      getState(pluginId).copyWith(
        status: PluginSyncStatus.synced,
        progress: 1.0,
        databaseSizeBytes: finalSize,
        localDbPath: targetPath,
        lastSyncedAt: now,
        checksum: fileDigest,
        totalItems: itemCount > 0 ? itemCount : getState(pluginId).totalItems,
        message: isEncrypted
            ? 'Encrypted & Ready in Randomized Vault'
            : 'Synced & Ready for Offline Use',
      ),
    );

    if (!alreadyMounted) {
      final isEnabled = PluginManager.instance.isPluginEnabled(manifest.id);
      if (isEnabled) {
        await localIndex?.mountPlugin(
          manifest.id,
          explicitPath: targetPath,
        );
      }
    }
    AppLogger.info(
      'PluginSync',
      'Database sync complete for ${manifest.name} ($finalSize bytes, encrypted=$isEncrypted)',
    );
  }

  void cancelSync(String pluginId) {
    final removedJobs = _queue
        .where((j) => j.manifest.id == pluginId)
        .toList();
    if (removedJobs.isNotEmpty) {
      _queue.removeWhere((j) => j.manifest.id == pluginId);
      for (final job in removedJobs) {
        job.completeAll();
      }
    }
    final activeToken = _cancelTokens.remove(pluginId);
    if (activeToken != null) {
      activeToken.cancel('User cancelled');
      return;
    }
    if (removedJobs.isNotEmpty) {
      final current = getState(pluginId);
      _updateState(
        pluginId,
        current.copyWith(
          status: current.hasDatabase
              ? PluginSyncStatus.synced
              : PluginSyncStatus.idle,
          message: current.hasDatabase ? 'Offline Database Ready' : 'Sync cancelled',
        ),
      );
    }
  }

  Future<void> clearDatabase(String pluginId, String? filename) async {
    cancelSync(pluginId);
    try {
      final dbDir = await AppPaths.databasesDir;
      final safeFilename = (filename != null && filename.isNotEmpty)
          ? p.basename(filename)
          : '$pluginId.db';
      final file = File(p.join(dbDir, safeFilename));
      final opaquePath =
          await EncryptedDbRegistry.resolveOpaquePath(pluginId, customDbDir: dbDir);

      final localIndex = _ref?.read(localIndexServiceProvider);
      final mountedPath = localIndex?.dbPath;
      final pluginMountedPath = localIndex?.getDbPath(pluginId);
      final targetCanon = p.canonicalize(file.path);
      final opaqueCanon =
          opaquePath != null ? p.canonicalize(opaquePath) : null;

      if (pluginMountedPath != null) {
        await localIndex?.unmountPlugin(pluginId);
      } else if (mountedPath != null &&
          (p.canonicalize(mountedPath) == targetCanon ||
              (opaqueCanon != null &&
                  p.canonicalize(mountedPath) == opaqueCanon))) {
        await localIndex?.disposeDb();
      }

      await EncryptedDbRegistry.removeEntry(pluginId, customDbDir: dbDir);
      await EncryptedDbRegistry.cleanupLegacyPlaintextFiles(
        dbDir,
        pluginId,
        filename,
      );
    } catch (_) {}

    _lastCheckedAt.remove(pluginId);
    _clearBackoff(pluginId);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_prefCheckedAtPrefix$pluginId');
    await prefs.remove('$_prefSyncedAtPrefix$pluginId');
    await prefs.remove('fensy_plugin_checksum_$pluginId');
    await prefs.remove('fensy_plugin_items_$pluginId');

    _updateState(
      pluginId,
      PluginSyncState(
        pluginId: pluginId,
        status: PluginSyncStatus.idle,
        message: 'Database deleted. Tap Sync to re-download.',
      ),
    );
  }

  Future<void> syncAll(
    List<ContentSource> sources, {
    bool force = false,
    bool onlyEnabled = true,
  }) async {
    final futures = <Future<void>>[];
    for (final s in sources) {
      if (onlyEnabled &&
          !PluginManager.instance.isPluginEnabled(s.manifest.id)) {
        continue;
      }
      if (s.manifest.database?.enabled == true) {
        futures.add(_enqueueSyncJob(s.manifest, force: force, pump: false));
      }
    }
    if (_queue.isNotEmpty) {
      unawaited(_pumpQueue());
    }
    await Future.wait(futures);
  }

  /// Handles when a new plugin is imported or added.
  Future<void> handlePluginImported(ContentSource source) async {
    final manifest = source.manifest;
    final dbConfig = manifest.database;
    final pluginId = manifest.id;

    if (_isLiveSource(manifest)) {
      _updateState(
        pluginId,
        PluginSyncState(
          pluginId: pluginId,
          status: PluginSyncStatus.idle,
          message: 'Live TV Portal Mode',
        ),
      );
      return;
    }

    if (dbConfig != null && dbConfig.enabled && dbConfig.url.isNotEmpty) {
      _updateState(
        pluginId,
        PluginSyncState(
          pluginId: pluginId,
          status: PluginSyncStatus.syncing,
          message: 'Starting database download...',
        ),
      );
      unawaited(_enqueueSyncJob(manifest));
    } else {
      final dbDir = await AppPaths.databasesDir;
      final resolved = await _resolveLocalPathForPlugin(manifest, dbDir);
      final dbFile = resolved != null ? File(resolved) : null;
      final exists = dbFile != null && dbFile.existsSync() && dbFile.lengthSync() > 4096;

      if (exists) {
        if (PluginManager.instance.isPluginEnabled(pluginId)) {
          await _ref
              ?.read(localIndexServiceProvider)
              .mountPlugin(pluginId, explicitPath: dbFile.path);
        }
        _updateState(
          pluginId,
          PluginSyncState(
            pluginId: pluginId,
            status: PluginSyncStatus.synced,
            databaseSizeBytes: dbFile.lengthSync(),
            localDbPath: dbFile.path,
            lastSyncedAt: dbFile.lastModifiedSync(),
            message: 'Local Offline Index Ready',
          ),
        );
      } else {
        _updateState(
          pluginId,
          PluginSyncState(
            pluginId: pluginId,
            status: PluginSyncStatus.idle,
            message: 'Direct API Mode (No offline DB)',
          ),
        );
        if (PluginManager.instance.isPluginEnabled(pluginId)) {
          final builder = _ref?.read(localIndexBuildProvider.notifier);
          if (builder != null) {
            unawaited(builder.maybeStart(
              () => _ref!.read(localIndexServiceProvider),
              source,
            ));
          }
        }
      }
    }
  }

  /// Handles when an existing plugin's YAML is edited or updated from server (e.g. DB rename).
  Future<void> handlePluginEdited({
    required SourceManifest? oldManifest,
    required ContentSource newSource,
  }) async {
    final newManifest = newSource.manifest;
    final pluginId = newManifest.id;
    if (_isLiveSource(newManifest)) {
      cancelSync(pluginId);
      _ref?.read(localIndexBuildProvider.notifier).cancelBuild(pluginId);
      await _ref?.read(localIndexServiceProvider).unmountPlugin(pluginId);
      _updateState(
        pluginId,
        PluginSyncState(
          pluginId: pluginId,
          status: PluginSyncStatus.idle,
          message: 'Live TV Portal Mode',
        ),
      );
      return;
    }

    final oldDb = oldManifest?.database;
    final newDb = newManifest.database;

    final oldHasCloudDb = oldDb != null && oldDb.enabled && oldDb.url.isNotEmpty;
    final newHasCloudDb = newDb != null && newDb.enabled && newDb.url.isNotEmpty;

    if (!oldHasCloudDb && newHasCloudDb) {
      _ref?.read(localIndexBuildProvider.notifier).cancelBuild(pluginId);
      unawaited(_enqueueSyncJob(newManifest, force: true));
    } else if (oldHasCloudDb && !newHasCloudDb) {
      cancelSync(pluginId);
      _updateState(
        pluginId,
        PluginSyncState(
          pluginId: pluginId,
          status: PluginSyncStatus.idle,
          message: 'Direct API Mode (No offline DB)',
        ),
      );
      if (PluginManager.instance.isPluginEnabled(pluginId)) {
        final dbDir = await AppPaths.databasesDir;
        final resolved = await _resolveLocalPathForPlugin(newManifest, dbDir);
        if (resolved == null) {
          final builder = _ref?.read(localIndexBuildProvider.notifier);
          if (builder != null) {
            unawaited(builder.maybeStart(
              () => _ref!.read(localIndexServiceProvider),
              newSource,
            ));
          }
        }
      }
    } else if (newHasCloudDb && oldHasCloudDb) {
      if (oldDb.url != newDb.url || oldDb.filename != newDb.filename) {
        cancelSync(pluginId);
        // If checksum still matches remote after an admin DB rename, smart sync skips re-download!
        unawaited(_enqueueSyncJob(newManifest, force: false));
      }
    }
  }

  /// Handles when a plugin is toggled enabled or disabled in PluginManager.
  Future<void> handlePluginEnabledChanged(
    String sourceId, {
    required bool enabled,
  }) async {
    if (!enabled) {
      cancelSync(sourceId);
      _ref?.read(localIndexBuildProvider.notifier).cancelBuild(sourceId);
      await _ref?.read(localIndexServiceProvider).unmountPlugin(sourceId);
      return;
    }
    await handleActivePluginSwitched(sourceId);
  }

  /// Handles when a plugin is enabled or set primary in PluginManager.
  Future<void> handleActivePluginSwitched(String sourceId) async {
    final source = PluginManager.instance.getSource(sourceId);
    if (source == null) return;

    if (_isLiveSource(source.manifest)) {
      _updateState(
        sourceId,
        PluginSyncState(
          pluginId: sourceId,
          status: PluginSyncStatus.idle,
          message: 'Live TV Portal Mode',
        ),
      );
      return;
    }

    final localIndex = _ref?.read(localIndexServiceProvider);
    if (localIndex != null) {
      await localIndex.mountPlugin(
        source.manifest.id,
        preferredFilename: source.manifest.database?.filename,
      );
    }

    final dbConfig = source.manifest.database;
    if (dbConfig != null && dbConfig.enabled && dbConfig.url.isNotEmpty) {
      final state = getState(sourceId);
      if (!state.hasDatabase && !state.isSyncing) {
        unawaited(_enqueueSyncJob(source.manifest));
      }
    } else {
      final dbDir = await AppPaths.databasesDir;
      final safeFilename = (dbConfig != null && dbConfig.filename.isNotEmpty)
          ? p.basename(dbConfig.filename)
          : '$sourceId.db';
      final dbFile = File(p.join(dbDir, safeFilename));
      if (!dbFile.existsSync() || dbFile.lengthSync() <= 4096) {
        final builder = _ref?.read(localIndexBuildProvider.notifier);
        if (builder != null) {
          unawaited(builder.maybeStart(
            () => _ref!.read(localIndexServiceProvider),
            source,
          ));
        }
      }
    }
  }

  /// Handles when a plugin is deleted.
  Future<void> handlePluginDeleted(String sourceId,
      {String? customDbFilename}) async {
    cancelSync(sourceId);
    _ref?.read(localIndexBuildProvider.notifier).cancelBuild(sourceId);
    await clearDatabase(sourceId, customDbFilename);
    final updated = Map<String, PluginSyncState>.from(state)..remove(sourceId);
    state = updated;
  }

  @override
  void dispose() {
    _isDisposed = true;
    _periodicSyncTimer?.cancel();
    _playbackSub?.close();
    _networkSub?.close();
    cancelAll();
    if (_ownsDio) {
      try {
        _dio.close(force: true);
      } catch (_) {}
    }
    super.dispose();
  }

  void _updateState(String pluginId, PluginSyncState newState) {
    state = {
      ...state,
      pluginId: newState,
    };
  }
}

final pluginSyncProvider =
    StateNotifierProvider<PluginSyncService, Map<String, PluginSyncState>>((ref) {
  return PluginSyncService(ref: ref);
});
