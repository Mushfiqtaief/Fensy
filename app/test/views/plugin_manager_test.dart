import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/l10n/l10n.dart';
import 'package:fensy/l10n_six/ui_localizations_bridge.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/plugin_manager.dart';
import 'package:fensy/ui/measure.dart';
import 'package:fensy/ui/view_scope.dart';
import 'package:fensy/views/plugins/plugin_manager_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('PluginManagerView renders redesigned header, sync banner, and plugin actions',
      (WidgetTester tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    const testYaml = '''
id: test.provider
name: Test Provider
version: 1.0.0
base_url: http://test.bdix.local
database:
  enabled: true
  url: https://github.com/test/catalog.db.zst
  checksum_url: https://github.com/test/catalog.db.sha256
  filename: test.db
''';

    final source = YamlSourceEngine.fromYamlString(testYaml);
    container.read(pluginManagerProvider).registerSource(source);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => ViewScope(
            size: const Size(1280, 800),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const PluginManagerView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Header and minimal plugin row: name + active tick badge only.
    expect(find.text('Plugins'), findsOneWidget);
    expect(find.text('Test Provider'), findsOneWidget);
    expect(find.byTooltip('Sync from Server'), findsOneWidget);
    expect(find.byTooltip('Plugin Options'), findsOneWidget);

    // 2. Server-managed plugins: no import/edit/delete controls anywhere.
    expect(find.byTooltip('Import Plugin'), findsNothing);
    expect(find.text('Edit YAML'), findsNothing);
    expect(find.text('Offline Database Available'), findsNothing);
    expect(find.text('Sync DB'), findsNothing);

    await tester.tap(find.byTooltip('Plugin Options'));
    await tester.pumpAndSettle();
    expect(find.text('Sync Database'), findsOneWidget);
    expect(find.text('Edit'), findsNothing);
    expect(find.text('Delete'), findsNothing);
  });

  test('PluginManager activates first imported plugin and deletes custom database.filename on delete',
      () async {
    final tmp = Directory.systemTemp.createTempSync('fensy_pm_test');
    AppPaths.setCustomRootDir(tmp.path);
    addTearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final manager = PluginManager.instance;
    for (final s in List.of(manager.sources)) {
      await manager.deletePlugin(s.manifest.id);
    }

    const customYaml = '''
id: custom.source
name: Custom Source
version: 1.0.0
base_url: http://custom.local
database:
  enabled: true
  url: https://github.com/test/custom.db.gz
  checksum_url: https://github.com/test/custom.db.gz.sha256
  filename: custom_source.db
''';

    final imported = await manager.importPluginFromYamlString(customYaml);
    expect(manager.activeSource?.manifest.id, equals('custom.source'));
    expect(manager.getSource('custom.source'), same(imported));
    expect(manager.getSource(null), isNull);

    final dbDir = await AppPaths.databasesDir;
    final customDbFile = File(p.join(dbDir, 'custom_source.db'));
    customDbFile.createSync(recursive: true);
    customDbFile.writeAsStringSync('dummy-db');
    expect(customDbFile.existsSync(), isTrue);

    await manager.deletePlugin('custom.source');
    expect(manager.getSource('custom.source'), isNull);
    expect(customDbFile.existsSync(), isFalse);
  });

  testWidgets(
      'single MOVIE and single LIVETV plugin are each primary in their section and BD Live TV hides Set as Primary',
      (WidgetTester tester) async {
    final manager = PluginManager.instance;
    for (final s in List.of(manager.sources)) {
      await manager.deletePlugin(s.manifest.id);
    }

    const movieYaml = '''
id: movie.circleftp
name: Circle FTP
version: 1.0.0
category: MOVIE
base_url: http://movie.local
''';
    const liveYaml = '''
id: livetv.bd
name: BD Live TV
version: 1.0.0
category: LIVETV
type: html-live
base_url: http://livetv.local
''';
    const liveYaml2 = '''
id: livetv.alt
name: Alt Live TV
version: 1.0.0
category: LIVETV
type: html-live
base_url: http://livetv2.local
''';

    manager.registerSource(YamlSourceEngine.fromYamlString(movieYaml));
    manager.registerSource(YamlSourceEngine.fromYamlString(liveYaml));
    addTearDown(() async {
      await manager.deletePlugin('movie.circleftp');
      await manager.deletePlugin('livetv.bd');
      await manager.deletePlugin('livetv.alt');
    });

    expect(manager.isPrimaryInCategory('movie.circleftp'), isTrue);
    expect(manager.isPrimaryInCategory('livetv.bd'), isTrue);

    final container = ProviderContainer();
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: const [
            AppLocalizations.delegate,
            AppUiLocalizations.delegate,
            DefaultMaterialLocalizations.delegate,
            DefaultWidgetsLocalizations.delegate,
          ],
          builder: (context, child) => ViewScope(
            size: const Size(1280, 800),
            isMobile: false,
            child: MeasureScope(
              measure: Measure.of(context, 1.0),
              child: child!,
            ),
          ),
          home: const PluginManagerView(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Both single-category plugins are primary, and with no offline DB neither shows a dead options menu.
    expect(find.text('Circle FTP'), findsOneWidget);
    expect(find.text('BD Live TV'), findsOneWidget);
    expect(find.byTooltip('Plugin Options'), findsNothing);
    expect(find.text('Set as Primary'), findsNothing);

    // Adding a second LIVETV plugin shows Set as Primary ONLY for the non-primary LIVETV plugin.
    manager.registerSource(YamlSourceEngine.fromYamlString(liveYaml2));
    container.read(enabledPluginIdsProvider.notifier).refresh();
    container.read(primarySourceProvider.notifier).refresh();
    await tester.pumpAndSettle();

    expect(find.byTooltip('Plugin Options'), findsOneWidget);
    await tester.tap(find.byTooltip('Plugin Options'));
    await tester.pumpAndSettle();
    expect(find.text('Set as Primary'), findsOneWidget);

    await tester.tap(find.text('Set as Primary'));
    await tester.pumpAndSettle();

    // Switching LIVETV primary leaves MOVIE primary untouched.
    expect(manager.isPrimaryInCategory('movie.circleftp'), isTrue);
    expect(manager.isPrimaryInCategory('livetv.alt'), isTrue);
    expect(manager.isPrimaryInCategory('livetv.bd'), isFalse);
  });
}
