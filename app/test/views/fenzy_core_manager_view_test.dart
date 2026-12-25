import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/views/settings/fenzy_core_manager_view.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget createTestApp() {
    return const ProviderScope(
      child: MaterialApp(
        localizationsDelegates: [
          AppLocalizations.delegate,
          AppUiLocalizations.delegate,
          DefaultMaterialLocalizations.delegate,
          DefaultWidgetsLocalizations.delegate,
        ],
        home: FenzyCoreManagerView(),
      ),
    );
  }

  testWidgets('FenzyCoreManagerView renders always-on status, security isolation, and rules info',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(createTestApp());
    await tester.pumpAndSettle();

    expect(find.text('Core'), findsOneWidget);
    expect(find.text('Concord Core'), findsOneWidget);
    // Manual controls removed: the core is supervised automatically.
    expect(find.text('Restart'), findsNothing);
    expect(find.text('Stop Core'), findsNothing);
    expect(find.text('Start Core'), findsNothing);
    expect(find.text('Test Latency'), findsNothing);
    // Hardened isolation: raw proxy ports are no longer exposed/copyable.
    expect(find.text('Mixed Proxy Port'), findsNothing);
    expect(find.text('REST Controller Port'), findsNothing);
    expect(find.text('Security'), findsOneWidget);
    expect(find.text('Loopback Proxy'), findsOneWidget);
    expect(find.text('External Access'), findsOneWidget);
    expect(find.text('Configuration'), findsOneWidget);
    expect(find.text('Routing'), findsOneWidget);
    expect(find.text('Profile'), findsOneWidget);
    expect(find.text('Edit Clash YAML Configuration'), findsNothing);
  });
}
