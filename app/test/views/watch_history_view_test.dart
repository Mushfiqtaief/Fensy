import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/views/settings/watch_history_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget createSubject(ProviderContainer container) {
    return UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
        home: WatchHistoryView(),
      ),
    );
  }

  testWidgets('WatchHistoryView renders empty state when no history exists', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(createSubject(container));
    await tester.pumpAndSettle();

    expect(find.text('No Watch History'), findsOneWidget);
  });

  testWidgets('WatchHistoryView renders grouped items and filters via search', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final notifier = container.read(watchHistoryProvider.notifier);

    await notifier.updateProgress(
      id: 'movie-1',
      title: 'Inception',
      streamUrl: 'http://example.com/1.mkv',
      position: const Duration(minutes: 30),
      duration: const Duration(minutes: 120),
    );

    await notifier.updateProgress(
      id: 'show-1',
      mediaId: 'show-1',
      title: 'Breaking Bad',
      streamUrl: 'http://example.com/s1e1.mkv',
      position: const Duration(minutes: 25),
      duration: const Duration(minutes: 50),
      seasonNum: 1,
      episodeNum: 1,
      episodeTitle: 'Pilot',
    );

    await tester.pumpWidget(createSubject(container));
    await tester.pumpAndSettle();

    expect(find.text('Inception'), findsOneWidget);
    expect(find.text('Breaking Bad'), findsOneWidget);
    expect(find.text('Today'), findsOneWidget);

    // Tap search icon action
    final searchIcon = find.byTooltip('Search History');
    expect(searchIcon, findsOneWidget);
    await tester.tap(searchIcon);
    await tester.pumpAndSettle();

    // Type query "Breaking"
    final searchInput = find.byType(TextField);
    expect(searchInput, findsOneWidget);
    await tester.enterText(searchInput, 'Breaking');
    await tester.pumpAndSettle();

    expect(find.text('Breaking Bad'), findsOneWidget);
    expect(find.text('Inception'), findsNothing);

    // Delete item via remove button
    final removeBtn = find.byTooltip('Remove from history');
    expect(removeBtn, findsOneWidget);
    await tester.tap(removeBtn);
    await tester.pumpAndSettle();

    expect(container.read(watchHistoryProvider).length, equals(1));
  });
}
