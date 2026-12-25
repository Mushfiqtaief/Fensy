import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/widgets/media_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('MediaCard ignores delayed pointer release after unmount',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    var showCard = true;
    late StateSetter outerSetState;

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          builder: (context, child) => ViewScope(
            size: const Size(800, 600),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                outerSetState = setState;
                if (!showCard) return const SizedBox.shrink();
                return SizedBox(
                  width: 160,
                  child: MediaCard(
                    item: const MediaItem(
                      id: 'mc-1',
                      title: 'Pointer Safety Film',
                      type: MediaType.movie,
                    ),
                    onTap: () {},
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final gesture = await tester.startGesture(
      tester.getCenter(find.byType(MediaCard)),
    );
    await tester.pump();

    // Unmount MediaCard while pointer is still pressed, then release pointer.
    outerSetState(() => showCard = false);
    await tester.pump();
    await gesture.up();
    await tester.pump();

    expect(tester.takeException(), isNull);
  });
}
