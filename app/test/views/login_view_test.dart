import 'package:fensy/providers/auth_provider.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/views/auth/login_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../auth/auth_provider_test.dart';

void main() {
  testWidgets('LoginView renders admin-provisioned sign-in UI with no signup',
      (WidgetTester tester) async {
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

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const LoginView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sign in to Fensy'), findsOneWidget);
    expect(find.byKey(const ValueKey('login-username-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('login-password-field')), findsOneWidget);
    expect(find.byKey(const ValueKey('login-submit-button')), findsOneWidget);
    expect(
      find.text('Admin-issued accounts only'),
      findsOneWidget,
    );

    // Strictly no self-service signup/registration affordance in app
    expect(find.textContaining('Sign Up'), findsNothing);
    expect(find.textContaining('Register'), findsNothing);
    expect(find.textContaining('Create Account'), findsNothing);

    // Empty submit shows inline validation error
    await tester.tap(find.byKey(const ValueKey('login-submit-button')));
    await tester.pumpAndSettle();
    expect(
      find.text('Please enter both username and password.'),
      findsOneWidget,
    );
    expect(fakeApi.loginCalls, 0);

    // Entering credentials and tapping Sign In logs in via AuthService
    await tester.enterText(
      find.byKey(const ValueKey('login-username-field')),
      'alice',
    );
    await tester.enterText(
      find.byKey(const ValueKey('login-password-field')),
      'Pass1234',
    );
    await tester.tap(find.byKey(const ValueKey('login-submit-button')));
    await tester.pumpAndSettle();

    expect(fakeApi.loginCalls, 1);
    expect(container.read(authProvider).status, AuthStatus.authenticated);
  });
}
