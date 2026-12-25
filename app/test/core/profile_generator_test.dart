import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/profile_generator.dart';
import 'package:yaml/yaml.dart';

void main() {
  group('ProfileGenerator', () {
    test('generateConfigYaml creates valid Clash configuration', () {
      final yaml = ProfileGenerator.generateConfigYaml(
        mixedPort: 30609,
        controllerPort: 9090,
      );

      expect(yaml, contains('mixed-port: 30609'));
      expect(yaml, contains('external-controller: 127.0.0.1:9090'));
      expect(yaml, contains('mode: rule'));
      expect(yaml, contains('DIRECT_DEFAULT'));
      expect(yaml, contains('MATCH,DIRECT_DEFAULT'));
    });

    test('generateConfigYaml injects custom proxy nodes when provided', () {
      const customProxies = '''
proxies:
  - name: "TEST_NODE"
    type: socks5
    server: 127.0.0.1
    port: 1080
rules:
  - MATCH,TEST_NODE
''';
      final yaml = ProfileGenerator.generateConfigYaml(
        mixedPort: 30609,
        controllerPort: 9090,
        proxyNodesYaml: customProxies,
      );

      expect(yaml, contains('TEST_NODE'));
      expect(yaml, contains('port: 1080'));
    });

    test('automated proxy groups gain url + interval: 300 health check, select groups are skipped', () {
      const customProxies = '''
proxies:
  - name: "A"
    type: socks5
    server: 127.0.0.1
    port: 1080
  - name: "B"
    type: socks5
    server: 127.0.0.2
    port: 1080
proxy-groups:
  - name: LB Group
    type: load-balance
    strategy: round-robin
    url: http://cp.cloudflare.com/generate_204
    proxies:
      - A
      - B
  - name: Select Group
    type: select
    proxies:
      - A
rules:
  - MATCH,LB Group
''';
      final yaml = ProfileGenerator.generateConfigYaml(
        mixedPort: 30609,
        controllerPort: 9090,
        proxyNodesYaml: customProxies,
      );

      final groupsSection =
          yaml.substring(yaml.indexOf('proxy-groups:'), yaml.indexOf('rules:'));
      // Only LB Group carries the forced interval (select is skipped).
      expect('interval: 300'.allMatches(groupsSection).length, 1);
      // Only automated groups carry a probe url.
      expect(RegExp(r'^\s*url:', multiLine: true).allMatches(groupsSection).length, 1);
      expect(groupsSection, contains('generate_204'));
      // Existing interval overrides are forced to 300.
      expect(RegExp(r'interval: (?!300\b)\d+').hasMatch(groupsSection), isFalse);
    });

    test('proxies section itself is never modified by health-check injection',
        () {
      const customProxies = '''
proxies:
  - name: "A"
    type: socks5
    server: 127.0.0.1
    port: 1080
rules:
  - MATCH,A
''';
      final yaml = ProfileGenerator.generateConfigYaml(
        mixedPort: 30609,
        controllerPort: 9090,
        proxyNodesYaml: customProxies,
      );

      final proxiesSection = yaml.substring(
          yaml.indexOf('proxies:'), yaml.indexOf('rules:'));
      expect(proxiesSection.contains('interval:'), isFalse);
      expect(proxiesSection.contains('url:'), isFalse);
    });

    test('real-world shape: url after type, nested lists - no duplicate keys',
        () {
      // Mirrors tools/indexer/config.yaml: url comes AFTER type, and hidden
      // groups have icon/hidden fields interleaved. A naive injector inserts
      // a second `url` here, which is a fatal mihomo parse error
      // ("mapping key \"url\" already defined").
      const customProxies = '''
proxies:
  - name: "Node - A"
    type: socks5
    server: 127.0.0.1
    port: 1080
  - name: "Node - B"
    type: socks5
    server: 127.0.0.2
    port: 1080
proxy-groups:
  - name: Experiment Cats
    icon: https://example.com/favicon.png
    type: select
    url: http://1.1.1.1
    proxies:
      - FULL BDIX
  - name: FULL BDIX
    type: load-balance
    hidden: true
    strategy: round-robin
    url: http://1.1.1.1
    proxies:
      - Node - A
      - Node - B
rules:
  - MATCH,DIRECT
''';
      final yaml = ProfileGenerator.generateConfigYaml(
        mixedPort: 30609,
        controllerPort: 9090,
        proxyNodesYaml: customProxies,
      );

      final groupsSection =
          yaml.substring(yaml.indexOf('proxy-groups:'), yaml.indexOf('rules:'));
      expect('url:'.allMatches(groupsSection).length, 2,
          reason: 'exactly one url per group, never two');
      expect('interval:'.allMatches(groupsSection).length, 2,
          reason: 'exactly one forced interval per group');

      // Parse the result and assert no duplicate keys inside any group.
      final doc = loadYaml(yaml) as Map;
      final groups = doc['proxy-groups'] as List;
      expect(groups.length, 2);
      for (final g in groups) {
        final keys = (g as Map).keys.toList();
        expect(keys.where((k) => k == 'url').length, 1,
            reason: 'duplicate url key crashes mihomo');
        expect(keys.where((k) => k == 'interval').length, 1);
        expect(g['interval'], 300);
      }
    });
  });
}
