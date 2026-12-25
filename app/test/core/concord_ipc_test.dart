import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fensy/core/concord/concord_ipc_auth.dart';
import 'package:fensy/core/concord/concord_rpc_client.dart';
import 'package:fensy/core/concord/concord_transport.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _hmacProof(
  String token,
  int role,
  Uint8List initiatorNonce,
  Uint8List responderNonce,
) {
  final data = BytesBuilder(copy: false)
    ..add(utf8.encode('concord-ipc/1'))
    ..addByte(role)
    ..add(initiatorNonce)
    ..add(responderNonce);
  return Uint8List.fromList(
    Hmac(sha256, utf8.encode(token)).convert(data.takeBytes()).bytes,
  );
}

class _FakeConcordTransport implements ConcordTransport {
  final StreamController<Uint8List> _frames =
      StreamController<Uint8List>.broadcast();
  final StreamController<Object> _errors =
      StreamController<Object>.broadcast();
  final Completer<void> _closed = Completer<void>();
  final List<Map<String, dynamic>> sentMessages = [];
  bool _connected = true;
  void Function(Map<String, dynamic> msg)? onSent;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<Object> get errors => _errors.stream;

  @override
  Future<void> get onClosed => _closed.future;

  @override
  bool get isConnected => _connected;

  @override
  int? get processId => 12345;

  @override
  void send(Uint8List frame) {
    if (!_connected) throw StateError('closed');
    final decoded = jsonDecode(utf8.decode(frame)) as Map<String, dynamic>;
    sentMessages.add(decoded);
    onSent?.call(decoded);
  }

  void pushIncoming(Map<String, dynamic> msg) {
    _frames.add(Uint8List.fromList(utf8.encode(jsonEncode(msg))));
  }

  @override
  Future<void> close() async {
    if (!_connected) return;
    _connected = false;
    await _frames.close();
    await _errors.close();
    if (!_closed.isCompleted) {
      _closed.complete();
    }
  }
}

void main() {
  group('ConcordIpcHandshake', () {
    test('completes mutual HMAC-SHA256 concord-ipc/1 authentication', () {
      const token = '00112233445566778899aabbccddeeff';
      final handshake = ConcordIpcHandshake(token, random: Random(42));
      final initiatorNonce = Uint8List.fromList(List.generate(16, (i) => i + 1));

      final reply = handshake.receive(initiatorNonce);
      expect(reply, isNotNull);
      expect(reply!.length, 48);
      expect(handshake.isComplete, isFalse);

      final responderNonce = reply.sublist(0, 16);
      final responderProof = reply.sublist(16, 48);
      expect(
        responderProof,
        equals(_hmacProof(token, 2, initiatorNonce, responderNonce)),
      );

      final initiatorProof =
          _hmacProof(token, 1, initiatorNonce, responderNonce);
      final finish = handshake.receive(initiatorProof);
      expect(finish, isNull);
      expect(handshake.isComplete, isTrue);
    });

    test('rejects wrong initiator proof', () {
      const token = '00112233445566778899aabbccddeeff';
      const wrongToken = 'ffeeddccbbaa99887766554433221100';
      final handshake = ConcordIpcHandshake(token);
      final initiatorNonce = Uint8List(16);

      final reply = handshake.receive(initiatorNonce)!;
      final responderNonce = reply.sublist(0, 16);
      final badProof =
          _hmacProof(wrongToken, 1, initiatorNonce, responderNonce);

      expect(
        () => handshake.receive(badProof),
        throwsA(isA<ConcordIpcAuthException>()),
      );
      expect(handshake.isComplete, isFalse);
    });

    test('rejects malformed nonce and proof lengths and bad token', () {
      expect(
        () => ConcordIpcHandshake('NOT-HEX'),
        throwsA(isA<ConcordIpcAuthException>()),
      );

      const token = '00112233445566778899aabbccddeeff';
      final handshake = ConcordIpcHandshake(token);
      expect(
        () => handshake.receive(Uint8List(8)),
        throwsA(isA<ConcordIpcAuthException>()),
      );

      handshake.receive(Uint8List(16));
      expect(
        () => handshake.receive(Uint8List(31)),
        throwsA(isA<ConcordIpcAuthException>()),
      );
    });
  });

  group('ConcordRpcClient', () {
    test('handles core.hello, RPC errors, and log.watch events with \$/credit', () async {
      final transport = _FakeConcordTransport();
      final client = ConcordRpcClient(transport);
      addTearDown(client.close);

      transport.onSent = (msg) {
        final id = msg['id'];
        final method = msg['method'];
        if (method == 'core.hello') {
          transport.pushIncoming({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'protocol': 1,
              'server': {'implementation': 'concord', 'version': '0.1.1'},
            },
          });
        } else if (method == 'core.stats') {
          transport.pushIncoming({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'rss': 12345678},
          });
        } else if (method == 'config.apply') {
          transport.pushIncoming({
            'jsonrpc': '2.0',
            'id': id,
            'error': {
              'code': -32011,
              'message': 'bad profile',
              'data': {'kind': 'rejected'},
            },
          });
        } else if (method == 'log.watch') {
          transport.pushIncoming({
            'jsonrpc': '2.0',
            'id': id,
            'result': {'sub': 7},
          });
        }
      };

      expect(await client.hello(), '0.1.1');
      expect(await client.getCoreStats(), 12345678);

      await expectLater(
        () => client.applyWholeConfig(
          path: 'x.yaml',
          externalController: '127.0.0.1:9090',
          secret: 'abc',
        ),
        throwsA(
          isA<ConcordRpcException>()
              .having((e) => e.code, 'code', -32011)
              .having((e) => e.message, 'message', 'bad profile'),
        ),
      );

      final receivedLogs = <(String, String)>[];
      final sub = await client.watchLogs(
        level: 'info',
        onEntry: (level, text) => receivedLogs.add((level, text)),
      );
      expect(sub, 7);

      transport.pushIncoming({
        'jsonrpc': '2.0',
        'method': r'$/event',
        'params': {
          'sub': 7,
          'seq': 1,
          'data': [
            {'level': 'info', 'time': 1000, 'text': 'hello from concord'},
            {'level': 'warning', 'time': 1001, 'text': 'heads up'},
          ],
        },
      });
      await Future<void>.delayed(Duration.zero);

      expect(receivedLogs, [
        ('info', 'hello from concord'),
        ('warning', 'heads up'),
      ]);
      expect(
        transport.sentMessages.any(
          (m) =>
              m['method'] == r'$/credit' &&
              m['params'] is Map &&
              (m['params'] as Map)['sub'] == 7 &&
              (m['params'] as Map)['n'] == 1,
        ),
        isTrue,
      );
    });
  });
}
