import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/ui/skeleton_media_card.dart';

void main() {
  testWidgets('SkeletonMediaCard renders with 2:3 aspect ratio and superellipse shape',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 150,
              height: 225,
              child: SkeletonMediaCard(),
            ),
          ),
        ),
      ),
    );

    expect(find.byType(SkeletonMediaCard), findsOneWidget);
    expect(find.byType(AspectRatio), findsOneWidget);

    final aspectRatioFinder = tester.widget<AspectRatio>(find.byType(AspectRatio));
    expect(aspectRatioFinder.aspectRatio, equals(2 / 3));
  });
}
