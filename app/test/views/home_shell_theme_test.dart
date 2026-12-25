import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/sidebar.dart';
import 'package:fensy/ui/surface.dart';
import 'package:fensy/views/home/home_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Desktop HomeShell wraps sidebar in Material with chromeSurface',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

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

    expect(find.byType(NavigationSidebar), findsOneWidget);

    // Verify NavigationSidebar has a parent Material with chromeSurface
    final sidebarElement = tester.element(find.byType(NavigationSidebar));
    final materialAncestor = sidebarElement.findAncestorWidgetOfExactType<Material>();
    expect(materialAncestor, isNotNull);

    final BuildContext context = tester.element(find.byType(HomeShell));
    final expectedChrome = Theme.of(context).colorScheme.chromeSurface;
    expect(materialAncestor!.color, equals(expectedChrome));
  });
}
