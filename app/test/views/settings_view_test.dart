import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/providers/app_mode_provider.dart';
import 'package:fensy/providers/developer_mode_provider.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/settings/settings_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('SettingsView hides Source Plugins and FenzyCore Manager until Developer Mode is active',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => ViewScope(
            size: const Size(1280, 800),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const SettingsView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Theme tile is present
    expect(find.text('Theme'), findsOneWidget);
    expect(find.text('Preferences'), findsOneWidget);
    expect(find.text('Mode'), findsOneWidget);
    expect(find.text('MOVIE'), findsOneWidget);
    expect(find.text('LIVETV'), findsOneWidget);

    await tester.tap(find.text('LIVETV'));
    await tester.pumpAndSettle();
    expect(container.read(appModeProvider), AppContentMode.liveTv);

    await tester.tap(find.text('MOVIE'));
    await tester.pumpAndSettle();
    expect(container.read(appModeProvider), AppContentMode.movie);

    // Plugins, Core, and Logs are hidden from standard users
    expect(find.text('Plugins'), findsNothing);
    expect(find.text('Core'), findsNothing);
    expect(find.text('Logs'), findsNothing);

    // Enable Developer Mode and confirm all appear under Developer
    await container.read(developerModeProvider.notifier).setEnabled(true);
    await tester.pumpAndSettle();
    expect(find.text('Plugins'), findsOneWidget);
    expect(find.text('Core'), findsOneWidget);
    expect(find.text('Logs'), findsOneWidget);

    // Manual proxy nodes and groups is removed
    expect(find.text('Proxy Nodes & Groups'), findsNothing);

    // Direct inline appearance and proxy controls are removed
    expect(find.text('Accent Color'), findsNothing);
    expect(find.text('Pure Black Dark Mode'), findsNothing);
    expect(find.text('FenzyCoreService Status'), findsNothing);
  });
}
