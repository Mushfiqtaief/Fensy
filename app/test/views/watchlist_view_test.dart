import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';
import 'package:fensy/views/library/watchlist_view.dart';
import 'package:fensy/widgets/media_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WatchlistView', () {
    testWidgets('renders empty state when favorites is empty', (tester) async {
      final container = ProviderContainer(
        overrides: [
          favoritesProvider.overrideWith((ref) => FavoritesNotifier()..state = []),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: WatchlistView(),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('No Favourites'), findsOneWidget);
      expect(find.byType(MediaCard), findsNothing);
    });

    testWidgets('renders MediaCards with ValueKey matching item ID', (tester) async {
      const item1 = MediaItem(
        id: 'fav_1',
        title: 'Inception',
        type: MediaType.movie,
      );
      const item2 = MediaItem(
        id: 'fav_2',
        title: 'Interstellar',
        type: MediaType.movie,
      );

      final container = ProviderContainer(
        overrides: [
          favoritesProvider.overrideWith(
            (ref) => FavoritesNotifier()..state = [item1, item2],
          ),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: WatchlistView(),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(MediaCard), findsNWidgets(2));
      expect(find.byKey(const ValueKey('fav_1')), findsOneWidget);
      expect(find.byKey(const ValueKey('fav_2')), findsOneWidget);
    });
  });
}
