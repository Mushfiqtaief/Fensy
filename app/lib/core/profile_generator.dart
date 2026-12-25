import 'dart:io';
import 'dart:math';

import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:yaml/yaml.dart';

abstract final class ProfileGenerator {
  static const String prefCustomYamlKey = 'fensy_mihomo_custom_yaml';
  static const String prefMixedPortKey = 'fensy_mihomo_mixed_port';
  static const String prefControllerPortKey = 'fensy_mihomo_controller_port';
  static const String prefRemoteMihomoShaKey = 'fensy_remote_mihomo_sha256';
  static const String prefRemoteMihomoVersionKey = 'fensy_remote_mihomo_version';

  static int cachedRemoteMihomoVersion = 0;
  static String cachedRemoteMihomoSha = '';
  static String _cachedSecret = '';
  static String get secretToken => _cachedSecret;

  static void setSecretToken(String token) {
    _cachedSecret = token;
  }

  /// Generates a cryptographically random hex token for per-launch proxy/controller auth.
  static String generateRandomToken({int bytes = 24}) {
    final rng = Random.secure();
    return List<int>.generate(bytes, (_) => rng.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  static Future<String> getOrCreateSecretToken() async {
    if (_cachedSecret.isNotEmpty) return _cachedSecret;
    _cachedSecret = generateRandomToken(bytes: 24);
    return _cachedSecret;
  }

  static int extractMixedPort(String yamlContent, [int fallback = 30609]) {
    final match = RegExp(r'^\s*mixed-port:\s*(\d+)', multiLine: true)
        .firstMatch(yamlContent);
    if (match != null) {
      return int.tryParse(match.group(1)!) ?? fallback;
    }
    final portMatch = RegExp(r'^\s*port:\s*(\d+)', multiLine: true)
        .firstMatch(yamlContent);
    if (portMatch != null) {
      return int.tryParse(portMatch.group(1)!) ?? fallback;
    }
    return fallback;
  }

  static int extractControllerPort(String yamlContent, [int fallback = 9090]) {
    final match =
        RegExp(r'^\s*external-controller:\s*.*?:(\d+)', multiLine: true)
            .firstMatch(yamlContent);
    if (match != null) {
      return int.tryParse(match.group(1)!) ?? fallback;
    }
    return fallback;
  }

  /// Strips top-level scalar or block keys from column 0 so remote YAML cannot
  /// weaken FensyCore loopback isolation or proxy authentication.
  static String _stripTopLevelKeys(String yamlContent, Set<String> keys) {
    final normalized = yamlContent.replaceAll('\r\n', '\n');
    final lines = normalized.split('\n');
    final out = <String>[];
    var skippingBlock = false;

    for (final line in lines) {
      if (skippingBlock) {
        final isTopLevel = line.isNotEmpty &&
            !line.startsWith(' ') &&
            !line.startsWith('\t') &&
            !line.startsWith('-');
        if (!isTopLevel) {
          continue;
        }
        skippingBlock = false;
      }

      final m = RegExp(r'^([A-Za-z0-9_-]+)\s*:(.*)').firstMatch(line);
      if (m != null && keys.contains(m.group(1))) {
        skippingBlock = true;
        continue;
      }
      out.add(line);
    }

    return out.join('\n').trim();
  }

  static String _buildHardenedHeader({
    required int mixedPort,
    required int controllerPort,
    required String controllerSecret,
    String? proxyUsername,
    String? proxyPassword,
  }) {
    final buf = StringBuffer();
    buf.writeln('mixed-port: $mixedPort');
    buf.writeln('allow-lan: false');
    buf.writeln('bind-address: "127.0.0.1"');
    final hasProxyAuth =
        (proxyUsername?.isNotEmpty ?? false) && (proxyPassword?.isNotEmpty ?? false);
    if (hasProxyAuth) {
      buf.writeln('authentication:');
      buf.writeln('  - "$proxyUsername:$proxyPassword"');
      buf.writeln('skip-auth-prefixes: []');
    }
    buf.writeln('external-controller: 127.0.0.1:$controllerPort');
    buf.writeln('secret: "$controllerSecret"');
    return buf.toString();
  }

  static String generateConfigYaml({
    int mixedPort = 30609,
    int controllerPort = 9090,
    String? proxyNodesYaml,
    String? secret,
    String? proxyUsername,
    String? proxyPassword,
  }) {
    final effectiveSecret =
        (secret != null && secret.isNotEmpty) ? secret : _cachedSecret;
    if (proxyNodesYaml != null && proxyNodesYaml.trim().isNotEmpty) {
      try {
        final parsed = loadYaml(proxyNodesYaml);
        if (parsed is! Map) {
          throw const FormatException('Root must be key-value mapping');
        }
      } catch (e) {
        AppLogger.warn(
          'ProfileGenerator',
          'Custom YAML is invalid ($e). Falling back to safe default direct profile.',
        );
        return _defaultDirectConfigWithAuth(
          mixedPort,
          controllerPort,
          secret: effectiveSecret,
          proxyUsername: proxyUsername,
          proxyPassword: proxyPassword,
        );
      }

      final stripped = _stripTopLevelKeys(proxyNodesYaml, const {
        'port',
        'socks-port',
        'redir-port',
        'tproxy-port',
        'mixed-port',
        'allow-lan',
        'bind-address',
        'authentication',
        'skip-auth-prefixes',
        'external-controller',
        'secret',
        'external-controller-cors',
      });

      final header = _buildHardenedHeader(
        mixedPort: mixedPort,
        controllerPort: controllerPort,
        controllerSecret: effectiveSecret,
        proxyUsername: proxyUsername,
        proxyPassword: proxyPassword,
      );

      var content = stripped.isEmpty ? header : '$header\n$stripped';
      content = _injectHealthChecks(content);
      return content;
    }

    return _defaultDirectConfigWithAuth(
      mixedPort,
      controllerPort,
      secret: effectiveSecret,
      proxyUsername: proxyUsername,
      proxyPassword: proxyPassword,
    );
  }

  static String _injectHealthChecks(String yamlContent) {
    final lines = yamlContent.split('\n');
    final out = <String>[];

    var i = 0;
    while (i < lines.length) {
      final line = lines[i];
      if (line.trim() == 'proxy-groups:') {
        out.add(line);
        i++;
        final block = <String>[];
        while (i < lines.length &&
            (lines[i].startsWith(' ') ||
                lines[i].startsWith('-') ||
                lines[i].trim().isEmpty)) {
          block.add(lines[i]);
          i++;
        }
        out.addAll(_injectGroupBlockHealthChecks(block));
        continue;
      }
      out.add(line);
      i++;
    }
    return out.join('\n');
  }

  static List<String> _injectGroupBlockHealthChecks(List<String> block) {
    final out = <String>[];
    var idx = 0;
    while (idx < block.length) {
      if (!RegExp(r'^\s*- name:').hasMatch(block[idx])) {
        out.add(block[idx]);
        idx++;
        continue;
      }
      if (idx + 1 > block.length) break;

      final group = <String>[block[idx]];
      idx++;
      while (idx < block.length && !RegExp(r'^\s*- name:').hasMatch(block[idx])) {
        group.add(block[idx]);
        idx++;
      }

      var hasUrl = false;
      var isSelectGroup = false;
      for (final l in group) {
        if (l.trim().startsWith('url:')) hasUrl = true;
        if (RegExp(r'^\s*type:\s*select\b').hasMatch(l)) isSelectGroup = true;
      }

      final groupIndent = RegExp(r'^\s*').firstMatch(group.first)!.group(0)!;
      final childIndent = '$groupIndent  ';
      out.add(group.first);
      var scalarEnd = out.length;
      for (var gi = 1; gi < group.length; gi++) {
        final t = group[gi].trim();
        if (t.startsWith('interval:')) continue;
        if (!t.startsWith('-') && !t.startsWith('proxies:')) {
          scalarEnd = out.length + 1;
        }
        out.add(group[gi]);
      }

      if (!isSelectGroup || hasUrl) {
        final at = scalarEnd.clamp(1, out.length);
        if (!hasUrl) {
          out.insert(at, '$childIndent${_probeUrlField()}');
        }
        out.insert(hasUrl ? at : at + 1, '$childIndent${_intervalField()}');
      }
    }
    return out;
  }

  static String _probeUrlField() => 'url: "http://cp.cloudflare.com/generate_204"';

  static String _intervalField() => 'interval: $healthCheckIntervalSeconds';

  static const int healthCheckIntervalSeconds = 300;

  static String _defaultDirectConfigWithAuth(
    int mixedPort,
    int controllerPort, {
    String secret = '',
    String? proxyUsername,
    String? proxyPassword,
  }) {
    final effectiveSecret = secret.isNotEmpty ? secret : _cachedSecret;
    final buffer = StringBuffer();
    buffer.write(_buildHardenedHeader(
      mixedPort: mixedPort,
      controllerPort: controllerPort,
      controllerSecret: effectiveSecret,
      proxyUsername: proxyUsername,
      proxyPassword: proxyPassword,
    ));
    buffer.writeln('mode: rule');
    buffer.writeln('log-level: info');
    buffer.writeln('ipv6: false');
    buffer.writeln();
    buffer.writeln('proxies:');
    buffer.writeln('  - name: "DIRECT_DEFAULT"');
    buffer.writeln('    type: direct');
    buffer.writeln();
    buffer.writeln('rules:');
    buffer.writeln('  - MATCH,DIRECT_DEFAULT');
    return buffer.toString();
  }

  static Future<int> effectiveControllerPort() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getInt(prefControllerPortKey) ?? 9090;
    } catch (_) {
      return 9090;
    }
  }

  static Future<File> _sealedMihomoFile([String? customConfigDir]) async {
    final baseDir = customConfigDir ?? await AppPaths.configDir;
    return File(p.join(baseDir, 'vault', 'mihomo.fsv'));
  }

  /// Prepares hardened Mihomo configuration strictly in memory without writing
  /// plaintext `config.yaml` to disk, shredding any legacy plaintext artifacts.
  static Future<PreparedMihomoConfig> prepareRuntimeConfig({
    String? customConfigDir,
    int? mixedPort,
    int? controllerPort,
    String? proxyNodesYaml,
    String? proxyUsername,
    String? proxyPassword,
    String? controllerSecret,
  }) async {
    var effectiveMixedPort = mixedPort ?? 30609;
    var effectiveControllerPort = controllerPort ?? 9090;
    var savedYaml = proxyNodesYaml;
    try {
      final prefs = await SharedPreferences.getInstance();
      effectiveMixedPort = mixedPort ?? prefs.getInt(prefMixedPortKey) ?? 30609;
      effectiveControllerPort =
          controllerPort ?? prefs.getInt(prefControllerPortKey) ?? 9090;
      cachedRemoteMihomoSha = prefs.getString(prefRemoteMihomoShaKey) ?? '';
      cachedRemoteMihomoVersion = prefs.getInt(prefRemoteMihomoVersionKey) ?? 0;

      // Migrate & shred any legacy plaintext custom YAML in SharedPreferences
      final legacyYaml = prefs.getString(prefCustomYamlKey);
      if (legacyYaml != null && legacyYaml.trim().isNotEmpty) {
        final sealedFile = await _sealedMihomoFile(customConfigDir);
        await LocalVaultStorage.writeEncryptedFile(
            sealedFile, 'mihomo', legacyYaml);
        await prefs.remove(prefCustomYamlKey);
        savedYaml ??= legacyYaml;
      } else if (prefs.containsKey(prefCustomYamlKey)) {
        await prefs.remove(prefCustomYamlKey);
      }
    } catch (_) {}

    final basePath = customConfigDir ?? await AppPaths.configDir;
    final configDir = Directory(basePath);
    if (!await configDir.exists()) {
      await configDir.create(recursive: true);
    } else {
      try {
        for (final f in configDir.listSync().whereType<File>()) {
          if (f.path.endsWith('.lock') || p.basename(f.path) == 'config.yaml') {
            try {
              f.deleteSync();
            } catch (_) {}
          }
        }
      } catch (_) {}
    }

    if (savedYaml == null) {
      final sealedFile = await _sealedMihomoFile(basePath);
      savedYaml = await LocalVaultStorage.readEncryptedFile(sealedFile, 'mihomo');
    }

    try {
      final geositeFile = File(p.join(configDir.path, 'GeoSite.dat'));
      final geositeLower = File(p.join(configDir.path, 'geosite.dat'));
      if (!await geositeFile.exists() || !await geositeLower.exists()) {
        final byteData = await rootBundle.load('assets/data/GEOSITE.dat');
        final bytes = byteData.buffer.asUint8List();
        if (!await geositeFile.exists()) {
          await geositeFile.writeAsBytes(bytes, flush: true);
        }
        if (!await geositeLower.exists()) {
          await geositeLower.writeAsBytes(bytes, flush: true);
        }
        AppLogger.info(
          'FenzyCoreService',
          'Extracted GeoSite database (${bytes.length} bytes)',
        );
      }
    } catch (e) {
      AppLogger.warn('FenzyCoreService', 'Bypassed GeoSite.dat extraction: $e');
    }

    final secret = (controllerSecret != null && controllerSecret.isNotEmpty)
        ? controllerSecret
        : await getOrCreateSecretToken();
    setSecretToken(secret);

    final content = generateConfigYaml(
      mixedPort: effectiveMixedPort,
      controllerPort: effectiveControllerPort,
      proxyNodesYaml: savedYaml,
      secret: secret,
      proxyUsername: proxyUsername,
      proxyPassword: proxyPassword,
    );

    final actualMixed = extractMixedPort(content, effectiveMixedPort);
    final actualController =
        extractControllerPort(content, effectiveControllerPort);

    AppLogger.info(
      'FenzyCoreService',
      'Prepared ephemeral RAM config (mixed-port: $actualMixed, controller: $actualController, auth: ${(proxyPassword?.isNotEmpty ?? false) ? "enabled" : "disabled"})',
    );

    return PreparedMihomoConfig(
      configDir: configDir.path,
      yamlContent: content,
      mixedPort: actualMixed,
      controllerPort: actualController,
    );
  }

  /// Applies the server-pushed Mihomo configuration into the encrypted local
  /// `.fsv` vault if its SHA-256 or version changed.
  static Future<bool> applyRemoteMihomoConfig({
    required String yamlContent,
    required String sha256,
    required int version,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(prefCustomYamlKey);
    final prevSha = prefs.getString(prefRemoteMihomoShaKey) ?? '';
    final prevVersion = prefs.getInt(prefRemoteMihomoVersionKey) ?? 0;
    final sealedFile = await _sealedMihomoFile();
    final hasLocalSealed = await sealedFile.exists();
    if (prevSha == sha256 &&
        prevVersion == version &&
        (yamlContent.trim().isEmpty || hasLocalSealed)) {
      cachedRemoteMihomoSha = sha256;
      cachedRemoteMihomoVersion = version;
      return false;
    }

    final trimmed = yamlContent.trim();
    if (trimmed.isNotEmpty) {
      final parsed = loadYaml(yamlContent);
      if (parsed is! Map) {
        throw const FormatException('Server Mihomo YAML must be a mapping');
      }
      await LocalVaultStorage.writeEncryptedFile(
          sealedFile, 'mihomo', yamlContent);
    } else if (hasLocalSealed) {
      try {
        await sealedFile.delete();
      } catch (_) {}
    }

    await prefs.setString(prefRemoteMihomoShaKey, sha256);
    await prefs.setInt(prefRemoteMihomoVersionKey, version);
    cachedRemoteMihomoSha = sha256;
    cachedRemoteMihomoVersion = version;
    return true;
  }

  static Future<void> clearStoredMihomoConfig([String? customConfigDir]) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(prefCustomYamlKey);
      await prefs.remove(prefRemoteMihomoShaKey);
      await prefs.remove(prefRemoteMihomoVersionKey);
      cachedRemoteMihomoSha = '';
      cachedRemoteMihomoVersion = 0;
    } catch (_) {}
    try {
      final sealedFile = await _sealedMihomoFile(customConfigDir);
      if (await sealedFile.exists()) {
        await sealedFile.delete();
      }
    } catch (_) {}
    try {
      final basePath = customConfigDir ?? await AppPaths.configDir;
      final legacy = File(p.join(basePath, 'config.yaml'));
      if (await legacy.exists()) {
        await legacy.delete();
      }
    } catch (_) {}
  }
}

class PreparedMihomoConfig {
  final String configDir;
  final String yamlContent;
  final int mixedPort;
  final int controllerPort;

  const PreparedMihomoConfig({
    required this.configDir,
    required this.yamlContent,
    required this.mixedPort,
    required this.controllerPort,
  });
}
