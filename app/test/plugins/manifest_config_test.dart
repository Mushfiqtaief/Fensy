import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/plugins/engine/bdix_rewriter.dart';
import 'package:fensy/plugins/models/source_manifest.dart';
import 'package:yaml/yaml.dart';

void main() {
  group('SourceManifest config parsing', () {
    test('parses legacy YAML with optional blocks absent', () {
      const yaml = '''
id: legacy.source
name: Legacy Source
version: 2.1.0
type: rest-json
base_url: https://legacy.example.com
headers:
  X-Token: abc123
''';
      final manifest =
          SourceManifest.fromYaml(loadYaml(yaml) as YamlMap);

      expect(manifest.id, 'legacy.source', reason: 'legacy id parsed');
      expect(manifest.name, 'Legacy Source', reason: 'legacy name parsed');
      expect(manifest.version, '2.1.0', reason: 'legacy version parsed');
      expect(manifest.type, 'rest-json', reason: 'legacy type parsed');
      expect(manifest.baseUrl, 'https://legacy.example.com',
          reason: 'legacy base_url parsed');
      expect(manifest.headers['X-Token'], 'abc123',
          reason: 'legacy headers parsed');
      expect(manifest.database, isNull, reason: 'database absent -> null');
    });

    test('keeps existing database block parsing intact', () {
      const yaml = '''
id: db.source
name: DB Source
version: 1.0.0
type: rest-json
base_url: https://db.example.com
database:
  enabled: true
  url: https://github.com/test/catalog.db.zst
  checksum_url: https://github.com/test/catalog.db.sha256
  filename: catalog.db
  sync_interval_hours: 12
''';
      final manifest =
          SourceManifest.fromYaml(loadYaml(yaml) as YamlMap);

      final db = manifest.database;
      expect(db, isNotNull, reason: 'database populated');
      expect(db!.enabled, isTrue, reason: 'database enabled true');
      expect(db.url, 'https://github.com/test/catalog.db.zst',
          reason: 'database url parsed');
      expect(db.checksumUrl, 'https://github.com/test/catalog.db.sha256',
          reason: 'database checksum_url parsed');
      expect(db.filename, 'catalog.db', reason: 'database filename parsed');
      expect(db.syncIntervalHours, 12, reason: 'sync_interval_hours parsed');
    });

    test('defaults database.filename to <id>.db when omitted', () {
      final manifest = SourceManifest.fromYaml({
        'id': 'global.source',
        'name': 'Global Source',
        'base_url': 'https://source.example.com',
        'database': {
          'enabled': true,
          'url': 'https://example.com/db.zst',
          'checksum_url': 'https://example.com/db.sha256',
        },
      });

      expect(manifest.database, isNotNull);
      expect(manifest.database!.filename, 'global.source.db');
    });

    test('BdixRewriter preserves implicit ports and explicit source/target ports', () {
      expect(
        BdixRewriter.rewriteUrl(
          'http://index2.circleftp.net/a.mp4',
          {'index2.circleftp.net': '15.1.4.5'},
        ),
        'http://15.1.4.5/a.mp4',
      );
      expect(
        BdixRewriter.rewriteUrl(
          'http://index2.circleftp.net:8080/a.mp4',
          {'index2.circleftp.net': '15.1.4.5'},
        ),
        'http://15.1.4.5:8080/a.mp4',
      );
      expect(
        BdixRewriter.rewriteUrl(
          'http://index2.circleftp.net/a.mp4',
          {'index2.circleftp.net': '15.1.4.5:9000'},
        ),
        'http://15.1.4.5:9000/a.mp4',
      );
    });
  });
}
