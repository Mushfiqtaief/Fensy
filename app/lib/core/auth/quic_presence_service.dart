import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/auth/auth_config.dart';
import 'package:fensy/core/desktop/binary_extractor.dart';
import 'package:path/path.dart' as p;

enum QuicPresenceStatus { disconnected, connecting, connected }

abstract class QuicPresenceClient {
  QuicPresenceStatus get currentStatus;
  Stream<QuicPresenceStatus> get statusStream;
  Stream<String> get logoutStream;
  Stream<String> get configUpdateStream;
  Future<void> start({
    required String token,
    required String quicAddr,
    required String deviceName,
  });
  Future<void> stop();
}

/// Manages the native Go QUIC presence helper subprocess so the backend server
/// accurately tracks live connected Fensy users over UDP QUIC streams.
class QuicPresenceService implements QuicPresenceClient {
  QuicPresenceService._();
  static final QuicPresenceService instance = QuicPresenceService._();

  Process? _process;
  QuicPresenceStatus _status = QuicPresenceStatus.disconnected;
  bool _stopping = false;
  int _generation = 0;
  String? _lastToken;
  String? _lastQuicAddr;
  String? _lastDeviceName;
  int _reconnectAttempt = 0;
  Timer? _reconnectTimer;

  final _statusController = StreamController<QuicPresenceStatus>.broadcast();
  final _logoutController = StreamController<String>.broadcast();
  final _configUpdateController = StreamController<String>.broadcast();

  @override
  QuicPresenceStatus get currentStatus => _status;

  @override
  Stream<QuicPresenceStatus> get statusStream => _statusController.stream;

  @override
  Stream<String> get logoutStream => _logoutController.stream;

  @override
  Stream<String> get configUpdateStream => _configUpdateController.stream;

  void _setStatus(QuicPresenceStatus next) {
    if (_status == next) return;
    _status = next;
    _statusController.add(next);
  }

  /// Terminates any orphaned QUIC helper process left by an earlier crash.
  static Future<void> killStaleProcesses() async {
    try {
      final pidFile = File(p.join(await AppPaths.configDir, 'quic.pid'));
      if (await pidFile.exists()) {
        final pid = int.tryParse((await pidFile.readAsString()).trim());
        if (pid != null) {
          if (Platform.isWindows) {
            await Process.run('taskkill', ['/F', '/T', '/PID', '$pid']);
          } else {
            Process.killPid(pid, ProcessSignal.sigkill);
          }
        }
        await pidFile.delete();
      }
    } catch (_) {}
  }

  @override
  Future<void> start({
    required String token,
    required String quicAddr,
    required String deviceName,
  }) async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await stop();
    final gen = ++_generation;
    _stopping = false;
    _lastToken = token;
    _lastQuicAddr = quicAddr;
    _lastDeviceName = deviceName;
    _setStatus(QuicPresenceStatus.connecting);

    try {
      final binPath = await BinaryExtractor.extractQuicClientBinary();
      if (_stopping || gen != _generation) return;

      final addr = quicAddr.trim().isNotEmpty ? quicAddr.trim() : AuthConfig.quicAddr;
      AppLogger.info('QuicPresence', 'Starting QUIC client -> $addr');

      final proc = await Process.start(
        binPath,
        [
          '--server',
          addr,
          '--alpn',
          AuthConfig.quicAlpn,
          '--platform',
          Platform.operatingSystem,
          '--device',
          deviceName,
          '--version',
          AuthConfig.appVersion,
        ],
      );

      if (_stopping || gen != _generation) {
        proc.kill();
        return;
      }

      _process = proc;
      try {
        final pidFile = File(p.join(await AppPaths.configDir, 'quic.pid'));
        await pidFile.writeAsString('${proc.pid}');
      } catch (_) {}

      // Deliver token over stdin and keep pipe open so EOF signals parent exit.
      proc.stdin.writeln(token);
      await proc.stdin.flush();

      proc.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen((line) {
        if (gen != _generation) return;
        _handleStdoutLine(line);
      });

      proc.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen((line) {
        final t = line.trim();
        if (t.isNotEmpty) {
          AppLogger.warn('QuicPresence', t);
        }
      });

      unawaited(
        proc.exitCode.then((code) {
          if (gen == _generation) {
            _process = null;
            _setStatus(QuicPresenceStatus.disconnected);
            if (!_stopping) {
              AppLogger.warn('QuicPresence', 'QUIC helper exited with code $code');
              _scheduleReconnect(gen);
            }
          }
        }),
      );
    } catch (e) {
      AppLogger.warn('QuicPresence', 'Could not start QUIC helper: $e');
      if (gen == _generation) {
        _setStatus(QuicPresenceStatus.disconnected);
        if (!_stopping) {
          _scheduleReconnect(gen);
        }
      }
    }
  }

  void _scheduleReconnect(int expectedGen) {
    final token = _lastToken;
    final addr = _lastQuicAddr;
    final device = _lastDeviceName;
    if (_stopping ||
        token == null ||
        token.isEmpty ||
        addr == null ||
        device == null) {
      return;
    }
    const delays = <int>[2, 4, 8, 16, 30];
    final sec = delays[_reconnectAttempt < delays.length
        ? _reconnectAttempt
        : delays.length - 1];
    _reconnectAttempt++;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: sec), () {
      if (_stopping || expectedGen != _generation) return;
      unawaited(start(token: token, quicAddr: addr, deviceName: device));
    });
  }

  void _handleStdoutLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return;
      final status = decoded['status']?.toString();
      switch (status) {
        case 'connected':
          _reconnectAttempt = 0;
          _setStatus(QuicPresenceStatus.connected);
          AppLogger.info(
            'QuicPresence',
            'Connected over QUIC (live_count=${decoded['live_count'] ?? '?'})',
          );
          break;
        case 'connecting':
          _setStatus(QuicPresenceStatus.connecting);
          break;
        case 'disconnected':
          _setStatus(QuicPresenceStatus.disconnected);
          if (decoded['error'] != null) {
            AppLogger.warn('QuicPresence', 'QUIC disconnected: ${decoded['error']}');
          }
          break;
        case 'config_updated':
          final scope = decoded['scope']?.toString() ?? 'all';
          AppLogger.info('QuicPresence', 'Server pushed config update ($scope)');
          _configUpdateController.add(scope);
          break;
        case 'logout':
          _setStatus(QuicPresenceStatus.disconnected);
          final reason =
              decoded['reason']?.toString().trim().isNotEmpty == true
                  ? decoded['reason'].toString().trim()
                  : 'Signed out by administrator.';
          AppLogger.warn('QuicPresence', 'Server requested logout: $reason');
          _logoutController.add(reason);
          break;
      }
    } catch (_) {}
  }

  /// Called when the app returns to foreground so any background socket EPERM
  /// backoff clears immediately instead of waiting up to 30 seconds.
  void ensureConnectedOnResume() {
    if (_stopping) return;
    if (_status == QuicPresenceStatus.connected) return;
    final token = _lastToken;
    final addr = _lastQuicAddr;
    final device = _lastDeviceName;
    if (token == null || token.isEmpty || addr == null || device == null) {
      return;
    }
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectAttempt = 0;
    unawaited(start(token: token, quicAddr: addr, deviceName: device));
  }

  @override
  Future<void> stop() async {
    _stopping = true;
    _generation++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        await proc.stdin.close();
      } catch (_) {}
      try {
        await proc.exitCode.timeout(
          const Duration(milliseconds: 300),
          onTimeout: () {
            proc.kill();
            return -1;
          },
        );
      } catch (_) {
        try {
          proc.kill();
        } catch (_) {}
      }
    }
    try {
      final pidFile = File(p.join(await AppPaths.configDir, 'quic.pid'));
      if (await pidFile.exists()) {
        await pidFile.delete();
      }
    } catch (_) {}
    _setStatus(QuicPresenceStatus.disconnected);
  }
}
