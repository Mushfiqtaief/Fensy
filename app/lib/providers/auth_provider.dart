import 'dart:async';

import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/auth/auth_config.dart';
import 'package:fensy/core/auth/auth_service.dart';
import 'package:fensy/core/auth/quic_presence_service.dart';
import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/profile_generator.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AuthStatus { checking, unauthenticated, authenticated }

class AuthState {
  final AuthStatus status;
  final AuthUser? user;
  final String? token;
  final String? quicAddr;
  final QuicPresenceStatus quicStatus;
  final bool isSubmitting;
  final String? errorMessage;
  final String? noticeMessage;

  const AuthState({
    this.status = AuthStatus.checking,
    this.user,
    this.token,
    this.quicAddr,
    this.quicStatus = QuicPresenceStatus.disconnected,
    this.isSubmitting = false,
    this.errorMessage,
    this.noticeMessage,
  });

  AuthState copyWith({
    AuthStatus? status,
    AuthUser? user,
    String? token,
    String? quicAddr,
    QuicPresenceStatus? quicStatus,
    bool? isSubmitting,
    String? errorMessage,
    String? noticeMessage,
    bool clearError = false,
    bool clearNotice = false,
    bool clearSession = false,
  }) {
    return AuthState(
      status: status ?? this.status,
      user: clearSession ? null : (user ?? this.user),
      token: clearSession ? null : (token ?? this.token),
      quicAddr: clearSession ? null : (quicAddr ?? this.quicAddr),
      quicStatus: quicStatus ?? this.quicStatus,
      isSubmitting: isSubmitting ?? this.isSubmitting,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      noticeMessage: clearNotice ? null : (noticeMessage ?? this.noticeMessage),
    );
  }
}

final authServiceProvider = Provider<AuthApiClient>((ref) => FensyAuthService());

final quicPresenceProvider = Provider<QuicPresenceClient>(
  (ref) => QuicPresenceService.instance,
);

final authProvider = StateNotifierProvider<AuthNotifier, AuthState>((ref) {
  return AuthNotifier(
    authService: ref.watch(authServiceProvider),
    quicClient: ref.watch(quicPresenceProvider),
  );
});

class AuthNotifier extends StateNotifier<AuthState> {
  AuthNotifier({
    required AuthApiClient authService,
    required QuicPresenceClient quicClient,
  })  : _authService = authService,
        _quicClient = quicClient,
        super(const AuthState()) {
    _quicStatusSub = _quicClient.statusStream.listen((qs) {
      if (mounted) {
        state = state.copyWith(quicStatus: qs);
      }
    });
    _quicLogoutSub = _quicClient.logoutStream.listen((reason) {
      unawaited(_handleForcedLogout(reason));
    });
    unawaited(_restoreSession());
  }

  static const _prefTokenKey = 'fensy_auth_token';
  static const _prefUserIdKey = 'fensy_auth_user_id';
  static const _prefUsernameKey = 'fensy_auth_username';
  static const _prefDisplayNameKey = 'fensy_auth_display_name';
  static const _prefQuicAddrKey = 'fensy_auth_quic_addr';

  final AuthApiClient _authService;
  final QuicPresenceClient _quicClient;
  StreamSubscription<QuicPresenceStatus>? _quicStatusSub;
  StreamSubscription<String>? _quicLogoutSub;

  Future<void> _restoreSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final token = prefs.getString(_prefTokenKey);
      final username = prefs.getString(_prefUsernameKey);
      final displayName = prefs.getString(_prefDisplayNameKey) ?? '';
      final userId = prefs.getInt(_prefUserIdKey) ?? 0;
      final quicAddr = prefs.getString(_prefQuicAddrKey) ?? AuthConfig.quicAddr;

      if (!mounted) return;
      if (token == null || token.isEmpty || username == null || username.isEmpty) {
        final autoRes = await _authService.autoLogin();
        if (!mounted) return;
        if (autoRes.success && autoRes.token != null && autoRes.user != null) {
          final autoQuicAddr = autoRes.quicAddr ?? AuthConfig.quicAddr;
          await _saveCredentials(autoRes.token!, autoRes.user!, autoQuicAddr);
          if (!mounted) return;
          state = state.copyWith(
            status: AuthStatus.authenticated,
            user: autoRes.user,
            token: autoRes.token,
            quicAddr: autoQuicAddr,
            quicStatus: _quicClient.currentStatus,
            clearError: true,
            clearNotice: true,
          );
          final deviceName = await _authService.getDeviceName();
          if (!mounted || state.status != AuthStatus.authenticated) return;
          await _quicClient.start(
            token: autoRes.token!,
            quicAddr: autoQuicAddr,
            deviceName: deviceName,
          );
          return;
        }
        state = state.copyWith(
          status: AuthStatus.unauthenticated,
          clearSession: true,
          noticeMessage: autoRes.errorMessage,
          clearNotice: autoRes.errorMessage == null,
        );
        return;
      }

      final cachedUser = AuthUser(
        id: userId,
        username: username,
        displayName: displayName,
      );
      state = state.copyWith(
        status: AuthStatus.authenticated,
        user: cachedUser,
        token: token,
        quicAddr: quicAddr,
        quicStatus: _quicClient.currentStatus,
        clearError: true,
        clearNotice: true,
      );

      final validation = await _authService.verifySession(token);
      if (!mounted) return;

      if (validation.status == SessionValidationStatus.invalid) {
        await _clearLocalCredentials();
        await _quicClient.stop();
        if (!mounted) return;
        state = state.copyWith(
          status: AuthStatus.unauthenticated,
          clearSession: true,
          noticeMessage: validation.message ??
              'Your session expired or was revoked by an administrator.',
        );
        return;
      }

      final activeUser = validation.user ?? cachedUser;
      final effectiveQuicAddr = validation.quicAddr ?? quicAddr;
      if (validation.user != null) {
        await _saveCredentials(token, activeUser, effectiveQuicAddr);
      }
      if (!mounted) return;
      state = state.copyWith(user: activeUser, quicAddr: effectiveQuicAddr);

      final deviceName = await _authService.getDeviceName();
      if (!mounted || state.status != AuthStatus.authenticated) return;
      await _quicClient.start(
        token: token,
        quicAddr: effectiveQuicAddr,
        deviceName: deviceName,
      );
    } catch (e) {
      AppLogger.warn('Auth', 'Session restore bypassed: $e');
      if (mounted) {
        state = state.copyWith(
          status: AuthStatus.unauthenticated,
          clearSession: true,
        );
      }
    }
  }

  Future<bool> login(String username, String password) async {
    final trimmedUser = username.trim();
    if (trimmedUser.isEmpty || password.isEmpty) {
      state = state.copyWith(
        errorMessage: 'Please enter both username and password.',
        clearNotice: true,
      );
      return false;
    }

    state = state.copyWith(
      isSubmitting: true,
      clearError: true,
      clearNotice: true,
    );

    final res = await _authService.login(trimmedUser, password);
    if (!mounted) return false;

    if (!res.success || res.token == null || res.user == null) {
      state = state.copyWith(
        isSubmitting: false,
        errorMessage: res.errorMessage ?? 'Invalid username or password.',
      );
      return false;
    }

    final quicAddr = res.quicAddr ?? AuthConfig.quicAddr;
    await _saveCredentials(res.token!, res.user!, quicAddr);
    if (!mounted) return false;

    state = state.copyWith(
      status: AuthStatus.authenticated,
      user: res.user,
      token: res.token,
      quicAddr: quicAddr,
      isSubmitting: false,
      clearError: true,
      clearNotice: true,
    );

    final deviceName = await _authService.getDeviceName();
    if (!mounted) return true;
    unawaited(
      _quicClient.start(
        token: res.token!,
        quicAddr: quicAddr,
        deviceName: deviceName,
      ),
    );
    return true;
  }

  Future<void> logout({String? notice}) async {
    final token = state.token;
    await _quicClient.stop();
    if (token != null && token.isNotEmpty) {
      unawaited(_authService.logout(token));
    }
    await _clearLocalCredentials();
    if (!mounted) return;
    state = state.copyWith(
      status: AuthStatus.unauthenticated,
      quicStatus: QuicPresenceStatus.disconnected,
      isSubmitting: false,
      clearSession: true,
      clearError: true,
      noticeMessage: notice,
      clearNotice: notice == null,
    );
  }

  Future<void> _handleForcedLogout(String reason) async {
    if (state.status != AuthStatus.authenticated) return;
    await _quicClient.stop();
    await _clearLocalCredentials();
    if (!mounted) return;
    state = state.copyWith(
      status: AuthStatus.unauthenticated,
      quicStatus: QuicPresenceStatus.disconnected,
      isSubmitting: false,
      clearSession: true,
      clearError: true,
      noticeMessage: reason,
    );
  }

  Future<void> _saveCredentials(
    String token,
    AuthUser user,
    String quicAddr,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefTokenKey, token);
      await prefs.setInt(_prefUserIdKey, user.id);
      await prefs.setString(_prefUsernameKey, user.username);
      await prefs.setString(_prefDisplayNameKey, user.displayName);
      await prefs.setString(_prefQuicAddrKey, quicAddr);
    } catch (_) {}
  }

  Future<void> _clearLocalCredentials() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefTokenKey);
      await prefs.remove(_prefUserIdKey);
      await prefs.remove(_prefUsernameKey);
      await prefs.remove(_prefDisplayNameKey);
      await prefs.remove(_prefQuicAddrKey);
    } catch (_) {}
    await ProfileGenerator.clearStoredMihomoConfig();
    await PluginManager.instance.wipeAllPlugins();
    if (!AppPaths.isTestEnvironment) {
      unawaited(MihomoController.instance.restart());
    }
  }

  @override
  void dispose() {
    _quicStatusSub?.cancel();
    _quicLogoutSub?.cancel();
    super.dispose();
  }
}
