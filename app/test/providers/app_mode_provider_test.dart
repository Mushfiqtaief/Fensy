import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/providers/app_mode_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _moviePluginYaml = '''
id: test.movie
name: Test Movies
version: 1.0.0
category: MOVIE
type: rest-json
base_url: http://movie.example.com
''';

const _liveTvPluginYaml = '''
id: test.livetv
name: Test Live TV
version: 1.0.0
category: LIVETV
type: html-live
base_url: http://tv.example.com
''';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('AppModeNotifier toggles between MOVIE and LIVETV and persists choice', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    expect(container.read(appModeProvider), AppContentMode.movie);
    await container.read(appModeProvider.notifier).setMode(AppContentMode.liveTv);
    expect(container.read(appModeProvider), AppContentMode.liveTv);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(AppModeNotifier.prefKey), 'LIVETV');

    // Fresh notifier restores LIVETV from SharedPreferences
    final container2 = ProviderContainer();
    addTearDown(container2.dispose);
    await container2.read(appModeProvider.notifier).ensureLoaded();
    expect(container2.read(appModeProvider), AppContentMode.liveTv);
  });

  test('modeSourcesProvider and activeSourceProvider isolate MOVIE vs LIVETV plugins', () async {
    final manager = PluginManager.instance;
    manager.registerSource(YamlSourceEngine.fromYamlString(_moviePluginYaml));
    manager.registerSource(YamlSourceEngine.fromYamlString(_liveTvPluginYaml));
    addTearDown(() async {
      await manager.deletePlugin('test.movie');
      await manager.deletePlugin('test.livetv');
    });

    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(enabledPluginIdsProvider.notifier).refresh();
    container.read(primarySourceProvider.notifier).refresh();

    expect(
      container.read(modeSourcesProvider).map((s) => s.manifest.id),
      contains('test.movie'),
    );
    expect(container.read(activeSourceProvider)?.manifest.isMovie, isTrue);

    await container.read(appModeProvider.notifier).setMode(AppContentMode.liveTv);
    expect(
      container.read(modeSourcesProvider).map((s) => s.manifest.id),
      equals(['test.livetv']),
    );
    expect(container.read(activeSourceProvider)?.manifest.id, 'test.livetv');
    expect((AppContentMode.movie as dynamic).shortLabel, 'MOVIE');
    expect((AppContentMode.liveTv as dynamic).shortLabel, 'LIVETV');
  });
}
