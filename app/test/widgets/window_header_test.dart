import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/widgets/window_header.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('WindowHeader renders pin, min, max, and close buttons',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: [
          AppLocalizations.delegate,
          DefaultMaterialLocalizations.delegate,
          DefaultWidgetsLocalizations.delegate,
        ],
        home: Scaffold(
          body: WindowHeaderContainer(
            child: SizedBox(height: 200, width: 400),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(WindowHeader), findsOneWidget);
    expect(find.byType(IconButton), findsNWidgets(4));
  });
}
