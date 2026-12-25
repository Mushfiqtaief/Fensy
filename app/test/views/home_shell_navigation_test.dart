import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/providers/providers.dart';
import 'package:fensy/ui/fixed_navigation_bar.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/navigation_dock.dart';
import 'package:fensy/ui/sidebar.dart';
import 'package:fensy/views/home/home_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('HomeShell destinationsProvider contains exactly 4 tabs', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final destinations = container.read(destinationsProvider);
    expect(destinations.length, equals(4));

    final labels = destinations.map((d) => d.label).toList();
    expect(labels, equals(['Home', 'Downloads', 'Favourites', 'Settings']));
  });

  testWidgets('HomeShell renders 4 tabs in sidebar on desktop',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const HomeShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.descendant(of: find.byType(NavigationSidebar), matching: find.text('Home')), findsOneWidget);
    expect(find.descendant(of: find.byType(NavigationSidebar), matching: find.text('Downloads')), findsOneWidget);
    expect(find.descendant(of: find.byType(NavigationSidebar), matching: find.text('Favourites')), findsOneWidget);
    expect(find.descendant(of: find.byType(NavigationSidebar), matching: find.text('Settings')), findsOneWidget);
  });

  testWidgets('HomeShell renders NavigationDock when floatingNavigationBar is true on mobile',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(400, 800);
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
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const HomeShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(NavigationDock), findsOneWidget);
    expect(find.byType(FixedNavigationBar), findsNothing);
  });

  testWidgets('HomeShell renders FixedNavigationBar when floatingNavigationBar is false on mobile',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await container.read(appSettingProvider.notifier).update(
          (s) => s.copyWith(floatingNavigationBar: false),
        );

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
          builder: (context, child) => MeasureScope(
            measure: Measure.of(context, 1.0),
            child: child!,
          ),
          home: const HomeShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(FixedNavigationBar), findsOneWidget);
    expect(find.byType(NavigationDock), findsNothing);
  });
}
