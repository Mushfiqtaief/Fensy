import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/auth/auth_config.dart';
import 'package:fensy/core/network/proxied_client.dart';

class AuthUser {
  final int id;
  final String username;
  final String displayName;

  const AuthUser({
    required this.id,
    required this.username,
    required this.displayName,
  });

  factory AuthUser.fromJson(Map<String, dynamic> json) {
    return AuthUser(
      id: (json['id'] as num?)?.toInt() ?? 0,
      username: json['username']?.toString() ?? '',
      displayName: json['display_name']?.toString() ?? '',
    );
  }

  String get effectiveName =>
      displayName.trim().isNotEmpty ? displayName.trim() : username;
}

class AuthLoginResult {
  final bool success;
  final String? token;
  final String? quicAddr;
  final AuthUser? user;
  final String? errorMessage;

  const AuthLoginResult({
    required this.success,
    this.token,
    this.quicAddr,
    this.user,
    this.errorMessage,
  });
}

enum SessionValidationStatus { valid, invalid, networkError }

class SessionValidationResult {
  final SessionValidationStatus status;
  final AuthUser? user;
  final String? quicAddr;
  final String? message;

  const SessionValidationResult({
    required this.status,
    this.user,
    this.quicAddr,
    this.message,
  });
}

abstract class AuthApiClient {
  Future<AuthLoginResult> login(String username, String password);
  Future<AuthLoginResult> autoLogin();
  Future<SessionValidationResult> verifySession(String token);
  Future<void> logout(String token);
  Future<String> getDeviceName();
}

class FensyAuthService implements AuthApiClient {
  FensyAuthService({Dio? dio})
      : _dio = dio ??
            createProxiedDio(
              baseOptions: BaseOptions(
                baseUrl: AuthConfig.apiBaseUrl,
                connectTimeout: const Duration(seconds: 10),
                receiveTimeout: const Duration(seconds: 10),
                headers: const {
                  'Accept': 'application/json',
                  'Content-Type': 'application/json',
                },
              ),
            );

  final Dio _dio;

  @override
  Future<String> getDeviceName() async {
    final deviceInfo = DeviceInfoPlugin();
    try {
      if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        return 'Windows (${info.computerName})';
      } else if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        return 'Android (${info.model})';
      } else if (Platform.isMacOS) {
        final info = await deviceInfo.macOsInfo;
        return 'macOS (${info.computerName})';
      } else if (Platform.isLinux) {
        final info = await deviceInfo.linuxInfo;
        return 'Linux (${info.name})';
      }
    } catch (_) {}
    return 'Fensy (${Platform.operatingSystem})';
  }

  Future<String> _getDeviceId() async {
    final deviceInfo = DeviceInfoPlugin();
    try {
      if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        return info.deviceId;
      } else if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        return info.id;
      } else if (Platform.isMacOS) {
        final info = await deviceInfo.macOsInfo;
        return info.systemGUID ?? 'macos_${info.computerName}';
      } else if (Platform.isLinux) {
        final info = await deviceInfo.linuxInfo;
        return info.machineId ?? 'linux_${Platform.localHostname}';
      }
    } catch (_) {}
    return 'device_${Platform.localHostname}';
  }

  @override
  Future<AuthLoginResult> login(String username, String password) async {
    try {
      final deviceName = await getDeviceName();
      final deviceId = await _getDeviceId();
      final res = await _dio.post<Map<String, dynamic>>(
        '/api/app/login',
        options: Options(extra: const {'skip_retry': true}),
        data: {
          'username': username.trim(),
          'password': password,
          'device_name': deviceName,
          'device_id': deviceId,
          'platform': Platform.operatingSystem,
          'app_version': AuthConfig.appVersion,
        },
      );

      final data = res.data;
      if (res.statusCode == 200 && data != null) {
        final token = data['token']?.toString();
        final quicAddr = data['quic_addr']?.toString() ?? AuthConfig.quicAddr;
        final userMap = data['user'] as Map<String, dynamic>?;
        if (token != null && token.isNotEmpty && userMap != null) {
          return AuthLoginResult(
            success: true,
            token: token,
            quicAddr: quicAddr,
            user: AuthUser.fromJson(userMap),
          );
        }
      }
      return const AuthLoginResult(
        success: false,
        errorMessage: 'Unexpected response from authentication server.',
      );
    } on DioException catch (e) {
      final serverMsg = _extractErrorMessage(e.response?.data);
      if (e.response?.statusCode == 401 ||
          e.response?.statusCode == 403 ||
          e.response?.statusCode == 429) {
        return AuthLoginResult(
          success: false,
          errorMessage: serverMsg ?? 'Invalid username or password.',
        );
      }
      AppLogger.warn('Auth', 'Login request failed: ${e.message}');
      return AuthLoginResult(
        success: false,
        errorMessage: serverMsg ??
            'Could not reach server (${AuthConfig.apiBaseUrl}). Check your connection.',
      );
    } catch (e) {
      AppLogger.error('Auth', 'Unexpected login error: $e', e);
      return const AuthLoginResult(
        success: false,
        errorMessage: 'Sign in failed unexpectedly.',
      );
    }
  }

  @override
  Future<AuthLoginResult> autoLogin() async {
    try {
      final deviceName = await getDeviceName();
      final deviceId = await _getDeviceId();
      final res = await _dio.post<Map<String, dynamic>>(
        '/api/app/auto-login',
        options: Options(extra: const {'skip_retry': true}),
        data: {
          'device_name': deviceName,
          'device_id': deviceId,
          'platform': Platform.operatingSystem,
          'app_version': AuthConfig.appVersion,
        },
      );

      final data = res.data;
      if (res.statusCode == 200 && data != null && data['allowed'] == true) {
        final token = data['token']?.toString();
        final quicAddr = data['quic_addr']?.toString() ?? AuthConfig.quicAddr;
        final userMap = data['user'] as Map<String, dynamic>?;
        if (token != null && token.isNotEmpty && userMap != null) {
          return AuthLoginResult(
            success: true,
            token: token,
            quicAddr: quicAddr,
            user: AuthUser.fromJson(userMap),
          );
        }
      }
      return const AuthLoginResult(success: false);
    } on DioException catch (e) {
      if (e.response?.statusCode == 403) {
        return AuthLoginResult(
          success: false,
          errorMessage: _extractErrorMessage(e.response?.data),
        );
      }
      AppLogger.info('Auth', 'Auto-login check skipped: ${e.message}');
      return const AuthLoginResult(success: false);
    } catch (_) {
      return const AuthLoginResult(success: false);
    }
  }

  @override
  Future<SessionValidationResult> verifySession(String token) async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '/api/app/me',
        options: Options(
          headers: {'Authorization': 'Bearer $token'},
          extra: const {'skip_retry': true},
        ),
      );
      final data = res.data;
      if (res.statusCode == 200 && data != null) {
        final userMap = data['user'] as Map<String, dynamic>?;
        return SessionValidationResult(
          status: SessionValidationStatus.valid,
          user: userMap != null ? AuthUser.fromJson(userMap) : null,
          quicAddr: data['quic_addr']?.toString() ?? AuthConfig.quicAddr,
        );
      }
      return const SessionValidationResult(
        status: SessionValidationStatus.networkError,
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        return SessionValidationResult(
          status: SessionValidationStatus.invalid,
          message: _extractErrorMessage(e.response?.data) ??
              'Your session expired or was revoked by an administrator.',
        );
      }
      return const SessionValidationResult(
        status: SessionValidationStatus.networkError,
      );
    } catch (_) {
      return const SessionValidationResult(
        status: SessionValidationStatus.networkError,
      );
    }
  }

  @override
  Future<void> logout(String token) async {
    try {
      await _dio.post<void>(
        '/api/app/logout',
        options: Options(
          headers: {'Authorization': 'Bearer $token'},
          extra: const {'skip_retry': true},
        ),
      );
    } catch (_) {}
  }

  String? _extractErrorMessage(dynamic data) {
    if (data is Map && data['error'] != null) {
      final msg = data['error'].toString().trim();
      if (msg.isNotEmpty) return msg;
    }
    return null;
  }
}
