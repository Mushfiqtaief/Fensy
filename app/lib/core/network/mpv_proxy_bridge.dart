import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:fensy/core/app_logger.dart';

/// RFC-7235-compliant authenticated loopback proxy bridge for libmpv / FFmpeg.
///
/// Mihomo's HTTP listener replies with `Proxy-Authenticate: Basic` (without a
/// trailing space or `realm`), which FFmpeg's `libavformat/httpauth.c` rejects
/// because it checks `av_stristart(value, "Basic ", &p)`. This loopback shim runs
/// inside its own background [Isolate] with serialized write backpressure so
/// high-bitrate 4K video/seek streams never stall the UI isolate.
class MpvProxyBridge {
  static const int _maxHeaderBytes = 64 * 1024;
  static const Duration _headerTimeout = Duration(seconds: 10);
  static const int _backpressureHighWater = 256 * 1024;

  Isolate? _isolate;
  ReceivePort? _receivePort;
  SendPort? _cmdPort;
  int? _port;
  Future<void>? _stopping;

  int? get port => _port;
  bool get isRunning => _port != null;

  Future<int> start({
    required int upstreamPort,
    required String username,
    required String password,
  }) async {
    await stop();
    final token = base64Encode(utf8.encode('$username:$password'));
    final expectedAuthHeader = 'Basic $token';

    final rx = ReceivePort();
    _receivePort = rx;
    final boundCompleter = Completer<int>();
    final cmdCompleter = Completer<SendPort>();

    rx.listen((msg) {
      if (msg is SendPort) {
        if (!cmdCompleter.isCompleted) cmdCompleter.complete(msg);
        return;
      }
      if (msg is Map) {
        final type = msg['type'] as String?;
        if (type == 'bound') {
          final port = msg['port'] as int;
          if (!boundCompleter.isCompleted) boundCompleter.complete(port);
        } else if (type == 'error') {
          final err = msg['error']?.toString() ?? 'Unknown bridge error';
          if (!boundCompleter.isCompleted) {
            boundCompleter.completeError(StateError(err));
          }
        } else if (type == 'log') {
          AppLogger.warn('MpvProxyBridge', msg['message']?.toString() ?? '');
        }
      }
    });

    try {
      _isolate = await Isolate.spawn(
        _bridgeIsolateMain,
        <String, dynamic>{
          'replyPort': rx.sendPort,
          'upstreamPort': upstreamPort,
          'expectedAuthHeader': expectedAuthHeader,
        },
        debugName: 'MpvProxyBridge',
      );
      _cmdPort = await cmdCompleter.future.timeout(const Duration(seconds: 5));
      final boundPort =
          await boundCompleter.future.timeout(const Duration(seconds: 5));
      _port = boundPort;
      return boundPort;
    } catch (e) {
      await stop();
      rethrow;
    }
  }

  Future<void> stop() async {
    if (_stopping != null) {
      await _stopping;
      return;
    }
    final completer = Completer<void>();
    _stopping = completer.future;
    try {
      _port = null;
      final cmdPort = _cmdPort;
      _cmdPort = null;
      if (cmdPort != null) {
        final ack = ReceivePort();
        try {
          cmdPort.send(<String, dynamic>{'cmd': 'stop', 'ack': ack.sendPort});
          await ack.first.timeout(const Duration(milliseconds: 350));
        } catch (_) {
        } finally {
          ack.close();
        }
      }
      _isolate?.kill(priority: Isolate.immediate);
      _isolate = null;
      _receivePort?.close();
      _receivePort = null;
    } finally {
      completer.complete();
      _stopping = null;
    }
  }

  static void _bridgeIsolateMain(Map<String, dynamic> init) async {
    final replyPort = init['replyPort'] as SendPort;
    final upstreamPort = init['upstreamPort'] as int;
    final expectedAuthHeader = init['expectedAuthHeader'] as String;

    final cmdRx = ReceivePort();
    replyPort.send(cmdRx.sendPort);

    final activeSockets = <Socket>{};
    ServerSocket? server;
    StreamSubscription<Socket>? acceptSub;

    Future<void> shutdown() async {
      await acceptSub?.cancel();
      acceptSub = null;
      try {
        await server?.close();
      } catch (_) {}
      server = null;
      final sockets = List<Socket>.from(activeSockets);
      activeSockets.clear();
      for (final s in sockets) {
        try {
          s.destroy();
        } catch (_) {}
      }
      cmdRx.close();
    }

    cmdRx.listen((msg) async {
      if (msg is Map && msg['cmd'] == 'stop') {
        final ack = msg['ack'] as SendPort?;
        await shutdown();
        ack?.send(true);
      }
    });

    try {
      server = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: false,
      );
      acceptSub = server!.listen(
        (client) {
          unawaited(
            _handleClientInIsolate(
              client: client,
              upstreamPort: upstreamPort,
              expectedAuthHeader: expectedAuthHeader,
              activeSockets: activeSockets,
            ),
          );
        },
        onError: (Object err) {
          replyPort.send(<String, dynamic>{
            'type': 'log',
            'message': 'Accept error: $err',
          });
        },
        cancelOnError: false,
      );
      replyPort.send(<String, dynamic>{'type': 'bound', 'port': server!.port});
    } catch (e) {
      replyPort.send(<String, dynamic>{'type': 'error', 'error': '$e'});
      await shutdown();
    }
  }

  static Future<void> _handleClientInIsolate({
    required Socket client,
    required int upstreamPort,
    required String expectedAuthHeader,
    required Set<Socket> activeSockets,
  }) async {
    if (!client.remoteAddress.isLoopback) {
      client.destroy();
      return;
    }

    unawaited(client.done.then((_) {}, onError: (_) {}));

    activeSockets.add(client);
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final headerBuffer = BytesBuilder(copy: false);
    final headerDone = Completer<int>();
    Timer? timeoutTimer;
    StreamSubscription<Uint8List>? clientSub;

    void cleanupClient() {
      timeoutTimer?.cancel();
      activeSockets.remove(client);
      try {
        client.destroy();
      } catch (_) {}
    }

    timeoutTimer = Timer(_headerTimeout, () {
      if (!headerDone.isCompleted) {
        headerDone.complete(-2);
      }
    });

    clientSub = client.listen(
      (Uint8List chunk) {
        if (headerDone.isCompleted) return;
        if (headerBuffer.length + chunk.length > _maxHeaderBytes) {
          headerDone.complete(-3);
          return;
        }
        headerBuffer.add(chunk);
        final idx = _indexOfHeaderEnd(headerBuffer.toBytes());
        if (idx >= 0) {
          clientSub?.pause();
          headerDone.complete(idx);
        }
      },
      onError: (_) {
        if (!headerDone.isCompleted) {
          headerDone.complete(-1);
        }
      },
      onDone: () {
        if (!headerDone.isCompleted) {
          headerDone.complete(-1);
        }
      },
      cancelOnError: true,
    );

    final headerEndIdx = await headerDone.future;
    timeoutTimer.cancel();

    if (headerEndIdx < 0) {
      if (headerEndIdx == -3) {
        await _sendSimpleResponse(
          client,
          'HTTP/1.1 431 Request Header Fields Too Large\r\n'
          'Content-Length: 0\r\n'
          'Connection: close\r\n\r\n',
        );
      }
      await clientSub.cancel();
      cleanupClient();
      return;
    }

    final initialBytes = headerBuffer.takeBytes();
    final headerText = latin1.decode(initialBytes.sublist(0, headerEndIdx));
    final suppliedAuth = _extractProxyAuthorization(headerText);

    if (suppliedAuth == null) {
      await _sendSimpleResponse(
        client,
        'HTTP/1.1 407 Proxy Authentication Required\r\n'
        'Proxy-Authenticate: Basic realm="fensy"\r\n'
        'Content-Length: 0\r\n'
        'Connection: close\r\n\r\n',
      );
      await clientSub.cancel();
      cleanupClient();
      return;
    }

    if (!_constantTimeEquals(suppliedAuth, expectedAuthHeader)) {
      await _sendSimpleResponse(
        client,
        'HTTP/1.1 403 Forbidden\r\n'
        'Content-Length: 0\r\n'
        'Connection: close\r\n\r\n',
      );
      await clientSub.cancel();
      cleanupClient();
      return;
    }

    Socket? upstream;
    try {
      upstream = await Socket.connect(
        InternetAddress.loopbackIPv4,
        upstreamPort,
        timeout: const Duration(seconds: 5),
      );
      activeSockets.add(upstream);
      try {
        upstream.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      upstream.add(initialBytes);
    } catch (_) {
      await _sendSimpleResponse(
        client,
        'HTTP/1.1 502 Bad Gateway\r\n'
        'Content-Length: 0\r\n'
        'Connection: close\r\n\r\n',
      );
      await clientSub.cancel().catchError((_) {});
      if (upstream != null) {
        activeSockets.remove(upstream);
        try {
          upstream.destroy();
        } catch (_) {}
      }
      cleanupClient();
      return;
    }

    var closed = false;
    StreamSubscription<Uint8List>? upstreamSub;
    var clientQueued = 0;
    var upstreamQueued = 0;
    var flushingClient = false;
    var flushingUpstream = false;

    void closeBoth() {
      if (closed) return;
      closed = true;
      unawaited((clientSub?.cancel() ?? Future<void>.value()).catchError((_) {}));
      unawaited((upstreamSub?.cancel() ?? Future<void>.value()).catchError((_) {}));
      activeSockets.remove(client);
      activeSockets.remove(upstream);
      try {
        client.destroy();
      } catch (_) {}
      try {
        upstream?.destroy();
      } catch (_) {}
    }

    unawaited(client.done.then((_) => closeBoth(), onError: (_) => closeBoth()));
    unawaited(upstream.done.then((_) => closeBoth(), onError: (_) => closeBoth()));

    clientSub.onData((Uint8List data) {
      if (closed) return;
      try {
        upstream!.add(data);
        upstreamQueued += data.length;
        if (!flushingUpstream && upstreamQueued >= _backpressureHighWater) {
          flushingUpstream = true;
          clientSub?.pause();
          upstream.flush().then((_) {
            flushingUpstream = false;
            upstreamQueued = 0;
            if (!closed) clientSub?.resume();
          }, onError: (_) => closeBoth());
        }
      } catch (_) {
        closeBoth();
      }
    });
    clientSub.onError((Object _) => closeBoth());
    clientSub.onDone(() => closeBoth());

    upstreamSub = upstream.listen(
      (Uint8List data) {
        if (closed) return;
        try {
          client.add(data);
          clientQueued += data.length;
          if (!flushingClient && clientQueued >= _backpressureHighWater) {
            flushingClient = true;
            upstreamSub?.pause();
            client.flush().then((_) {
              flushingClient = false;
              clientQueued = 0;
              if (!closed) upstreamSub?.resume();
            }, onError: (_) => closeBoth());
          }
        } catch (_) {
          closeBoth();
        }
      },
      onError: (_) => closeBoth(),
      onDone: () => closeBoth(),
      cancelOnError: true,
    );

    clientSub.resume();
  }

  static Future<void> _sendSimpleResponse(Socket socket, String response) async {
    try {
      socket.write(response);
      await socket.flush().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  static int _indexOfHeaderEnd(Uint8List bytes) {
    for (var i = 0; i <= bytes.length - 4; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i + 4;
      }
    }
    return -1;
  }

  static String? _extractProxyAuthorization(String headerText) {
    final lines = headerText.split('\n');
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i].trimRight();
      if (line.isEmpty) continue;
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim().toLowerCase();
      if (name == 'proxy-authorization') {
        return line.substring(colon + 1).trim();
      }
    }
    return null;
  }

  static bool _constantTimeEquals(String a, String b) {
    final bytesA = utf8.encode(a);
    final bytesB = utf8.encode(b);
    if (bytesA.length != bytesB.length) return false;
    var diff = 0;
    for (var i = 0; i < bytesA.length; i++) {
      diff |= bytesA[i] ^ bytesB[i];
    }
    return diff == 0;
  }
}
