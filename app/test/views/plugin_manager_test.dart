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
}
