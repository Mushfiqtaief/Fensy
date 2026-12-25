import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fensy/core/concord/concord_transport.dart';

class ConcordRpcException implements Exception {
  const ConcordRpcException({
    required this.code,
    required this.message,
    this.data,
  });

  final int code;
  final String message;
  final Object? data;

  @override
  String toString() => 'ConcordRpcException($code): $message';
}

typedef ConcordEventCallback = void Function(Map<String, dynamic> params);

/// JSON-RPC 2.0 client over a [ConcordTransport].
///
/// Correlates unary request/response calls by integer `id` and dispatches
/// `$/event` stream notifications with automatic `$/credit` replenishment.
class ConcordRpcClient {
  ConcordRpcClient(this._transport) {
    _frameSub = _transport.frames.listen(
      _onFrame,
      onDone: _handleClosed,
      onError: (_) {},
    );
    _closedFuture = _transport.onClosed.then((_) => _handleClosed());
  }

  final ConcordTransport _transport;
  StreamSubscription<Uint8List>? _frameSub;
  Future<void>? _closedFuture;
  int _nextId = 1;
  bool _closed = false;

  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  final Map<int, ConcordEventCallback> _subscriptions = {};

  bool get isConnected => !_closed && _transport.isConnected;
  Future<void> get onClosed => _transport.onClosed;
  int? get processId => _transport.processId;

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
    Duration timeout = const Duration(seconds: 15),
  ]) {
    if (!isConnected) {
      return Future<Map<String, dynamic>>.error(
        StateError('Concord RPC client is closed'),
      );
    }

    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;

    final payload = jsonEncode(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    });

    try {
      _transport.send(Uint8List.fromList(utf8.encode(payload)));
    } catch (e, st) {
      _pending.remove(id);
      return Future<Map<String, dynamic>>.error(e, st);
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        notify(r'$/cancel', <String, dynamic>{'id': id});
        throw TimeoutException(
          'Concord RPC "$method" timed out after ${timeout.inSeconds}s',
          timeout,
        );
      },
    );
  }

  void notify(String method, Map<String, dynamic> params) {
    if (!isConnected) return;
    final payload = jsonEncode(<String, dynamic>{
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    });
    try {
      _transport.send(Uint8List.fromList(utf8.encode(payload)));
    } catch (_) {}
  }

  void _onFrame(Uint8List bytes) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final msg = Map<String, dynamic>.from(decoded);

    final method = msg['method'];
    if (method == r'$/event') {
      final rawParams = msg['params'];
      if (rawParams is Map) {
        final params = Map<String, dynamic>.from(rawParams);
        final sub = (params['sub'] as num?)?.toInt();
        if (sub != null) {
          final handler = _subscriptions[sub];
          if (handler != null) {
            try {
              handler(params);
            } catch (_) {}
          }
          if (params['resync'] != true) {
            notify(r'$/credit', <String, dynamic>{'sub': sub, 'n': 1});
          } else {
            _subscriptions.remove(sub);
          }
        }
      }
      return;
    }

    final rawId = msg['id'];
    final id = rawId is int ? rawId : (rawId is num ? rawId.toInt() : null);
    if (id == null) return;

    final completer = _pending.remove(id);
    if (completer == null || completer.isCompleted) return;

    final rawError = msg['error'];
    if (rawError is Map) {
      final code = (rawError['code'] as num?)?.toInt() ?? -32603;
      final message = rawError['message']?.toString() ?? 'Unknown RPC error';
      completer.completeError(
        ConcordRpcException(
          code: code,
          message: message,
          data: rawError['data'],
        ),
      );
      return;
    }

    final rawResult = msg['result'];
    if (rawResult is Map) {
      completer.complete(Map<String, dynamic>.from(rawResult));
    } else {
      completer.complete(<String, dynamic>{'value': rawResult});
    }
  }

  void _handleClosed() {
    if (_closed) return;
    _closed = true;
    final err = StateError('Concord RPC transport closed');
    final pending = List<Completer<Map<String, dynamic>>>.from(_pending.values);
    _pending.clear();
    _subscriptions.clear();
    for (final c in pending) {
      if (!c.isCompleted) {
        c.completeError(err);
      }
    }
  }

  Future<String> hello({
    String clientName = 'fensy',
    String clientVersion = '2.2.8',
  }) async {
    final result = await call('core.hello', <String, dynamic>{
      'protocol': const <String, dynamic>{'min': 1, 'max': 1},
      'client': <String, dynamic>{
        'name': clientName,
        'version': clientVersion,
      },
    });
    final server = result['server'];
    if (server is Map) {
      return server['version']?.toString() ?? 'unknown';
    }
    return 'unknown';
  }

  Future<void> init(String home, {int? sdkInt}) async {
    await call('core.init', <String, dynamic>{
      'home': home,
      if (sdkInt != null) 'sdkInt': sdkInt,
    });
  }

  Future<Map<String, dynamic>> applyWholeConfig({
    required String path,
    required String externalController,
    required String secret,
  }) {
    return call(
      'config.apply',
      <String, dynamic>{
        'source': <String, dynamic>{
          'whole': <String, dynamic>{
            'path': path,
            'host': <String, dynamic>{
              'externalController': externalController,
              'secret': secret,
            },
          },
        },
      },
      const Duration(seconds: 30),
    );
  }

  Future<void> engineStart() async {
    await call('engine.start', const <String, dynamic>{});
  }

  Future<void> engineStop() async {
    await call('engine.stop', const <String, dynamic>{});
  }

  Future<int> getCoreStats() async {
    final result = await call(
      'core.stats',
      const <String, dynamic>{},
      const Duration(seconds: 5),
    );
    return (result['rss'] as num?)?.toInt() ?? 0;
  }

  Future<void> releaseMemory() async {
    await call(
      'core.releaseMemory',
      const <String, dynamic>{},
      const Duration(seconds: 5),
    );
  }

  Future<int?> watchLogs({
    String level = 'info',
    required void Function(String level, String text) onEntry,
  }) async {
    final result = await call('log.watch', <String, dynamic>{
      'level': level,
      'ignoreLogLevel': false,
    });
    final sub = (result['sub'] as num?)?.toInt();
    if (sub == null) return null;
    _subscriptions[sub] = (params) {
      final data = params['data'];
      if (data is List) {
        for (final item in data) {
          if (item is Map) {
            final entryLevel = item['level']?.toString() ?? 'info';
            final text = item['text']?.toString() ?? '';
            if (text.isNotEmpty) {
              onEntry(entryLevel, text);
            }
          }
        }
      }
    };
    return sub;
  }

  Future<void> close() async {
    _handleClosed();
    try {
      await _frameSub?.cancel();
    } catch (_) {}
    _frameSub = null;
    await _transport.close();
    final closedFuture = _closedFuture;
    if (closedFuture != null) {
      try {
        await closedFuture;
      } catch (_) {}
    }
  }
}
