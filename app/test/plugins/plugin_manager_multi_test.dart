import 'dart:io';

import 'package:fensy/core/app_paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/plugin_manager.dart';

const _mockYaml1 = '''
id: source.one
name: Source One
version: 1.0.0
type: rest-json
base_url: http://one.example.com
categories:
  endpoint: /categories
  selector: \$
  mapping:
    id: \$.id
    name: \$.name
catalog:
  endpoint: /catalog
  selector: \$.items
  mapping:
    id: \$.id
    title: \$.title
    type: \$.type
resolve:
  endpoint: /resolve/\$id
  movie:
    link: \$.url
''';

const _mockYaml2 = '''
id: source.two
name: Source Two
version: 1.0.0
type: rest-json
base_url: http://two.example.com
categories:
  endpoint: /categories
  selector: \$
  mapping:
    id: \$.id
    name: \$.name
catalog:
  endpoint: /catalog
  selector: \$.items
  mapping:
    id: \$.id
    title: \$.title
    type: \$.type
resolve:
  endpoint: /resolve/\$id
  movie:
    link: \$.url
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('PluginManager Multi-Source Registry & Providers', () {
    test('auto-enables newly registered plugins by default', () {
      final manager = PluginManager.instance;
      final src1 = YamlSourceEngine.fromYamlString(_mockYaml1);
      final src2 = YamlSourceEngine.fromYamlString(_mockYaml2);

      manager.registerSource(src1);
      manager.registerSource(src2);

      expect(manager.isPluginEnabled('source.one'), isTrue);
      expect(manager.isPluginEnabled('source.two'), isTrue);
      expect(manager.enabledPluginIds, containsAll(['source.one', 'source.two']));
      expect(manager.enabledSources.length, 2);
    });

    test('toggling plugin enabled removes it from enabled set and updates primary if needed', () {
      final manager = PluginManager.instance;
      final src1 = YamlSourceEngine.fromYamlString(_mockYaml1);
      final src2 = YamlSourceEngine.fromYamlString(_mockYaml2);

      manager.registerSource(src1);
      manager.registerSource(src2);
      manager.setPrimarySource('source.one');

      expect(manager.primarySource?.manifest.id, 'source.one');

      // Disable source.one
      manager.setPluginEnabled('source.one', false);
      expect(manager.isPluginEnabled('source.one'), isFalse);
      expect(manager.enabledSources.map((s) => s.manifest.id), equals(['source.two']));

      // Primary automatically falls back to remaining enabled source
      expect(manager.primarySource?.manifest.id, 'source.two');

      // Re-enable source.one
      manager.setPluginEnabled('source.one', true);
      expect(manager.isPluginEnabled('source.one'), isTrue);
      expect(manager.enabledSources.length, 2);
    });

    test('Riverpod providers reactively reflect multi-source changes', () {
      final container = ProviderContainer();
      final manager = PluginManager.instance;
      final src1 = YamlSourceEngine.fromYamlString(_mockYaml1);
      final src2 = YamlSourceEngine.fromYamlString(_mockYaml2);

      manager.registerSource(src1);
      manager.registerSource(src2);

      // Verify initial enabled set
      final enabledIds = container.read(enabledPluginIdsProvider);
      expect(enabledIds, containsAll(['source.one', 'source.two']));

      final enabledSources = container.read(enabledSourcesProvider);
      expect(enabledSources.length, 2);

      // Disable source.two via notifier
      container.read(enabledPluginIdsProvider.notifier).setEnabled('source.two', false);

      final updatedIds = container.read(enabledPluginIdsProvider);
      expect(updatedIds.contains('source.two'), isFalse);
      expect(container.read(enabledSourcesProvider).map((s) => s.manifest.id), ['source.one']);

      container.dispose();
    });

    test('multi-plugin migration enables all installed plugins while preserving legacy primary', () async {
      final tmp = Directory.systemTemp.createTempSync('fensy_pm_mig_');
      AppPaths.setCustomRootDir(tmp.path);
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final pluginsDir = await AppPaths.pluginsDir;
      File(p.join(pluginsDir, 'source.one.yaml')).writeAsStringSync(_mockYaml1);
      File(p.join(pluginsDir, 'source.two.yaml')).writeAsStringSync(_mockYaml2);

      SharedPreferences.setMockInitialValues({
        PluginManager.prefActiveSourceKey: 'source.one',
        PluginManager.prefEnabledSourcesKey: ['source.one'],
      });

      final manager = PluginManager.instance;
      await manager.initialize();

      expect(manager.enabledPluginIds, containsAll(['source.one', 'source.two']));
      expect(manager.primarySource?.manifest.id, 'source.one');
    });
  });
}
