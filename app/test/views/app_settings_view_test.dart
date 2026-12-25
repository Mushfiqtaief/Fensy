import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/views/settings/app_settings_view.dart';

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
        home: AppSettingsView(),
      ),
    );
  }

  testWidgets('AppSettingsView renders sections and controls without noisy text', (tester) async {
    await tester.pumpWidget(createTestApp());
    await tester.pumpAndSettle();

    expect(find.text('Preferences'), findsOneWidget);
    expect(find.text('Storage & Favourites'), findsNothing);
    expect(find.text('Export Favourites'), findsOneWidget);
    expect(find.text('Import Favourites'), findsOneWidget);
    expect(find.text('Clear Cache'), findsOneWidget);
    expect(find.text('Navigation Dock'), findsNothing);
  });
}
