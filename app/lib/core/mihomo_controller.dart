import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/concord/concord_rpc_client.dart';
import 'package:fensy/core/concord/concord_transport.dart';
import 'package:fensy/core/desktop/binary_extractor.dart';
import 'package:fensy/core/network/mpv_proxy_bridge.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/core/profile_generator.dart';
import 'package:path/path.dart' as p;

enum MihomoStatus { stopped, starting, running, error }

class MihomoController {
  MihomoController._();
  static final instance = MihomoController._();

  ConcordRpcClient? _rpcClient;
  final MpvProxyBridge _mpvProxyBridge = MpvProxyBridge();
  MihomoStatus _status = MihomoStatus.stopped;
  int _controllerPort = 9090;
  int _mixedPort = 30609;
  String _proxyUsername = 'fensy';
  String _proxyPassword = '';
  String _controllerSecret = '';
  String? _coreVersion;
  String? _lastConfigDir;
  String? _lastError;
  String? _lastLog;
  Timer? _replayTimer;
  int _failureCount = 0;
  Future<bool>? _startFuture;
  Future<bool>? _healthCheckFuture;
  final _statusController = StreamController<MihomoStatus>.broadcast();

  MihomoStatus get status => _status;
  int get controllerPort => _controllerPort;
  int get mixedPort => _mixedPort;
  int? get mpvBridgePort => _mpvProxyBridge.port;
  String get proxyUsername => _proxyUsername;
  String get proxyPassword => _proxyPassword;
  String get controllerSecret => _controllerSecret;
  String? get coreVersion => _coreVersion;
  String? get lastError => _lastError;
  String? get lastLog => _lastLog;
  Stream<MihomoStatus> get statusStream => _statusController.stream;

  bool get _isCoreAlive => _rpcClient?.isConnected == true;

  void _setStatus(MihomoStatus newStatus) {
    if (_status == newStatus) return;
    _status = newStatus;
    _statusController.add(newStatus);
    ProxyRuntime.markReady(newStatus == MihomoStatus.running);
    AppLogger.info('FenzyCoreService', 'Core status changed to: ${newStatus.name}');
  }

  /// Removes any plaintext staging or Concord-persisted profile files so proxy
  /// credentials never linger on disk.
  static Future<void> _shredPlaintextArtifacts(
    String configDir, [
    String? stagePath,
  ]) async {
    if (stagePath != null) {
      try {
        final f = File(stagePath);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }

    for (final name in const ['config.yaml', 'accepted.json']) {
      try {
        final f = File(p.join(configDir, name));
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }

    try {
      final acceptedDir = Directory(p.join(configDir, 'accepted'));
      if (await acceptedDir.exists()) {
        await acceptedDir.delete(recursive: true);
      }
    } catch (_) {}

    try {
      final dir = Directory(configDir);
      if (await dir.exists()) {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is File &&
              p.basename(entity.path).startsWith('.fensy_stage_')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  static Future<void> killStaleProcesses() async {
    var killedAny = false;
    String? configDir;
    try {
      configDir = await AppPaths.configDir;
      for (final pidFileName in const ['concord.pid', 'mihomo.pid']) {
        final pidFile = File(p.join(configDir, pidFileName));
        if (await pidFile.exists()) {
          final pidStr = await pidFile.readAsString();
          final pid = int.tryParse(pidStr.trim());
          if (pid != null) {
            killedAny = true;
            AppLogger.info(
              'FenzyCoreService',
              'Terminating stale Fensy daemon PID: $pid ($pidFileName)',
            );
            if (Platform.isWindows) {
              await Process.run('taskkill', ['/F', '/T', '/PID', '$pid']);
            } else {
              Process.killPid(pid, ProcessSignal.sigkill);
            }
          }
          await pidFile.delete();
        }
      }
    } catch (_) {}
    if (configDir != null) {
      await _shredPlaintextArtifacts(configDir);
    }
    if (killedAny) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
  }

  static Future<bool> isPortAvailable(int port) async {
    ServerSocket? socket;
    try {
      socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
        shared: false,
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      await socket?.close();
    }
  }

  static Future<int> findAvailablePort(int preferredPort, [int maxAttempts = 15]) async {
    for (var port = preferredPort; port < preferredPort + maxAttempts; port++) {
      if (await isPortAvailable(port)) {
        return port;
      }
    }
    return preferredPort;
  }

  /// Asks the OS for an unused ephemeral loopback port so no predictable local
  /// port (such as 30609 or 9090) is statically occupied.
  static Future<int> findEphemeralPort() async {
    ServerSocket? socket;
    try {
      socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: false,
      );
      return socket.port;
    } finally {
      await socket?.close();
    }
  }

  Future<bool> start({
    String? executablePath,
    String? customConfigDir,
    int? mixedPort,
    int? controllerPort,
    String? customProxiesYaml,
    Duration timeout = const Duration(seconds: 45),
    bool killStale = true,
  }) {
    if (_status == MihomoStatus.running) {
      return Future<bool>.value(true);
    }
    final inFlight = _startFuture;
    if (inFlight != null) {
      return inFlight;
    }

    final future = _startInternal(
      executablePath: executablePath,
      customConfigDir: customConfigDir,
      mixedPort: mixedPort,
      controllerPort: controllerPort,
      customProxiesYaml: customProxiesYaml,
      timeout: timeout,
      killStale: killStale,
    );
    _startFuture = future;
    return future.whenComplete(() {
      if (identical(_startFuture, future)) {
        _startFuture = null;
      }
    });
  }

  void _recordCoreLog(String level, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    _lastLog = trimmed;
    final lower = level.toLowerCase();
    if (lower == 'error') {
      _lastError ??= trimmed;
      AppLogger.error('FenzyCoreService', trimmed);
    } else if (lower == 'warning' || lower == 'warn') {
      AppLogger.warn('FenzyCoreService', trimmed);
    } else {
      AppLogger.info('FenzyCoreService', trimmed);
    }
  }

  Future<bool> _startInternal({
    String? executablePath,
    String? customConfigDir,
    int? mixedPort,
    int? controllerPort,
    String? customProxiesYaml,
    Duration timeout = const Duration(seconds: 45),
    bool killStale = true,
  }) async {
    _lastError = null;
    _coreVersion = null;
    _setStatus(MihomoStatus.starting);
    AppLogger.info('FenzyCoreService', 'Initiating Concord core startup sequence...');

    // 1. Terminate any orphaned/stale processes holding ports or locks
    if (killStale) {
      await killStaleProcesses();
    }

    ConcordRpcClient? client;
    String? stagePath;
    String? configDir;

    try {
      // 2. Allocate ephemeral (or requested) loopback ports and fresh per-launch credentials
      final availableMixed = mixedPort != null
          ? await findAvailablePort(mixedPort)
          : await findEphemeralPort();

      int availableController;
      if (controllerPort != null) {
        availableController = await findAvailablePort(
          controllerPort == availableMixed ? controllerPort + 1 : controllerPort,
        );
      } else {
        do {
          availableController = await findEphemeralPort();
        } while (availableController == availableMixed);
      }

      _proxyUsername = 'fensy';
      _proxyPassword = ProfileGenerator.generateRandomToken(bytes: 24);
      _controllerSecret = ProfileGenerator.generateRandomToken(bytes: 24);
      ProfileGenerator.setSecretToken(_controllerSecret);

      final prepared = await ProfileGenerator.prepareRuntimeConfig(
        customConfigDir: customConfigDir,
        mixedPort: availableMixed,
        controllerPort: availableController,
        proxyNodesYaml: customProxiesYaml,
        proxyUsername: _proxyUsername,
        proxyPassword: _proxyPassword,
        controllerSecret: _controllerSecret,
      );

      configDir = prepared.configDir;
      _lastConfigDir = configDir;
      _mixedPort = prepared.mixedPort;
      _controllerPort = prepared.controllerPort;

      // Clean any stale plaintext artifacts before launching
      await _shredPlaintextArtifacts(configDir);

      // Register authenticated loopback proxy before traffic begins routing
      ProxyRuntime.configure(
        newHost: '127.0.0.1',
        newPort: prepared.mixedPort,
        newUsername: _proxyUsername,
        newPassword: _proxyPassword,
      );

      // 3. Connect to Concord via in-process FFI (Android) or authenticated IPC (Desktop)
      final ConcordTransport transport;
      int? androidSdkInt;
      if (Platform.isAndroid && executablePath == null) {
        final libPath = await BinaryExtractor.extractMihomoBinary();
        AppLogger.info('FenzyCoreService', 'Connecting in-process Concord FFI ($libPath)');
        try {
          final info = await DeviceInfoPlugin().androidInfo;
          androidSdkInt = info.version.sdkInt;
        } catch (_) {}
        transport = await ConcordAndroidFfiTransport.connect(libraryPath: libPath);
      } else {
        final binPath =
            executablePath ?? await BinaryExtractor.extractMihomoBinary();
        AppLogger.info('FenzyCoreService', 'Using Concord binary at: $binPath');
        final executable = File(binPath);
        if (!await executable.exists()) {
          _lastError = 'Concord binary not found at $binPath';
          AppLogger.error('FenzyCoreService', _lastError!);
          _setStatus(MihomoStatus.error);
          return false;
        }
        transport = await ConcordDesktopIpcTransport.connect(
          executablePath: binPath,
          pidFilePath: p.join(configDir, 'concord.pid'),
          onProcessLog: (line, {required bool isStderr}) {
            if (isStderr) {
              if (line.contains('[ERROR]') || line.contains('level=error')) {
                _recordCoreLog('error', line);
              } else if (line.contains('[WARNING]') || line.contains('level=warn')) {
                _recordCoreLog('warning', line);
              } else {
                _recordCoreLog('info', line);
              }
            } else {
              _recordCoreLog('info', line);
            }
          },
          handshakeTimeout: timeout < const Duration(seconds: 10)
              ? timeout
              : const Duration(seconds: 10),
        );
      }

      client = ConcordRpcClient(transport);
      _rpcClient = client;

      final activeClient = client;
      unawaited(
        activeClient.onClosed.then((_) {
          if (!identical(_rpcClient, activeClient)) return;
          AppLogger.warn('FenzyCoreService', 'Concord core session closed');
          _rpcClient = null;
          if (_status != MihomoStatus.stopped) {
            _lastError ??=
                'Core session closed unexpectedly. Last log: ${_lastLog ?? "none"}';
            _setStatus(MihomoStatus.error);
            _scheduleReplay();
          }
        }),
      );

      // 4. Handshake & apply hardened profile via JSON-RPC
      _coreVersion = await client.hello();
      AppLogger.info('FenzyCoreService', 'Concord RPC ready (version: $_coreVersion)');

      await client.init(configDir, sdkInt: androidSdkInt);

      stagePath = p.join(
        configDir,
        '.fensy_stage_${ProfileGenerator.generateRandomToken(bytes: 8)}.yaml',
      );
      await File(stagePath).writeAsString(prepared.yamlContent, flush: true);

      try {
        final applyResult = await client.applyWholeConfig(
          path: stagePath,
          externalController: '127.0.0.1:${prepared.controllerPort}',
          secret: _controllerSecret,
        );
        final warnings = applyResult['warnings'];
        if (warnings is List && warnings.isNotEmpty) {
          for (final w in warnings) {
            if (w is Map) {
              final level = w['level']?.toString() ?? 'info';
              final msg = w['message']?.toString() ?? '';
              if (msg.isNotEmpty) {
                _recordCoreLog(level, msg);
              }
            }
          }
        }
      } finally {
        await _shredPlaintextArtifacts(configDir, stagePath);
        stagePath = null;
      }

      await client.engineStart();

      // Best-effort live log subscription
      try {
        await client.watchLogs(
          level: 'info',
          onEntry: _recordCoreLog,
        );
      } catch (e) {
        AppLogger.warn('FenzyCoreService', 'Concord log.watch unavailable: $e');
      }

      // 5. Probe loopback listeners
      final ready = await _probeLoopback(
        controllerPort: prepared.controllerPort,
        mixedPort: prepared.mixedPort,
        timeout: timeout,
      );

      if (_status == MihomoStatus.stopped) {
        return false;
      }

      if (!_isCoreAlive) {
        if (_status == MihomoStatus.stopped) return false;
        _lastError ??=
            'Concord exited during startup. Last log: ${_lastLog ?? "none"}';
        AppLogger.error('FenzyCoreService', _lastError!);
        _setStatus(MihomoStatus.error);
        _scheduleReplay();
        return false;
      }

      if (ready) {
        if (_status == MihomoStatus.stopped) {
          await stop();
          return false;
        }
        try {
          final bridgePort = await _mpvProxyBridge.start(
            upstreamPort: prepared.mixedPort,
            username: _proxyUsername,
            password: _proxyPassword,
          );
          ProxyRuntime.configure(newMpvBridgePort: bridgePort);
        } catch (e) {
          AppLogger.warn(
            'FenzyCoreService',
            'MpvProxyBridge start failed ($e); libmpv will use direct proxy port.',
          );
        }
        _failureCount = 0;
        _replayTimer?.cancel();
        _setStatus(MihomoStatus.running);
        AppLogger.info(
          'FenzyCoreService',
          'Concord v$_coreVersion listening on 127.0.0.1 (mixed: ${prepared.mixedPort}, controller: ${prepared.controllerPort}, mpvBridge: ${_mpvProxyBridge.port})',
        );
        return true;
      }

      _lastError ??=
          'Concord ports (mixed: ${prepared.mixedPort}, controller: ${prepared.controllerPort}) '
          'never opened within ${timeout.inSeconds}s. Check if port is already in use.';
      AppLogger.error('FenzyCoreService', _lastError!);
      await stop();
      _setStatus(MihomoStatus.error);
      _scheduleReplay();
      return false;
    } catch (e, st) {
      if (configDir != null) {
        await _shredPlaintextArtifacts(configDir, stagePath);
      }
      if (client != null && identical(_rpcClient, client)) {
        _rpcClient = null;
        try {
          await client.close();
        } catch (_) {}
      }
      _lastError = e.toString();
      AppLogger.error('FenzyCoreService', 'Failed to start Concord core: $e', e, st);
      _setStatus(MihomoStatus.error);
      _scheduleReplay();
      return false;
    }
  }

  /// Probes whether both the controller port and mixed port are accepting connections.
  Future<bool> _probeLoopback({
    required int controllerPort,
    required int mixedPort,
    required Duration timeout,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    final deadline = DateTime.now().add(timeout);
    const backoffMs = <int>[50, 100, 150, 250];
    var attempt = 0;

    while (DateTime.now().isBefore(deadline)) {
      if (!_isCoreAlive) return false;

      bool controllerReady = false;
      bool mixedReady = false;

      Socket? socket1;
      try {
        socket1 = await Socket.connect(
          InternetAddress.loopbackIPv4,
          controllerPort,
          timeout: const Duration(milliseconds: 150),
        );
        controllerReady = true;
      } catch (_) {} finally {
        socket1?.destroy();
      }

      Socket? socket2;
      try {
        socket2 = await Socket.connect(
          InternetAddress.loopbackIPv4,
          mixedPort,
          timeout: const Duration(milliseconds: 150),
        );
        mixedReady = true;
      } catch (_) {} finally {
        socket2?.destroy();
      }

      if (controllerReady && mixedReady) {
        return true;
      }

      final delayMs =
          backoffMs[attempt < backoffMs.length ? attempt : backoffMs.length - 1];
      attempt++;
      await Future<void>.delayed(Duration(milliseconds: delayMs));
    }
    return false;
  }

  /// Queries live RSS bytes from Concord via JSON-RPC `core.stats`.
  Future<int?> getCoreMemoryRss() async {
    final client = _rpcClient;
    if (client == null || !client.isConnected) return null;
    try {
      return await client.getCoreStats();
    } catch (_) {
      return null;
    }
  }

  /// Requests Concord to release idle memory via JSON-RPC `core.releaseMemory`.
  Future<bool> releaseCoreMemory() async {
    final client = _rpcClient;
    if (client == null || !client.isConnected) return false;
    try {
      await client.releaseMemory();
      return true;
    } catch (e) {
      AppLogger.warn('FenzyCoreService', 'core.releaseMemory failed: $e');
      return false;
    }
  }

  Future<String?> getVersion([int? controllerPort]) async {
    final port = controllerPort ?? _controllerPort;
    Socket? socket;
    try {
      socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(seconds: 2),
      );
      final secret = _controllerSecret.isNotEmpty
          ? _controllerSecret
          : ProfileGenerator.secretToken;
      final authHeader =
          secret.isNotEmpty ? 'Authorization: Bearer $secret\r\n' : '';
      socket.write(
        'GET /version HTTP/1.1\r\n'
        'Host: 127.0.0.1:$port\r\n'
        '$authHeader'
        'Connection: close\r\n\r\n',
      );
      final response = await socket
          .cast<List<int>>()
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 3));
      final bodyStart = response.indexOf('\r\n\r\n');
      if (bodyStart == -1) return _coreVersion;
      var body = response.substring(bodyStart + 4).trim();
      final jsonStart = body.indexOf('{');
      final jsonEnd = body.lastIndexOf('}');
      if (jsonStart != -1 && jsonEnd > jsonStart) {
        body = body.substring(jsonStart, jsonEnd + 1);
      }
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final v = decoded['version']?.toString();
        if (v != null && v.isNotEmpty) return v;
      }
    } catch (e) {
      AppLogger.warn('FenzyCoreService', 'getVersion failed: $e');
    } finally {
      socket?.destroy();
    }
    return _isCoreAlive ? _coreVersion : null;
  }

  /// Verifies that the local Concord proxy and mpv bridge are still reachable
  /// after returning from OS background sleep; restarts or rebinds cleanly if dead.
  Future<bool> ensureHealthy() {
    if (AppPaths.isTestEnvironment) return Future<bool>.value(true);
    final inFlight = _startFuture;
    if (inFlight != null) return inFlight;
    final ongoingCheck = _healthCheckFuture;
    if (ongoingCheck != null) return ongoingCheck;

    final future = _ensureHealthyInternal();
    _healthCheckFuture = future;
    return future.whenComplete(() {
      if (identical(_healthCheckFuture, future)) {
        _healthCheckFuture = null;
      }
    });
  }

  Future<bool> _ensureHealthyInternal() async {
    if (!_isCoreAlive || _status != MihomoStatus.running) {
      AppLogger.info(
        'FenzyCoreService',
        'Core not running on resume (status=${_status.name}); starting...',
      );
      return start(killStale: true);
    }

    var proxyAlive = false;
    Socket? sock;
    try {
      sock = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _mixedPort,
        timeout: const Duration(milliseconds: 300),
      );
      proxyAlive = true;
    } catch (_) {
      proxyAlive = false;
    } finally {
      sock?.destroy();
    }

    if (!proxyAlive) {
      AppLogger.warn(
        'FenzyCoreService',
        'Local proxy port $_mixedPort unresponsive after resume; restarting core...',
      );
      await restart();
      return _status == MihomoStatus.running;
    }

    final bridgePort = _mpvProxyBridge.port;
    var bridgeAlive = false;
    if (bridgePort != null) {
      Socket? bridgeSock;
      try {
        bridgeSock = await Socket.connect(
          InternetAddress.loopbackIPv4,
          bridgePort,
          timeout: const Duration(milliseconds: 250),
        );
        bridgeAlive = true;
      } catch (_) {
        bridgeAlive = false;
      } finally {
        bridgeSock?.destroy();
      }
    }

    if (!bridgeAlive) {
      try {
        final newBridgePort = await _mpvProxyBridge.start(
          upstreamPort: _mixedPort,
          username: _proxyUsername,
          password: _proxyPassword,
        );
        ProxyRuntime.configure(newMpvBridgePort: newBridgePort);
        AppLogger.info(
          'FenzyCoreService',
          'Rebound MpvProxyBridge on port $newBridgePort after resume.',
        );
      } catch (e) {
        AppLogger.warn(
          'FenzyCoreService',
          'MpvProxyBridge rebind failed on resume ($e); keeping core running.',
        );
      }
    }
    return true;
  }

  Future<void> restart({
    int? mixedPort,
    int? controllerPort,
    String? customProxiesYaml,
  }) async {
    await stop();
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await start(
      mixedPort: mixedPort,
      controllerPort: controllerPort,
      customProxiesYaml: customProxiesYaml,
    );
  }

  void _scheduleReplay() {
    _replayTimer?.cancel();
    final delaySeconds = 2 * (1 << (_failureCount > 3 ? 3 : _failureCount));
    _failureCount++;
    AppLogger.info(
      'FenzyCoreService',
      'Auto-healing: core will replay/restart in ${delaySeconds}s (attempt #$_failureCount)...',
    );
    _replayTimer = Timer(Duration(seconds: delaySeconds), () async {
      if (_status != MihomoStatus.running && _status != MihomoStatus.starting) {
        await start();
      }
    });
  }

  Future<void> stop() async {
    _replayTimer?.cancel();
    _setStatus(MihomoStatus.stopped);
    await _mpvProxyBridge.stop();

    final client = _rpcClient;
    _rpcClient = null;
    if (client != null) {
      AppLogger.info(
        'FenzyCoreService',
        'Stopping Concord core (pid ${client.processId ?? "in-process"})...',
      );
      try {
        await client.engineStop().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      try {
        await client.close();
      } catch (_) {}
    }

    String? configDir = _lastConfigDir;
    _lastConfigDir = null;
    try {
      configDir ??= await AppPaths.configDir;
      for (final pidFileName in const ['concord.pid', 'mihomo.pid']) {
        final pidFile = File(p.join(configDir, pidFileName));
        if (await pidFile.exists()) {
          final pidStr = await pidFile.readAsString();
          final pid = int.tryParse(pidStr.trim());
          if (pid != null) {
            if (Platform.isWindows) {
              await Process.run('taskkill', ['/F', '/T', '/PID', '$pid']);
            } else {
              Process.killPid(pid, ProcessSignal.sigkill);
            }
          }
          await pidFile.delete();
        }
      }
    } catch (_) {}

    if (configDir != null) {
      await _shredPlaintextArtifacts(configDir);
    }

    _coreVersion = null;
    _proxyPassword = '';
    _controllerSecret = '';
    ProxyRuntime.configure(
      clearMpvBridgePort: true,
      newUsername: '',
      newPassword: '',
    );
    ProfileGenerator.setSecretToken('');

    _replayTimer?.cancel();
  }
}
