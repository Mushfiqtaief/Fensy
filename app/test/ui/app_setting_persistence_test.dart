import 'package:fensy/enum/enum.dart';
import 'package:fensy/providers/providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('AppSettingState defaults to floatingNavigationBar: true', () {
    const defaultState = AppSettingState();
    expect(defaultState.floatingNavigationBar, isTrue);
    expect(defaultState.tabAnimation, TabAnimation.fade);
  });

  test('AppSettingNotifier updates and persists floatingNavigationBar', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(
      container.read(appSettingProvider).floatingNavigationBar,
      isTrue,
    );

    // Switch to fixed bar (floatingNavigationBar = false)
    await container.read(appSettingProvider.notifier).update(
          (s) => s.copyWith(floatingNavigationBar: false),
        );

    expect(
      container.read(appSettingProvider).floatingNavigationBar,
      isFalse,
    );

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('setting_floating_nav_bar'), isFalse);
  });

  test('AppSettingNotifier restores settings from SharedPreferences', () async {
    SharedPreferences.setMockInitialValues({
      'setting_floating_nav_bar': false,
      'setting_tab_animation': 'slide',
    });

    final notifier = AppSettingNotifier();
    addTearDown(notifier.dispose);

    // Wait a tick for async _loadFromPrefs to resolve
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(notifier.state.floatingNavigationBar, isFalse);
    expect(notifier.state.tabAnimation, TabAnimation.slide);
  });
}
