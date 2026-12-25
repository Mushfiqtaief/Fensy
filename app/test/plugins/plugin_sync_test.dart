import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/security/encrypted_db_vault.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/plugin_sync_state.dart';
import 'package:fensy/plugins/models/source_manifest.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/plugins/plugin_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter(this.handler);

  final Future<ResponseBody> Function(RequestOptions options) handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

Future<File> _createSampleSqliteFile(String path) async {
  final db = sqlite3.open(path);
  try {
    db.execute(
      'CREATE TABLE media_items (id TEXT PRIMARY KEY, title TEXT NOT NULL);',
    );
    db.execute("INSERT INTO media_items VALUES ('m1', 'Sample Movie');");
    // Pad slightly so file size exceeds 1024-byte guard
    for (var i = 0; i < 40; i++) {
      db.execute("INSERT INTO media_items VALUES ('pad-$i', 'Padding Title $i');");
    }
  } finally {
    db.dispose();
  }
  return File(path);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('PluginSyncState and Models', () {
    test('PluginSyncState properties and format', () {
      const state = PluginSyncState(
        pluginId: 'bdix.circleftp',
        status: PluginSyncStatus.synced,
        databaseSizeBytes: 5242880, // 5 MB
        localDbPath: '/path/to/circleftp.db',
        totalItems: 28450,
      );

      expect(state.isSynced, isTrue);
      expect(state.hasDatabase, isTrue);
      expect(state.formattedSize, equals('5.0 MB'));
      expect(state.totalItems, equals(28450));
    });

    test('SourceManifest parses database configuration block properly', () {
      final yaml = {
        'id': 'test.source',
        'name': 'Test Source',
        'base_url': 'http://test.local',
        'database': {
          'enabled': true,
          'format': 'sqlite-zstd',
          'url': 'https://github.com/test/releases/catalog.db.zst',
          'checksum_url': 'https://github.com/test/releases/catalog.db.sha256',
          'sync_interval_hours': 12,
          'filename': 'test.db',
        },
      };

      final manifest = SourceManifest.fromYaml(yaml);
      expect(manifest.database, isNotNull);
      expect(manifest.database!.enabled, isTrue);
      expect(manifest.database!.format, equals('sqlite-zstd'));
      expect(manifest.database!.url, contains('catalog.db.zst'));
      expect(manifest.database!.checksumUrl, contains('catalog.db.sha256'));
      expect(manifest.database!.syncIntervalHours, equals(12));
      expect(manifest.database!.filename, equals('test.db'));
    });

    test('PluginSyncService maintains state per plugin', () {
      final service = PluginSyncService();
      final initialState = service.getState('unknown.source');
      expect(initialState.status, equals(PluginSyncStatus.idle));
    });

    test('clearDatabase only unmounts LocalIndexService when target DB is mounted', () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_clear_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final dbDir = await AppPaths.databasesDir;
      final activeDbPath = p.join(dbDir, 'active.db');
      final inactiveDbPath = p.join(dbDir, 'inactive.db');
      File(inactiveDbPath).writeAsStringSync('dummy');

      final memDb = sqlite3.openInMemory();
      addTearDown(memDb.dispose);
      final localIndex = container.read(localIndexServiceProvider);
      localIndex.mountDatabase(memDb, path: activeDbPath);
      expect(localIndex.isReady, isTrue);

      final syncService = container.read(pluginSyncProvider.notifier);
      // Clearing inactive plugin DB must NOT unmount active.db
      await syncService.clearDatabase('inactive.plugin', '../inactive.db');
      expect(localIndex.isReady, isTrue);
      expect(File(inactiveDbPath).existsSync(), isFalse);

      // Clearing active plugin DB MUST unmount active.db
      await syncService.clearDatabase('active.plugin', 'active.db');
      expect(localIndex.isReady, isFalse);
    });

    test('handlePluginDeleted cancels in-flight tasks and cleans up sync state', () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_del_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final syncService = container.read(pluginSyncProvider.notifier);
      await syncService.handlePluginDeleted('test.deleted.plugin');

      expect(syncService.state.containsKey('test.deleted.plugin'), isFalse);
    });

    test('isSyncDue respects syncIntervalHours and always returns true when DB missing',
        () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_due_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final now = DateTime.now();
      final manifest = SourceManifest.fromYaml({
        'id': 'bdix.interval',
        'name': 'Interval Source',
        'base_url': 'http://interval.local',
        'database': {
          'enabled': true,
          'url': 'https://example.com/db.sqlite',
          'sync_interval_hours': 6,
          'filename': 'interval.db',
        },
      });

      final service = PluginSyncService();
      addTearDown(service.dispose);
      await service.ensureInitialized();

      // Missing DB -> always due even if checked recently
      expect(
        service.isSyncDue(
          manifest,
          now: now,
          checkedMap: {'bdix.interval': now.subtract(const Duration(minutes: 5))},
        ),
        isTrue,
      );

      // Seed local DB state via mounted sample file
      final dbDir = await AppPaths.databasesDir;
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final src = YamlSourceEngine.fromYamlString('''
id: bdix.interval
name: Interval Source
version: 1.0.0
base_url: http://interval.local
database:
  enabled: true
  url: https://example.com/db.sqlite
  sync_interval_hours: 6
  filename: interval.db
''');
      PluginManager.instance.registerSource(src);
      addTearDown(() => PluginManager.instance.deletePlugin('bdix.interval'));

      final managed = container.read(pluginSyncProvider.notifier);
      await managed.ensureInitialized();
      final dbFile = await _createSampleSqliteFile(p.join(dbDir, 'interval.db'));
      managed.state = {
        ...managed.state,
        'bdix.interval': PluginSyncState(
          pluginId: 'bdix.interval',
          status: PluginSyncStatus.synced,
          databaseSizeBytes: dbFile.lengthSync(),
          localDbPath: dbFile.path,
          lastSyncedAt: now.subtract(const Duration(hours: 2)),
        ),
      };

      // Checked 1 hour ago (< 6h interval) -> NOT due
      expect(
        managed.isSyncDue(
          manifest,
          now: now,
          checkedMap: {'bdix.interval': now.subtract(const Duration(hours: 1))},
        ),
        isFalse,
      );

      // Checked 7 hours ago (>= 6h interval) -> due
      expect(
        managed.isSyncDue(
          manifest,
          now: now,
          checkedMap: {'bdix.interval': now.subtract(const Duration(hours: 7))},
        ),
        isTrue,
      );
    });

    test('priority queue serializes background downloads (max 1 concurrent) and respects priority',
        () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_queue_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final samplePath = p.join(tmp.path, 'sample.db');
      final sampleBytes = (await _createSampleSqliteFile(samplePath)).readAsBytesSync();

      var activeCount = 0;
      var maxConcurrent = 0;
      final order = <String>[];

      final dio = Dio();
      dio.httpClientAdapter = _RecordingAdapter((options) async {
        final key = options.uri.path;
        order.add(key);
        activeCount++;
        if (activeCount > maxConcurrent) maxConcurrent = activeCount;
        await Future<void>.delayed(const Duration(milliseconds: 25));
        activeCount--;
        return ResponseBody.fromBytes(sampleBytes, 200);
      });

      final s1 = YamlSourceEngine.fromYamlString('''
id: bdix.secondary
name: Secondary
version: 1.0.0
base_url: http://sec.local
database:
  enabled: true
  url: https://example.com/secondary
  filename: sec.db
''');
      final s2 = YamlSourceEngine.fromYamlString('''
id: bdix.primary
name: Primary
version: 1.0.0
base_url: http://pri.local
database:
  enabled: true
  url: https://example.com/primary
  filename: pri.db
''');
      PluginManager.instance.registerSource(s1);
      PluginManager.instance.registerSource(s2);
      PluginManager.instance.setPrimarySource('bdix.primary');
      addTearDown(() async {
        await PluginManager.instance.deletePlugin('bdix.secondary');
        await PluginManager.instance.deletePlugin('bdix.primary');
      });

      final container = ProviderContainer(
        overrides: [
          pluginSyncProvider.overrideWith(
            (ref) => PluginSyncService(customDio: dio, ref: ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      final service = container.read(pluginSyncProvider.notifier);
      await service.ensureInitialized();
      // Give secondary a dummy local DB so it becomes routine refresh (priority 3),
      // while primary is missing (priority 0).
      final dbDir = await AppPaths.databasesDir;
      final secDummy = File(p.join(dbDir, 'sec.db'))
        ..writeAsBytesSync(sampleBytes);
      service.state = {
        ...service.state,
        'bdix.secondary': PluginSyncState(
          pluginId: 'bdix.secondary',
          status: PluginSyncStatus.synced,
          databaseSizeBytes: secDummy.lengthSync(),
          localDbPath: secDummy.path,
          lastSyncedAt: DateTime.now().subtract(const Duration(hours: 24)),
        ),
      };

      await service.syncAllEnabledDatabases(awaitCompletion: true);

      expect(maxConcurrent, equals(1));
      expect(order, equals(['/primary', '/secondary']));
    });

    test('atomic hot-swap keeps localIndex ready, bumps mountRevision, and removes old vault file',
        () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_hotswap_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final samplePath = p.join(tmp.path, 'hotswap.db');
      final sampleBytes = (await _createSampleSqliteFile(samplePath)).readAsBytesSync();
      final dbDir = await AppPaths.databasesDir;
      final masterKey = await LocalVaultStorage.getOrCreateMasterKeyBytes();
      final oldOpaque = EncryptedDbRegistry.generateOpaqueFilename();
      final oldOpaquePath = p.join(dbDir, oldOpaque);
      await Fsvp1Storage.writeEncryptedFromStream(
        Stream.value(sampleBytes),
        oldOpaquePath,
        masterKey,
      );
      await EncryptedDbRegistry.setEntry(
        pluginId: 'bdix.swap',
        opaqueFilename: oldOpaque,
        remoteSha256: 'old-sha',
        customDbDir: dbDir,
      );

      final src = YamlSourceEngine.fromYamlString('''
id: bdix.swap
name: Swap Source
version: 1.0.0
base_url: http://swap.local
database:
  enabled: true
  url: https://example.com/swap.db
  filename: swap.db
''');
      PluginManager.instance.registerSource(src);
      addTearDown(() => PluginManager.instance.deletePlugin('bdix.swap'));

      final dio = Dio();
      dio.httpClientAdapter = _RecordingAdapter(
        (_) async => ResponseBody.fromBytes(sampleBytes, 200),
      );

      final container = ProviderContainer(
        overrides: [
          pluginSyncProvider.overrideWith(
            (ref) => PluginSyncService(customDio: dio, ref: ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      final localIndex = container.read(localIndexServiceProvider);
      final service = container.read(pluginSyncProvider.notifier);
      await service.ensureInitialized();
      expect(localIndex.isReady, isTrue);
      final revBefore = localIndex.mountRevision;

      var droppedToNotReady = false;
      void listener() {
        if (!localIndex.isReady) droppedToNotReady = true;
      }

      localIndex.addListener(listener);
      addTearDown(() => localIndex.removeListener(listener));

      await service.syncDatabase(src.manifest, force: true);

      expect(droppedToNotReady, isFalse);
      expect(localIndex.isReady, isTrue);
      expect(localIndex.mountRevision, greaterThan(revBefore));
      expect(File(oldOpaquePath).existsSync(), isFalse);
      final newEntry =
          await EncryptedDbRegistry.getEntry('bdix.swap', customDbDir: dbDir);
      expect(newEntry, isNotNull);
      expect(newEntry!.opaqueFilename, isNot(equals(oldOpaque)));
      expect(
        File(p.join(dbDir, newEntry.opaqueFilename)).existsSync(),
        isTrue,
      );
    });

    test('exponential backoff skips auto retry until window passes while force bypasses it',
        () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_backoff_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      var attempts = 0;
      final dio = Dio();
      dio.httpClientAdapter = _RecordingAdapter((_) async {
        attempts++;
        return ResponseBody.fromString('boom', 500);
      });

      final src = YamlSourceEngine.fromYamlString('''
id: bdix.backoff
name: Backoff Source
version: 1.0.0
base_url: http://backoff.local
database:
  enabled: true
  url: https://example.com/backoff.db
  filename: backoff.db
''');
      PluginManager.instance.registerSource(src);
      addTearDown(() => PluginManager.instance.deletePlugin('bdix.backoff'));

      final container = ProviderContainer(
        overrides: [
          pluginSyncProvider.overrideWith(
            (ref) => PluginSyncService(customDio: dio, ref: ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      final service = container.read(pluginSyncProvider.notifier);
      await service.ensureInitialized();

      // 1st automatic attempt fails and records backoff
      await service.syncAllEnabledDatabases(awaitCompletion: true);
      expect(attempts, equals(1));

      // 2nd automatic attempt inside backoff window is skipped
      await service.syncAllEnabledDatabases(awaitCompletion: true);
      expect(attempts, equals(1));

      // Forced manual sync bypasses backoff
      await service.syncAllEnabledDatabases(awaitCompletion: true, force: true);
      expect(attempts, equals(2));
    });

    test('LIVETV portal plugin never mounts SQLite or starts self-indexing',
        () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_live_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final liveSrc = YamlSourceEngine.fromYamlString('''
id: livetv.portal
name: BD Live TV
version: 1.0.0
category: LIVETV
type: html-live
base_url: http://livetv.local
''');
      PluginManager.instance.registerSource(liveSrc);
      addTearDown(() => PluginManager.instance.deletePlugin('livetv.portal'));

      final container = ProviderContainer();
      addTearDown(container.dispose);

      final service = container.read(pluginSyncProvider.notifier);
      await service.ensureInitialized();
      await service.handlePluginImported(liveSrc);
      await service.handleActivePluginSwitched('livetv.portal');

      final st = service.getState('livetv.portal');
      expect(st.status, equals(PluginSyncStatus.idle));
      expect(st.message, equals('Live TV Portal Mode'));
      expect(
        container.read(localIndexServiceProvider).getDbPath('livetv.portal'),
        isNull,
      );
    });

    test('cancelSync removes queued jobs and resets state cleanly', () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_sync_cancel_test');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final gate = Completer<void>();
      final dio = Dio();
      dio.httpClientAdapter = _RecordingAdapter((options) async {
        if (options.uri.path == '/first') {
          await gate.future;
        }
        return ResponseBody.fromString('not-sqlite', 500);
      });

      final first = YamlSourceEngine.fromYamlString('''
id: bdix.first
name: First
version: 1.0.0
base_url: http://first.local
database:
  enabled: true
  url: https://example.com/first
  filename: first.db
''');
      final second = YamlSourceEngine.fromYamlString('''
id: bdix.second
name: Second
version: 1.0.0
base_url: http://second.local
database:
  enabled: true
  url: https://example.com/second
  filename: second.db
''');
      PluginManager.instance.registerSource(first);
      PluginManager.instance.registerSource(second);
      addTearDown(() async {
        await PluginManager.instance.deletePlugin('bdix.first');
        await PluginManager.instance.deletePlugin('bdix.second');
      });

      final container = ProviderContainer(
        overrides: [
          pluginSyncProvider.overrideWith(
            (ref) => PluginSyncService(customDio: dio, ref: ref),
          ),
        ],
      );
      addTearDown(container.dispose);

      final service = container.read(pluginSyncProvider.notifier);
      await service.ensureInitialized();

      final f1 = service.enqueueSync(first.manifest, priority: 0, force: true);
      final f2 = service.enqueueSync(second.manifest, priority: 1, force: true);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Cancel second while first is blocking the queue.
      service.cancelSync('bdix.second');
      await f2.timeout(const Duration(seconds: 2));
      expect(service.getState('bdix.second').status, equals(PluginSyncStatus.idle));

      // Unblock first and let queue drain.
      gate.complete();
      await f1;
    });
  });
}
