import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/network/mpv_proxy_bridge.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/core/profile_generator.dart';
import 'package:path/path.dart' as p;

void main() {
  group('ProfileGenerator Hardening', () {
    test('enforces loopback bind, disables skip-auth-prefixes, and injects proxy auth', () {
      const remoteYaml = '''
port: 7890
socks-port: 7891
allow-lan: true
bind-address: "*"
authentication:
  - "stale:creds"
skip-auth-prefixes:
  - "127.0.0.1/8"
proxies:
  - name: "DIRECT_NODE"
    type: direct
rules:
  - MATCH,DIRECT_NODE
''';

      final generated = ProfileGenerator.generateConfigYaml(
        mixedPort: 45123,
        controllerPort: 45124,
        proxyNodesYaml: remoteYaml,
        secret: 'ctrl-secret-hex',
        proxyUsername: 'fensy',
        proxyPassword: 'proxy-password-hex',
      );

      expect(generated, contains('mixed-port: 45123'));
      expect(generated, contains('allow-lan: false'));
      expect(generated, contains('bind-address: "127.0.0.1"'));
      expect(generated, contains('- "fensy:proxy-password-hex"'));
      expect(generated, contains('skip-auth-prefixes: []'));
      expect(generated, contains('external-controller: 127.0.0.1:45124'));
      expect(generated, contains('secret: "ctrl-secret-hex"'));
      expect(generated, isNot(contains('allow-lan: true')));
      expect(generated, isNot(contains('stale:creds')));
      expect(generated, isNot(contains('127.0.0.1/8')));
      expect(generated, isNot(contains('socks-port:')));
      expect(generated, isNot(contains('\nport:')));
    });

    test('ProxyRuntime formats authenticated and redacted proxy URLs and prefers bridge port', () {
      ProxyRuntime.configure(
        newHost: '127.0.0.1',
        newPort: 45123,
        newMpvBridgePort: 45999,
        newUsername: 'fensy',
        newPassword: 'secret-token',
      );
      expect(
        ProxyRuntime.mpvProxyUrl(),
        'http://fensy:secret-token@127.0.0.1:45999',
      );
      expect(
        ProxyRuntime.redactedProxyUrl(),
        'http://fensy:***@127.0.0.1:45999',
      );
      expect(
        ProxyRuntime.proxyAuthHeader,
        'Basic ${base64Encode(utf8.encode('fensy:secret-token'))}',
      );
      ProxyRuntime.configure(clearMpvBridgePort: true);
      expect(
        ProxyRuntime.mpvProxyUrl(),
        'http://fensy:secret-token@127.0.0.1:45123',
      );
      ProxyRuntime.configure(
        clearMpvBridgePort: true,
        newUsername: '',
        newPassword: '',
      );
    });
  });

  group('MpvProxyBridge RFC-7235 Auth Shim', () {
    test('emits Proxy-Authenticate: Basic realm="fensy", rejects bad auth with 403, and forwards valid requests', () async {
      final upstream = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async => upstream.close());

      upstream.listen((sock) async {
        final req = await sock
            .cast<List<int>>()
            .map((e) => String.fromCharCodes(e))
            .first;
        sock.write(
          'HTTP/1.1 200 OK\r\nContent-Length: ${req.length}\r\nConnection: close\r\n\r\n$req',
        );
        await sock.flush();
        sock.destroy();
      });

      final bridge = MpvProxyBridge();
      addTearDown(() async => bridge.stop());
      final bridgePort = await bridge.start(
        upstreamPort: upstream.port,
        username: 'fensy',
        password: 'bridge-secret-value',
      );

      // 1. Missing Proxy-Authorization -> 407 with RFC-7235 "Basic realm=..." (trailing space after Basic)
      final s1 = await Socket.connect(InternetAddress.loopbackIPv4, bridgePort);
      s1.write('GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n');
      final resp1 = await s1.cast<List<int>>().map(String.fromCharCodes).join();
      s1.destroy();
      expect(resp1, contains('407 Proxy Authentication Required'));
      expect(resp1, contains('Proxy-Authenticate: Basic realm="fensy"'));

      // 2. Wrong credentials -> 403 Forbidden
      final badAuth = base64Encode(utf8.encode('fensy:wrong'));
      final s2 = await Socket.connect(InternetAddress.loopbackIPv4, bridgePort);
      s2.write(
        'GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\nProxy-Authorization: Basic $badAuth\r\n\r\n',
      );
      final resp2 = await s2.cast<List<int>>().map(String.fromCharCodes).join();
      s2.destroy();
      expect(resp2, contains('403 Forbidden'));

      // 3. Valid credentials -> forwarded verbatim to upstream with Proxy-Authorization intact
      final goodAuth = base64Encode(utf8.encode('fensy:bridge-secret-value'));
      final s3 = await Socket.connect(InternetAddress.loopbackIPv4, bridgePort);
      s3.write(
        'GET http://example.com/test.mkv HTTP/1.1\r\nHost: example.com\r\nProxy-Authorization: Basic $goodAuth\r\n\r\n',
      );
      final resp3 = await s3.cast<List<int>>().map(String.fromCharCodes).join();
      s3.destroy();
      expect(resp3, startsWith('HTTP/1.1 200 OK'));
      expect(resp3, contains('GET http://example.com/test.mkv HTTP/1.1'));
      expect(resp3, contains('Proxy-Authorization: Basic $goodAuth'));
    });
  });

  group('MihomoController (Concord) Integration', () {
    test('starts hardened concord daemon, enforces proxy auth, gets version, and stops cleanly', () async {
      final fensyCorePath = p.join(Directory.current.path, 'assets', 'bin', 'fensyCore.exe');
      final concordPath = p.join(Directory.current.path, 'assets', 'bin', 'concord.exe');
      final binPath = File(fensyCorePath).existsSync() ? fensyCorePath : concordPath;

      if (!File(binPath).existsSync()) {
        return;
      }

      final tempDir = await Directory.systemTemp.createTemp('fensy_concord_test_');
      addTearDown(() async {
        try {
          if (await tempDir.exists()) await tempDir.delete(recursive: true);
        } catch (_) {}
      });

      final controller = MihomoController.instance;
      await controller.stop();

      final started = await controller.start(
        executablePath: binPath,
        customConfigDir: tempDir.path,
        timeout: const Duration(seconds: 10),
      );

      expect(started, isTrue, reason: controller.lastError);
      expect(controller.status, MihomoStatus.running);
      expect(controller.proxyPassword, isNotEmpty);
      expect(controller.controllerSecret, isNotEmpty);
      expect(controller.mixedPort, isNot(controller.controllerPort));
      expect(controller.mpvBridgePort, isNotNull);
      expect(ProxyRuntime.mpvBridgePort, equals(controller.mpvBridgePort));
      expect(
        File(p.join(tempDir.path, 'config.yaml')).existsSync(),
        isFalse,
        reason: 'Hardened config must never linger as config.yaml on disk',
      );
      expect(
        File(p.join(tempDir.path, 'accepted.json')).existsSync(),
        isFalse,
        reason: 'Concord accepted.json must be shredded after apply',
      );
      expect(
        Directory(p.join(tempDir.path, 'accepted')).existsSync(),
        isFalse,
        reason: 'Concord accepted/ body directory must be shredded after apply',
      );
      expect(
        tempDir
            .listSync()
            .whereType<File>()
            .where((f) => p.basename(f.path).startsWith('.fensy_stage_'))
            .toList(),
        isEmpty,
        reason: 'Staging YAML file must be shredded after apply',
      );

      // Unauthenticated proxy connection to mixed port must be rejected with 407
      final sock = await Socket.connect(
        InternetAddress.loopbackIPv4,
        controller.mixedPort,
        timeout: const Duration(seconds: 2),
      );
      sock.write('GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n');
      final rawResp = await sock
          .cast<List<int>>()
          .map((e) => String.fromCharCodes(e))
          .join()
          .timeout(const Duration(seconds: 3));
      sock.destroy();
      expect(rawResp, contains('407'));

      final version = await controller.getVersion();
      expect(version, isNotNull);
      expect(version, contains('0.1'));

      final rss = await controller.getCoreMemoryRss();
      expect(rss, isNotNull);
      expect(rss!, greaterThan(0));

      final released = await controller.releaseCoreMemory();
      expect(released, isTrue);

      await controller.stop();
      expect(controller.status, MihomoStatus.stopped);
      expect(controller.proxyPassword, isEmpty);
      expect(controller.mpvBridgePort, isNull);
      expect(ProxyRuntime.mpvBridgePort, isNull);
      expect(File(p.join(tempDir.path, 'config.yaml')).existsSync(), isFalse);
      expect(File(p.join(tempDir.path, 'accepted.json')).existsSync(), isFalse);
      expect(Directory(p.join(tempDir.path, 'accepted')).existsSync(), isFalse);
    });
  });
}
