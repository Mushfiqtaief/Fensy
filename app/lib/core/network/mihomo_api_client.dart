import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/models/mihomo_telemetry_models.dart';
import 'package:fensy/core/profile_generator.dart';

class MihomoApiClient {
  String _resolveSecret() {
    final ctrlSecret = MihomoController.instance.controllerSecret;
    if (ctrlSecret.isNotEmpty) return ctrlSecret;
    return ProfileGenerator.secretToken;
  }

  MihomoApiClient({Dio? dio}) : _dio = dio ?? Dio() {
    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          final secret = _resolveSecret();
          if (secret.isNotEmpty) {
            options.headers['Authorization'] = 'Bearer $secret';
          }
          return handler.next(options);
        },
      ),
    );
  }

  final Dio _dio;

  String get _baseUrl =>
      'http://127.0.0.1:${MihomoController.instance.controllerPort}';

  /// Connects to GET /traffic and returns a broadcast stream of instantaneous rates.
  Stream<Traffic> getTrafficStream() {
    late StreamController<Traffic> controller;
    Timer? loopTimer;
    HttpClient? client;
    bool hasListeners = false;

    void stopClient() {
      try {
        client?.close(force: true);
      } catch (_) {}
      client = null;
    }

    void scheduleReconnect(Duration delay, void Function() callback) {
      loopTimer?.cancel();
      if (!hasListeners || controller.isClosed) return;
      loopTimer = Timer(delay, callback);
    }

    controller = StreamController<Traffic>.broadcast(
      onListen: () {
        hasListeners = true;
        void checkAndConnect() async {
          if (!hasListeners || controller.isClosed) return;
          stopClient();

          if (MihomoController.instance.status != MihomoStatus.running) {
            scheduleReconnect(const Duration(seconds: 1), checkAndConnect);
            return;
          }
          try {
            client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
            final request = await client!.getUrl(Uri.parse('$_baseUrl/traffic'));
            final secret = _resolveSecret();
            if (secret.isNotEmpty) {
              request.headers.set('Authorization', 'Bearer $secret');
            }
            final response = await request.close();
            if (response.statusCode == 200) {
              final lines = response
                  .cast<List<int>>()
                  .transform(const Utf8Decoder(allowMalformed: true))
                  .transform(const LineSplitter());
              await for (final line in lines) {
                if (!hasListeners || controller.isClosed) break;
                final trimmed = line.trim();
                if (trimmed.isEmpty) continue;
                try {
                  final json = jsonDecode(trimmed);
                  if (json is Map<String, dynamic>) {
                    controller.add(Traffic.fromJson(json));
                  }
                } catch (_) {}
              }
              // If stream ends cleanly on EOF, schedule seamless reconnection
              scheduleReconnect(const Duration(seconds: 1), checkAndConnect);
            } else {
              await response.drain<void>().catchError((_) {});
              scheduleReconnect(const Duration(seconds: 2), checkAndConnect);
            }
          } catch (_) {
            stopClient();
            scheduleReconnect(const Duration(seconds: 2), checkAndConnect);
          }
        }

        checkAndConnect();
      },
      onCancel: () {
        hasListeners = false;
        loopTimer?.cancel();
        stopClient();
      },
    );
    return controller.stream;
  }

  /// Fetches core memory statistics via Concord RPC `core.stats` (falling back
  /// to REST metadata) and process RSS.
  Future<CoreMemoryStats> getMemoryStats() async {
    final currentRss = ProcessInfo.currentRss;
    try {
      final rss = await MihomoController.instance.getCoreMemoryRss();
      if (rss != null) {
        return CoreMemoryStats(inuse: rss, osl: rss, appRss: currentRss);
      }
    } catch (_) {
      // Ignored on transient error
    }
    return CoreMemoryStats(appRss: currentRss);
  }

  /// Requests core runtime memory release via Concord RPC `core.releaseMemory`.
  Future<void> triggerGc() async {
    try {
      final released = await MihomoController.instance.releaseCoreMemory();
      if (released) {
        AppLogger.info('MihomoApi', 'Requested core memory release');
      } else {
        AppLogger.warn('MihomoApi', 'Memory release skipped (core unavailable)');
      }
    } catch (e) {
      AppLogger.warn('MihomoApi', 'Memory release request failed: $e');
    }
  }

  /// Fetches active connection socket list via GET /connections.
  Future<ConnectionsSnapshot> getConnections() async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$_baseUrl/connections',
        options: Options(
          receiveTimeout: const Duration(seconds: 3),
          sendTimeout: const Duration(seconds: 2),
        ),
      );
      if (res.statusCode == 200 && res.data != null) {
        return ConnectionsSnapshot.fromJson(res.data!);
      }
    } catch (_) {}
    return const ConnectionsSnapshot();
  }

  /// Terminates a specific connection socket.
  Future<void> closeConnection(String id) async {
    try {
      await _dio.delete<void>('$_baseUrl/connections/$id');
    } catch (e) {
      AppLogger.warn('MihomoApi', 'Failed to close connection $id: $e');
    }
  }

  /// Terminates all active connections.
  Future<void> closeAllConnections() async {
    try {
      await _dio.delete<void>('$_baseUrl/connections');
    } catch (e) {
      AppLogger.warn('MihomoApi', 'Failed to close all connections: $e');
    }
  }

  /// Reads current Clash configuration via GET /configs.
  Future<ClashConfigModel> getConfigs() async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$_baseUrl/configs',
        options: Options(
          receiveTimeout: const Duration(seconds: 2),
          sendTimeout: const Duration(seconds: 2),
        ),
      );
      if (res.statusCode == 200 && res.data != null) {
        return ClashConfigModel.fromJson(res.data!);
      }
    } catch (_) {}
    return const ClashConfigModel();
  }

  /// Updates routing mode (Rule, Global, Direct) via PATCH /configs.
  Future<void> patchMode(String mode) async {
    try {
      await _dio.patch<void>(
        '$_baseUrl/configs',
        data: {'mode': mode.toLowerCase()},
      );
      AppLogger.info('MihomoApi', 'Updated outbound mode to $mode');
    } catch (e) {
      AppLogger.error('MihomoApi', 'Failed to patch mode: $e');
    }
  }

  /// Updates allow-lan setting via PATCH /configs.
  Future<void> patchAllowLan(bool allow) async {
    try {
      await _dio.patch<void>(
        '$_baseUrl/configs',
        data: {'allow-lan': allow},
      );
    } catch (e) {
      AppLogger.error('MihomoApi', 'Failed to patch allow-lan: $e');
    }
  }

  /// Fetches proxy selector groups via GET /proxies.
  Future<List<ProxyGroupModel>> getProxyGroups() async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$_baseUrl/proxies',
        options: Options(
          receiveTimeout: const Duration(seconds: 3),
          sendTimeout: const Duration(seconds: 2),
        ),
      );
      if (res.statusCode == 200 && res.data != null) {
        final proxies = res.data!['proxies'] as Map<String, dynamic>? ?? {};
        final groups = <ProxyGroupModel>[];
        for (final entry in proxies.entries) {
          final val = entry.value;
          if (val is Map<String, dynamic>) {
            final type = val['type']?.toString().toLowerCase();
            if (type == 'selector' || type == 'urltest' || type == 'fallback') {
              groups.add(ProxyGroupModel.fromJson(val));
            }
          }
        }
        return groups;
      }
    } catch (_) {}
    return [];
  }

  /// Changes active proxy in a group via PUT /proxies/{group}.
  Future<void> selectProxy(String groupName, String proxyName) async {
    try {
      final encoded = Uri.encodeComponent(groupName);
      await _dio.put<void>(
        '$_baseUrl/proxies/$encoded',
        data: {'name': proxyName},
      );
      AppLogger.info('MihomoApi', 'Selected $proxyName in group $groupName');
    } catch (e) {
      AppLogger.error('MihomoApi', 'Failed to select proxy: $e');
    }
  }

  /// Measures delay of a proxy via GET /proxies/{name}/delay.
  Future<int?> testDelay(
    String proxyName, {
    String testUrl = 'http://www.gstatic.com/generate_204',
    int timeout = 5000,
  }) async {
    try {
      final encoded = Uri.encodeComponent(proxyName);
      final res = await _dio.get<Map<String, dynamic>>(
        '$_baseUrl/proxies/$encoded/delay',
        queryParameters: {'url': testUrl, 'timeout': timeout},
        options: Options(receiveTimeout: Duration(milliseconds: timeout + 1000)),
      );
      if (res.statusCode == 200 && res.data != null) {
        return (res.data!['delay'] as num?)?.toInt();
      }
    } catch (_) {}
    return null;
  }
}
