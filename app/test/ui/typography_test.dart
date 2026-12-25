import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/ui/typography.dart';
import 'package:fensy/ui/text_style.dart';
import 'package:fensy/ui/icons/app_glyphs.dart';

void main() {
  group('Typography & Glyphs', () {
    testWidgets('AppTextStyle scale produces expected font sizes', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light().withAppTypography,
          home: Builder(
            builder: (context) {
              final display = AppTextStyle.display.of(context);
              final headline = AppTextStyle.headline.of(context);
              final caption = AppTextStyle.caption2.of(context);

              expect(display.fontSize, 40);
              expect(headline.fontSize, 17);
              expect(caption.fontSize, 11);
              return Container();
            },
          ),
        ),
      );
    });

    test('FontFamily has expected values', () {
      expect(FontFamily.jetBrainsMono.value, 'JetBrainsMono');
      expect(FontFamily.twEmoji.value, 'Twemoji');
    });

    test('AppGlyphs icons exist and are non-empty', () {
      expect(AppGlyphs.dashboard, isNotNull);
      expect(AppGlyphs.proxies, isNotNull);
      expect(AppGlyphs.profiles, isNotNull);
    });
  });
}
