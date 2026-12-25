import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/profile_generator.dart';
import 'package:fensy/core/sync/remote_config_sync_service.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/providers/auth_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../auth/auth_provider_test.dart';

class _CountingAdapter implements HttpClientAdapter {
  _CountingAdapter(this.onFetch);

  final Future<ResponseBody> Function(RequestOptions options) onFetch;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      onFetch(options);

  @override
  void close({bool force = false}) {}
}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier(FakeAuthApiClient authService, FakeQuicPresenceClient quic)
      : super(authService: authService, quicClient: quic) {
    state = const AuthState(
      status: AuthStatus.authenticated,
      token: 'test-token',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('PluginManager.syncFromRemote installs, updates, and removes stale plugins',
      () async {
    final tmp = Directory.systemTemp.createTempSync('fensy_remote_sync_test');
    AppPaths.setCustomRootDir(tmp.path);
    SharedPreferences.setMockInitialValues({});
    addTearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final manager = PluginManager.instance;
    for (final s in List.of(manager.sources)) {
      await manager.deletePlugin(s.manifest.id);
    }

    const yamlV1 = '''
id: bdix.alpha
name: Alpha Source
version: 1.0.0
base_url: http://alpha.local
''';
    const yamlBeta = '''
id: bdix.beta
name: Beta Source
version: 1.0.0
base_url: http://beta.local
''';

    // 1. Initial sync installs both alpha and beta
    final changed1 = await manager.syncFromRemote(const [
      RemotePluginPayload(
        id: 'bdix.alpha',
        name: 'Alpha Source',
        version: '1.0.0',
        sha256: 'a1',
        yamlContent: yamlV1,
      ),
      RemotePluginPayload(
        id: 'bdix.beta',
        name: 'Beta Source',
        version: '1.0.0',
        sha256: 'b1',
        yamlContent: yamlBeta,
      ),
    ]);
    expect(changed1, isTrue);
    expect(manager.getSource('bdix.alpha'), isNotNull);
    expect(manager.getSource('bdix.beta'), isNotNull);

    // 2. Identical second sync is a no-op
    final changed2 = await manager.syncFromRemote(const [
      RemotePluginPayload(
        id: 'bdix.alpha',
        name: 'Alpha Source',
        version: '1.0.0',
        sha256: 'a1',
        yamlContent: yamlV1,
      ),
      RemotePluginPayload(
        id: 'bdix.beta',
        name: 'Beta Source',
        version: '1.0.0',
        sha256: 'b1',
        yamlContent: yamlBeta,
      ),
    ]);
    expect(changed2, isFalse);

    // 3. Updating alpha and removing beta reconciles both changes cleanly
    const yamlV2 = '''
id: bdix.alpha
name: Alpha Source
version: 2.0.0
base_url: http://alpha2.local
''';
    final changed3 = await manager.syncFromRemote(const [
      RemotePluginPayload(
        id: 'bdix.alpha',
        name: 'Alpha Source',
        version: '2.0.0',
        sha256: 'a2',
        yamlContent: yamlV2,
      ),
    ]);
    expect(changed3, isTrue);
    expect(manager.getSource('bdix.alpha')?.manifest.version, '2.0.0');
    expect(manager.getSource('bdix.beta'), isNull);
  });

  test('ProfileGenerator.applyRemoteMihomoConfig tracks version & sha changes',
      () async {
    SharedPreferences.setMockInitialValues({});

    const sampleMihomo = '''
mixed-port: 30609
mode: rule
proxies:
  - name: DIRECT_NODE
    type: direct
''';

    final applied1 = await ProfileGenerator.applyRemoteMihomoConfig(
      yamlContent: sampleMihomo,
      sha256: 'sha-v1',
      version: 1,
    );
    expect(applied1, isTrue);

    final appliedSame = await ProfileGenerator.applyRemoteMihomoConfig(
      yamlContent: sampleMihomo,
      sha256: 'sha-v1',
      version: 1,
    );
    expect(appliedSame, isFalse);

    final appliedReset = await ProfileGenerator.applyRemoteMihomoConfig(
      yamlContent: '',
      sha256: 'sha-v2',
      version: 2,
    );
    expect(appliedReset, isTrue);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(ProfileGenerator.prefCustomYamlKey), isNull);
    expect(prefs.getInt(ProfileGenerator.prefRemoteMihomoVersionKey), 2);
  });

  test('RemoteConfigSyncNotifier starts unblocked when plugins cached and honors bundle cooldown',
      () async {
    final tmp = Directory.systemTemp.createTempSync('fensy_bundle_cooldown_test');
    AppPaths.setCustomRootDir(tmp.path);
    SharedPreferences.setMockInitialValues({
      RemoteConfigSyncNotifier.prefLastBundleSyncKey:
          DateTime.now().subtract(const Duration(minutes: 5)).toIso8601String(),
    });
    addTearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final cached = YamlSourceEngine.fromYamlString('''
id: bdix.cached
name: Cached Source
version: 1.0.0
base_url: http://cached.local
''');
    PluginManager.instance.registerSource(cached);
    addTearDown(() => PluginManager.instance.deletePlugin('bdix.cached'));

    var bundleHits = 0;
    final dio = Dio(BaseOptions(baseUrl: 'https://example.com'));
    dio.httpClientAdapter = _CountingAdapter((options) async {
      bundleHits++;
      return ResponseBody.fromString('{}', 500);
    });

    final fakeApi = FakeAuthApiClient();
    final fakeQuic = FakeQuicPresenceClient();
    addTearDown(fakeQuic.dispose);

    final container = ProviderContainer(
      overrides: [
        authServiceProvider.overrideWithValue(fakeApi),
        quicPresenceProvider.overrideWithValue(fakeQuic),
        authProvider.overrideWith(
          (ref) => _FakeAuthNotifier(fakeApi, fakeQuic),
        ),
        remoteConfigSyncProvider.overrideWith(
          (ref) => RemoteConfigSyncNotifier(ref, dio: dio),
        ),
      ],
    );
    addTearDown(container.dispose);

    // Warm start: bootstrapDone is immediately true (no blocking startup screen)
    expect(container.read(remoteConfigSyncProvider).bootstrapDone, isTrue);

    // Non-forced sync inside 30-min cooldown skips the network request
    await container.read(remoteConfigSyncProvider.notifier).syncNow();
    expect(bundleHits, equals(0));

    // Forced sync bypasses cooldown
    await container.read(remoteConfigSyncProvider.notifier).syncNow(force: true);
    expect(bundleHits, equals(1));
  });
}
