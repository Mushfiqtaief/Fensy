import 'dart:async';

import 'package:fensy/core/auth/auth_service.dart';
import 'package:fensy/core/auth/quic_presence_service.dart';
import 'package:fensy/providers/auth_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class FakeAuthApiClient implements AuthApiClient {
  AuthLoginResult nextLoginResult = const AuthLoginResult(
    success: true,
    token: 'tok-123',
    quicAddr: '127.0.0.1:4244',
    user: AuthUser(id: 7, username: 'alice', displayName: 'Alice'),
  );

  AuthLoginResult nextAutoLoginResult = const AuthLoginResult(success: false);

  SessionValidationResult nextVerifyResult = const SessionValidationResult(
    status: SessionValidationStatus.valid,
    user: AuthUser(id: 7, username: 'alice', displayName: 'Alice'),
    quicAddr: '127.0.0.1:4244',
  );

  int loginCalls = 0;
  int autoLoginCalls = 0;
  int verifyCalls = 0;
  int logoutCalls = 0;

  @override
  Future<String> getDeviceName() async => 'TestDevice';

  @override
  Future<AuthLoginResult> login(String username, String password) async {
    loginCalls++;
    return nextLoginResult;
  }

  @override
  Future<AuthLoginResult> autoLogin() async {
    autoLoginCalls++;
    return nextAutoLoginResult;
  }

  @override
  Future<void> logout(String token) async {
    logoutCalls++;
  }

  @override
  Future<SessionValidationResult> verifySession(String token) async {
    verifyCalls++;
    return nextVerifyResult;
  }
}

class FakeQuicPresenceClient implements QuicPresenceClient {
  final _statusCtrl = StreamController<QuicPresenceStatus>.broadcast();
  final _logoutCtrl = StreamController<String>.broadcast();
  final _configUpdateCtrl = StreamController<String>.broadcast();
  QuicPresenceStatus _status = QuicPresenceStatus.disconnected;

  int startCalls = 0;
  int stopCalls = 0;
  String? lastToken;

  @override
  QuicPresenceStatus get currentStatus => _status;

  @override
  Stream<QuicPresenceStatus> get statusStream => _statusCtrl.stream;

  @override
  Stream<String> get logoutStream => _logoutCtrl.stream;

  @override
  Stream<String> get configUpdateStream => _configUpdateCtrl.stream;

  @override
  Future<void> start({
    required String token,
    required String quicAddr,
    required String deviceName,
  }) async {
    startCalls++;
    lastToken = token;
    _status = QuicPresenceStatus.connected;
    _statusCtrl.add(_status);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    _status = QuicPresenceStatus.disconnected;
    _statusCtrl.add(_status);
  }

  void triggerForcedLogout(String reason) {
    _logoutCtrl.add(reason);
  }

  Future<void> dispose() async {
    await _statusCtrl.close();
    await _logoutCtrl.close();
    await _configUpdateCtrl.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('AuthNotifier starts unauthenticated when no session stored', () async {
    SharedPreferences.setMockInitialValues({});
    final fakeApi = FakeAuthApiClient();
    final fakeQuic = FakeQuicPresenceClient();
    addTearDown(fakeQuic.dispose);

    final container = ProviderContainer(
      overrides: [
        authServiceProvider.overrideWithValue(fakeApi),
        quicPresenceProvider.overrideWithValue(fakeQuic),
      ],
    );
    addTearDown(container.dispose);

    container.read(authProvider);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final state = container.read(authProvider);
    expect(state.status, AuthStatus.unauthenticated);
    expect(state.user, isNull);
    expect(fakeQuic.startCalls, 0);
  });

  test('AuthNotifier login persists token and starts QUIC presence', () async {
    SharedPreferences.setMockInitialValues({});
    final fakeApi = FakeAuthApiClient();
    final fakeQuic = FakeQuicPresenceClient();
    addTearDown(fakeQuic.dispose);

    final container = ProviderContainer(
      overrides: [
        authServiceProvider.overrideWithValue(fakeApi),
        quicPresenceProvider.overrideWithValue(fakeQuic),
      ],
    );
    addTearDown(container.dispose);

    container.read(authProvider);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final ok = await container.read(authProvider.notifier).login('alice', 'secret');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(ok, isTrue);
    final state = container.read(authProvider);
    expect(state.status, AuthStatus.authenticated);
    expect(state.user?.username, 'alice');
    expect(state.quicStatus, QuicPresenceStatus.connected);
    expect(fakeQuic.startCalls, 1);
    expect(fakeQuic.lastToken, 'tok-123');

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('fensy_auth_token'), 'tok-123');
    expect(prefs.getString('fensy_auth_username'), 'alice');
  });

  test('AuthNotifier signs out cleanly on invalid credentials or QUIC kick', () async {
    SharedPreferences.setMockInitialValues({
      'fensy_auth_token': 'tok-restored',
      'fensy_auth_user_id': 7,
      'fensy_auth_username': 'alice',
      'fensy_auth_display_name': 'Alice',
    });
    final fakeApi = FakeAuthApiClient();
    final fakeQuic = FakeQuicPresenceClient();
    addTearDown(fakeQuic.dispose);

    final container = ProviderContainer(
      overrides: [
        authServiceProvider.overrideWithValue(fakeApi),
        quicPresenceProvider.overrideWithValue(fakeQuic),
      ],
    );
    addTearDown(container.dispose);

    container.read(authProvider);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(container.read(authProvider).status, AuthStatus.authenticated);
    expect(fakeApi.verifyCalls, 1);
    expect(fakeQuic.startCalls, 1);

    // Forced QUIC logout clears session
    fakeQuic.triggerForcedLogout('account disabled by administrator');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final stateAfterKick = container.read(authProvider);
    expect(stateAfterKick.status, AuthStatus.unauthenticated);
    expect(stateAfterKick.noticeMessage, 'account disabled by administrator');

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('fensy_auth_token'), isNull);
  });

  test('AuthNotifier revokes invalidated stored session on restore', () async {
    SharedPreferences.setMockInitialValues({
      'fensy_auth_token': 'tok-expired',
      'fensy_auth_user_id': 7,
      'fensy_auth_username': 'alice',
    });
    final fakeApi = FakeAuthApiClient()
      ..nextVerifyResult = const SessionValidationResult(
        status: SessionValidationStatus.invalid,
        message: 'Session revoked',
      );
    final fakeQuic = FakeQuicPresenceClient();
    addTearDown(fakeQuic.dispose);

    final container = ProviderContainer(
      overrides: [
        authServiceProvider.overrideWithValue(fakeApi),
        quicPresenceProvider.overrideWithValue(fakeQuic),
      ],
    );
    addTearDown(container.dispose);

    container.read(authProvider);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final state = container.read(authProvider);
    expect(state.status, AuthStatus.unauthenticated);
    expect(state.noticeMessage, 'Session revoked');
    expect(fakeQuic.startCalls, 0);
  });

  test('AuthNotifier auto-logs in seamlessly when backend allows network rule', () async {
    SharedPreferences.setMockInitialValues({});
    final fakeApi = FakeAuthApiClient()
      ..nextAutoLoginResult = const AuthLoginResult(
        success: true,
        token: 'tok-auto-99',
        quicAddr: '127.0.0.1:4244',
        user: AuthUser(id: 42, username: 'auto_deadbeef1234', displayName: 'Windows (Host)'),
      );
    final fakeQuic = FakeQuicPresenceClient();
    addTearDown(fakeQuic.dispose);

    final container = ProviderContainer(
      overrides: [
        authServiceProvider.overrideWithValue(fakeApi),
        quicPresenceProvider.overrideWithValue(fakeQuic),
      ],
    );
    addTearDown(container.dispose);

    container.read(authProvider);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final state = container.read(authProvider);
    expect(fakeApi.autoLoginCalls, 1);
    expect(state.status, AuthStatus.authenticated);
    expect(state.user?.username, 'auto_deadbeef1234');
    expect(state.token, 'tok-auto-99');
    expect(fakeQuic.startCalls, 1);
    expect(fakeQuic.lastToken, 'tok-auto-99');
  });
}
