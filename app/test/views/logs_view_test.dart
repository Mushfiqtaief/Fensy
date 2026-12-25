import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/application.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/views/logs_view.dart';

void main() {
  testWidgets('LogsView renders without error', (WidgetTester tester) async {
    AppLogger.info('TestTag', 'Test log message 1');
    AppLogger.warn('TestTag', 'Test log message 2');
    AppLogger.error('Mihomo', 'Test log message 3');

    await tester.pumpWidget(
      const ProviderScope(
        child: FensyApp(),
      ),
    );
    await tester.pumpAndSettle();

    // Now push LogsView
    await tester.pumpWidget(
      const ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: LogsView(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  });
}
