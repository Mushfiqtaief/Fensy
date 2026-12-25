import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fensy/core/network/mpv_proxy_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('MpvProxyBridge requires 407 auth, forwards valid traffic, and handles mid-stream socket reset with zero zone errors', () async {
    final uncaughtErrors = <Object>[];

    // Run upstream mock server outside the guarded zone so only MpvProxyBridge's
    // own async zone behavior is under test.
    final upstreamServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstreamServer.close());

    upstreamServer.listen((upstreamClient) {
      unawaited(upstreamClient.done.then((_) {}, onError: (_) {}));
      upstreamClient.listen((_) {}, onError: (_) {}, onDone: () {});
      upstreamClient.write('HTTP/1.1 200 OK\r\nContent-Length: 1048576\r\n\r\n');
      Timer.periodic(const Duration(milliseconds: 5), (timer) {
        try {
          upstreamClient.add(List<int>.filled(16384, 0x41));
        } catch (_) {
          timer.cancel();
          upstreamClient.destroy();
        }
      });
    });

    await runZonedGuarded(() async {
      final bridge = MpvProxyBridge();
      final bridgePort = await bridge.start(
        upstreamPort: upstreamServer.port,
        username: 'user1',
        password: 'secret',
      );
      addTearDown(() => bridge.stop());

      // 1. Missing Proxy-Authorization must return RFC-compliant 407 Basic realm
      final unauthClient = await Socket.connect(InternetAddress.loopbackIPv4, bridgePort);
      unawaited(unauthClient.done.then((_) {}, onError: (_) {}));
      unauthClient.write('GET http://example.com/test.mkv HTTP/1.1\r\nHost: example.com\r\n\r\n');
      final unauthResp = await utf8.decoder.bind(unauthClient).join();
      expect(unauthResp, contains('407 Proxy Authentication Required'));
      expect(unauthResp, contains('Proxy-Authenticate: Basic realm="fensy"'));

      // 2. Authenticated client receives data, then abruptly resets socket mid-stream
      final authHeader = base64Encode(utf8.encode('user1:secret'));
      final authClient = await Socket.connect(InternetAddress.loopbackIPv4, bridgePort);
      unawaited(authClient.done.then((_) {}, onError: (_) {}));
      authClient.write(
        'GET http://example.com/movie.mkv HTTP/1.1\r\n'
        'Host: example.com\r\n'
        'Proxy-Authorization: Basic $authHeader\r\n\r\n',
      );

      final gotBytes = Completer<void>();
      final sub = authClient.listen((chunk) {
        if (!gotBytes.isCompleted && chunk.isNotEmpty) {
          gotBytes.complete();
        }
      });
      await gotBytes.future.timeout(const Duration(seconds: 3));
      await sub.cancel();
      // Abruptly destroy client socket while upstream is actively pumping data
      authClient.destroy();

      await Future<void>.delayed(const Duration(milliseconds: 120));
    }, (error, stack) {
      uncaughtErrors.add(error);
    });

    expect(uncaughtErrors, isEmpty);
  });
}
