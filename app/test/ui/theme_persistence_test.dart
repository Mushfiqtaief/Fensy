import 'package:fensy/providers/theme_providers.dart';
import 'package:fensy/ui/color.dart';
import 'package:fensy/ui/surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('ThemeSettingsState defaults to pureBlack: false and rich gray dark surface', () {
    const defaultState = ThemeSettingsState();
    expect(defaultState.pureBlack, isFalse);
    expect(defaultState.colorStyle, ColorStyle.vivid);

    // When pureBlack is false, dark surface is NOT pitch black (0xFF000000)
    final normalDark = generateCustomScheme(
      brightness: Brightness.dark,
      seedColor: const Color(0xFF007AFF),
      style: ColorStyle.vivid,
      pureBlack: false,
    );
    expect(normalDark.surface, isNot(equals(Colors.black)));
    expect(normalDark.surface.r, greaterThan(0));

    // When pureBlack is true, dark surface IS pitch black (0xFF000000)
    final pureBlackDark = generateCustomScheme(
      brightness: Brightness.dark,
      seedColor: const Color(0xFF007AFF),
      style: ColorStyle.vivid,
      pureBlack: true,
    );
    expect(pureBlackDark.surface, equals(Colors.black));
    // And chromeSurface (sidebar) is darker than normal dark chromeSurface
    expect(
      pureBlackDark.chromeSurface.toARGB32(),
      isNot(equals(normalDark.chromeSurface.toARGB32())),
    );
  });

  test('ThemeSettingsNotifier updates and loads settings', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(pureBlackProvider), isFalse);

    // Update pure black to true
    await container.read(themeSettingsProvider.notifier).setPureBlack(true);
    expect(container.read(pureBlackProvider), isTrue);

    // Update color style to tinted
    await container.read(themeSettingsProvider.notifier).setColorStyle(ColorStyle.tinted);
    expect(container.read(colorStyleProvider), ColorStyle.tinted);
  });
}
