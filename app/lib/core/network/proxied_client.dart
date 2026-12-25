import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fensy/core/app_logger.dart';

/// Whether the local mihomo core is accepting connections on its mixed port.
/// Every network client consults this so the app keeps working (direct) while
/// the proxy is starting, and routes through mihomo once it is up.
class ProxyRuntime {
  static bool _coreReady = false;
  static String host = '127.0.0.1';
  static int port = 30609;
  static int? mpvBridgePort;
  static String _proxyUsername = '';
  static String _proxyPassword = '';

  static int _rotationEpoch = 0;

  static int get rotationEpoch => _rotationEpoch;
  static bool get coreReady => _coreReady;
  static String get proxyUsername => _proxyUsername;
  static String get proxyPassword => _proxyPassword;
  static bool get hasProxyAuth =>
      _proxyUsername.isNotEmpty && _proxyPassword.isNotEmpty;

  /// RFC-7617 Basic auth header value for authenticated loopback requests.
  static String get proxyAuthHeader => hasProxyAuth
      ? 'Basic ${base64Encode(utf8.encode("$_proxyUsername:$_proxyPassword"))}'
      : '';

  static void configure({
    String? newHost,
    int? newPort,
    int? newMpvBridgePort,
    bool clearMpvBridgePort = false,
    String? newUsername,
    String? newPassword,
  }) {
    var rotated = false;
    if (newHost != null && newHost != host) {
      host = newHost;
      rotated = true;
    }
    if (newPort != null && newPort != port) {
      port = newPort;
      rotated = true;
    }
    if (clearMpvBridgePort) {
      mpvBridgePort = null;
    } else if (newMpvBridgePort != null) {
      mpvBridgePort = newMpvBridgePort;
    }
    if (newUsername != null && newUsername != _proxyUsername) {
      _proxyUsername = newUsername;
      rotated = true;
    }
    if (newPassword != null && newPassword != _proxyPassword) {
      _proxyPassword = newPassword;
      rotated = true;
    }
    if (rotated) {
      _rotationEpoch++;
    }
  }

  /// Proxy URL formatted for libmpv (`http://user:pass@127.0.0.1:port`).
  /// Prefers [mpvBridgePort] when running so libmpv sees a compliant RFC-7235
  /// `Basic realm="fensy"` challenge on 407 responses.
  static String mpvProxyUrl([int? overridePort]) {
    final p = overridePort ?? mpvBridgePort ?? port;
    if (hasProxyAuth) {
      return 'http://$_proxyUsername:$_proxyPassword@$host:$p';
    }
    return 'http://$host:$p';
  }

  /// Redacted proxy URL safe for diagnostic logs.
  static String redactedProxyUrl([int? overridePort]) {
    final p = overridePort ?? mpvBridgePort ?? port;
    if (hasProxyAuth) {
      return 'http://$_proxyUsername:***@$host:$p';
    }
    return 'http://$host:$p';
  }

  static void markReady(bool ready) {
    if (_coreReady == ready) return;
    _coreReady = ready;
    _rotationEpoch++;
    AppLogger.info(
      'Network',
      ready
          ? 'FenzyCoreService ready: routing traffic via ${hasProxyAuth ? "authenticated " : ""}$host:$port'
          : 'FenzyCoreService down: falling back to direct connections',
    );
  }
}

void _attachProxyAuth(HttpClient client) {
  if (ProxyRuntime.hasProxyAuth) {
    client.addProxyCredentials(
      ProxyRuntime.host,
      ProxyRuntime.port,
      '',
      HttpClientBasicCredentials(
        ProxyRuntime.proxyUsername,
        ProxyRuntime.proxyPassword,
      ),
    );
  }
  client.authenticateProxy =
      (String targetHost, int targetPort, String scheme, String? realm) async {
    if (ProxyRuntime.hasProxyAuth &&
        targetHost == ProxyRuntime.host &&
        targetPort == ProxyRuntime.port) {
      client.addProxyCredentials(
        targetHost,
        targetPort,
        realm ?? '',
        HttpClientBasicCredentials(
          ProxyRuntime.proxyUsername,
          ProxyRuntime.proxyPassword,
        ),
      );
      return true;
    }
    return false;
  };
}

class ProxiedHttpOverrides extends HttpOverrides {
  ProxiedHttpOverrides({
    String? proxyHost,
    int? proxyPort,
    this.enableProxy = true,
  }) {
    if (proxyHost != null || proxyPort != null) {
      ProxyRuntime.configure(newHost: proxyHost, newPort: proxyPort);
    }
  }

  final bool enableProxy;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.maxConnectionsPerHost = 32;
    if (enableProxy) {
      client.findProxy = _findProxy;
      _attachProxyAuth(client);
    }
    // Only allow bad certificates on loopback/localhost endpoints
    client.badCertificateCallback = (cert, host, port) =>
        host == '127.0.0.1' || host == 'localhost' || host == '::1';
    return client;
  }

  /// Uses the proxy only while the core is actually listening; loopback and
  /// the core's own endpoints always go direct so a request can never be
  /// routed back into mihomo while it is starting.
  static String _findProxy(Uri uri) {
    if (_isDirectTarget(uri) || !ProxyRuntime.coreReady) {
      return 'DIRECT';
    }
    return 'PROXY ${ProxyRuntime.host}:${ProxyRuntime.port}; DIRECT';
  }

  static bool _isDirectTarget(Uri uri) {
    final h = uri.host;
    return h == 'localhost' ||
        h == '127.0.0.1' ||
        h == '::1' ||
        h == '0.0.0.0';
  }
}

void setupGlobalProxy({
  String? host,
  int? port,
  bool enable = true,
}) {
  HttpOverrides.global = ProxiedHttpOverrides(
    proxyHost: host,
    proxyPort: port,
    enableProxy: enable,
  );
}

/// Dio with the same routing rules as [ProxiedHttpOverrides]: proxy when the
/// core is ready, direct otherwise, never proxied for loopback.
Dio createProxiedDio({
  String? proxyHost,
  int? proxyPort,
  bool useProxy = true,
  BaseOptions? baseOptions,
  int maxConnectionsPerHost = 32,
}) {
  if (proxyHost != null || proxyPort != null) {
    ProxyRuntime.configure(newHost: proxyHost, newPort: proxyPort);
  }
  final dio = Dio(baseOptions ?? BaseOptions());
  var adapterEpoch = ProxyRuntime.rotationEpoch;
  if (useProxy) {
    IOHttpClientAdapter buildAdapter() => IOHttpClientAdapter(
          createHttpClient: () {
            final client = HttpClient();
            client.maxConnectionsPerHost = maxConnectionsPerHost;
            client.idleTimeout = const Duration(seconds: 15);
            client.findProxy = ProxiedHttpOverrides._findProxy;
            _attachProxyAuth(client);
            client.badCertificateCallback = (cert, host, port) =>
                host == '127.0.0.1' || host == 'localhost' || host == '::1';
            return client;
          },
        );
    dio.httpClientAdapter = buildAdapter();
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (adapterEpoch != ProxyRuntime.rotationEpoch) {
            adapterEpoch = ProxyRuntime.rotationEpoch;
            try {
              dio.httpClientAdapter.close(force: true);
            } catch (_) {}
            dio.httpClientAdapter = buildAdapter();
          }
          handler.next(options);
        },
      ),
    );
  }

  // Automatic retry on proxy node timeouts or 502/503/504 Bad Gateway (idempotent methods only)
  dio.interceptors.add(
    InterceptorsWrapper(
      onError: (err, handler) async {
        if (err.requestOptions.extra['skip_retry'] == true ||
            err.requestOptions.cancelToken?.isCancelled == true ||
            err.requestOptions.responseType == ResponseType.stream) {
          return handler.next(err);
        }

        final method = err.requestOptions.method.toUpperCase();
        final isIdempotent =
            method == 'GET' || method == 'HEAD' || method == 'OPTIONS';
        if (!isIdempotent && err.requestOptions.extra['allow_retry'] != true) {
          return handler.next(err);
        }

        final status = err.response?.statusCode;
        final isTimeoutOrGatewayError = (status == 428 ||
            status == 429 ||
            status == 502 ||
            status == 503 ||
            status == 504 ||
            err.type == DioExceptionType.connectionTimeout ||
            err.type == DioExceptionType.receiveTimeout ||
            err.type == DioExceptionType.connectionError);

        final retryCount = (err.requestOptions.extra['retry_count'] as int?) ?? 0;

        if (isTimeoutOrGatewayError && retryCount < 3) {
          err.requestOptions.extra['retry_count'] = retryCount + 1;
          final delayMs = (1000 * (1 << retryCount)).clamp(1000, 4000);
          AppLogger.warn(
            'Network',
            'Proxy request failed (${status ?? err.type.name}). Retrying attempt ${retryCount + 1}/3 in ${delayMs}ms for ${err.requestOptions.path}...',
          );
          await Future<void>.delayed(Duration(milliseconds: delayMs));
          if (err.requestOptions.cancelToken?.isCancelled == true) {
            return handler.next(err);
          }
          try {
            final response = await dio.fetch(err.requestOptions);
            return handler.resolve(response);
          } catch (retryError) {
            if (retryError is DioException) {
              return handler.next(retryError);
            }
            return handler.next(err);
          }
        }
        return handler.next(err);
      },
    ),
  );

  return dio;
}
