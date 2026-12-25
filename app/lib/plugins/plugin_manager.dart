import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto_sha;
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/security/encrypted_db_vault.dart';
import 'package:fensy/core/security/sealed_vault.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/providers/app_mode_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class PluginManager {
  PluginManager._();
  static final instance = PluginManager._();

  static const prefActiveSourceKey = 'fensy_active_plugin_id';
  static const prefEnabledSourcesKey = 'fensy_enabled_plugin_ids';
  static const prefPrimarySourceKey = 'fensy_primary_plugin_id';
  static const prefPrimaryMovieSourceKey = 'fensy_primary_movie_plugin_id';
  static const prefPrimaryLiveTvSourceKey = 'fensy_primary_livetv_plugin_id';
  static const _prefMultiPluginMigratedKey = 'fensy_multi_plugin_v1';
  static const _pluginRegistryFilename = '.plugin_registry.fsv';
  static const _pluginRegistryLabel = 'fensy-plugin-registry-v1';
  static const _opaquePluginLabelPrefix = 'plugin-opaque:';

  final Map<String, ContentSource> _sources = {};
  final Map<String, String> _sourceSha256 = {};
  final Set<String> _enabledPluginIds = {};
  String? _primaryMovieSourceId;
  String? _primaryLiveTvSourceId;

  List<ContentSource> get sources => _sources.values.toList();
  Set<String> get enabledPluginIds => Set.unmodifiable(_enabledPluginIds);
  List<ContentSource> get enabledSources =>
      _sources.values.where((s) => _enabledPluginIds.contains(s.manifest.id)).toList();

  List<ContentSource> sourcesForCategory({required bool isLiveTv}) =>
      _sources.values.where((s) => s.manifest.isLiveTv == isLiveTv).toList();

  List<ContentSource> enabledSourcesForCategory({required bool isLiveTv}) =>
      enabledSources.where((s) => s.manifest.isLiveTv == isLiveTv).toList();

  ContentSource? primarySourceForCategory({required bool isLiveTv}) {
    final preferredId =
        isLiveTv ? _primaryLiveTvSourceId : _primaryMovieSourceId;
    final preferred = preferredId != null ? _sources[preferredId] : null;
    if (preferred != null &&
        preferred.manifest.isLiveTv == isLiveTv &&
        _enabledPluginIds.contains(preferred.manifest.id)) {
      return preferred;
    }
    return enabledSourcesForCategory(isLiveTv: isLiveTv).firstOrNull ??
        sourcesForCategory(isLiveTv: isLiveTv).firstOrNull;
  }

  ContentSource? primarySourceForMode(AppContentMode mode) =>
      primarySourceForCategory(isLiveTv: mode == AppContentMode.liveTv);

  bool isPrimaryInCategory(String sourceId) {
    final source = _sources[sourceId];
    if (source == null) return false;
    return primarySourceForCategory(isLiveTv: source.manifest.isLiveTv)
            ?.manifest
            .id ==
        sourceId;
  }

  Map<AppContentMode, String?> get categoryPrimaryIds => {
        AppContentMode.movie:
            primarySourceForCategory(isLiveTv: false)?.manifest.id,
        AppContentMode.liveTv:
            primarySourceForCategory(isLiveTv: true)?.manifest.id,
      };

  ContentSource? get primarySource =>
      primarySourceForCategory(isLiveTv: false) ??
      primarySourceForCategory(isLiveTv: true);

  ContentSource? get activeSource => primarySource;

  void _reconcilePrimaryIds() {
    if (_primaryMovieSourceId != null) {
      final s = _sources[_primaryMovieSourceId];
      if (s == null || s.manifest.isLiveTv || !_enabledPluginIds.contains(s.manifest.id)) {
        _primaryMovieSourceId =
            enabledSourcesForCategory(isLiveTv: false).firstOrNull?.manifest.id;
      }
    } else {
      _primaryMovieSourceId =
          enabledSourcesForCategory(isLiveTv: false).firstOrNull?.manifest.id;
    }

    if (_primaryLiveTvSourceId != null) {
      final s = _sources[_primaryLiveTvSourceId];
      if (s == null || !s.manifest.isLiveTv || !_enabledPluginIds.contains(s.manifest.id)) {
        _primaryLiveTvSourceId =
            enabledSourcesForCategory(isLiveTv: true).firstOrNull?.manifest.id;
      }
    } else {
      _primaryLiveTvSourceId =
          enabledSourcesForCategory(isLiveTv: true).firstOrNull?.manifest.id;
    }
  }

  ContentSource? getSource(String? sourceId) =>
      sourceId != null ? _sources[sourceId] : null;

  bool isPluginEnabled(String sourceId) => _enabledPluginIds.contains(sourceId);

  static String _sha256Hex(String raw) =>
      crypto_sha.sha256.convert(utf8.encode(raw)).toString();

  Future<Map<String, String>> _readPluginRegistry(String pluginsDirPath) async {
    final file = File(p.join(pluginsDirPath, _pluginRegistryFilename));
    if (!file.existsSync()) return {};
    try {
      final raw = await LocalVaultStorage.readEncryptedFile(
        file,
        _pluginRegistryLabel,
      );
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, String>{};
      for (final entry in decoded.entries) {
        final id = entry.key?.toString() ?? '';
        final filename = p.basename(entry.value?.toString() ?? '');
        if (isValidPluginId(id) && filename.isNotEmpty) {
          out[id] = filename;
        }
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  Future<void> _writePluginRegistry(
    String pluginsDirPath,
    Map<String, String> registry,
  ) async {
    final file = File(p.join(pluginsDirPath, _pluginRegistryFilename));
    await LocalVaultStorage.writeEncryptedFile(
      file,
      _pluginRegistryLabel,
      jsonEncode(registry),
    );
  }

  Future<void> initialize() async {
    // Load opaque randomized `.fsv` plugins; migrate & shred any legacy
    // plaintext `.yaml`/`.yml` or named `<pluginId>.fsv` files.
    try {
      final pluginsDir = Directory(await AppPaths.pluginsDir);
      if (pluginsDir.existsSync()) {
        final registry = await _readPluginRegistry(pluginsDir.path);
        var registryDirty = false;
        final files = pluginsDir.listSync().whereType<File>().toList();

        // 1. Migrate legacy plaintext YAML files into randomized opaque `.fsv` blobs
        for (final f in files) {
          if (f.path.endsWith('.yaml') || f.path.endsWith('.yml')) {
            try {
              final content = await f.readAsString();
              final source = YamlSourceEngine.fromYamlString(content);
              final id = source.manifest.id;
              if (isValidPluginId(id)) {
                final opaqueName =
                    registry[id] ?? EncryptedDbRegistry.generateOpaqueFilename();
                await LocalVaultStorage.writeEncryptedFile(
                  File(p.join(pluginsDir.path, opaqueName)),
                  '$_opaquePluginLabelPrefix$id',
                  content,
                );
                registry[id] = opaqueName;
                registryDirty = true;
              }
            } catch (_) {}
            try {
              if (f.existsSync()) f.deleteSync();
            } catch (_) {}
          }
        }

        // 2. Migrate legacy named `<pluginId>.fsv` files into randomized opaque names
        final knownOpaqueNames = registry.values.toSet();
        for (final f in pluginsDir.listSync().whereType<File>()) {
          final base = p.basename(f.path);
          if (!base.endsWith('.fsv') ||
              base == _pluginRegistryFilename ||
              knownOpaqueNames.contains(base)) {
            continue;
          }
          final idHint = p.basenameWithoutExtension(f.path);
          if (!isValidPluginId(idHint)) continue;
          try {
            final content = await LocalVaultStorage.readEncryptedFile(
              f,
              'plugin:$idHint',
            );
            if (content != null && content.trim().isNotEmpty) {
              final source = YamlSourceEngine.fromYamlString(content);
              final id = source.manifest.id;
              if (isValidPluginId(id)) {
                final opaqueName =
                    registry[id] ?? EncryptedDbRegistry.generateOpaqueFilename();
                await LocalVaultStorage.writeEncryptedFile(
                  File(p.join(pluginsDir.path, opaqueName)),
                  '$_opaquePluginLabelPrefix$id',
                  content,
                );
                registry[id] = opaqueName;
                knownOpaqueNames.add(opaqueName);
                registryDirty = true;
              }
            }
          } catch (_) {}
          try {
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }

        // 3. Decrypt randomized opaque `.fsv` plugins strictly into RAM
        final staleIds = <String>[];
        for (final entry in registry.entries) {
          final pluginId = entry.key;
          final opaqueFile = File(p.join(pluginsDir.path, p.basename(entry.value)));
          if (!opaqueFile.existsSync()) {
            staleIds.add(pluginId);
            continue;
          }
          try {
            final content = await LocalVaultStorage.readEncryptedFile(
              opaqueFile,
              '$_opaquePluginLabelPrefix$pluginId',
            );
            if (content == null || content.trim().isEmpty) continue;
            final source = YamlSourceEngine.fromYamlString(content);
            _sourceSha256[source.manifest.id] = _sha256Hex(content);
            registerSource(source);
          } catch (_) {}
        }
        for (final stale in staleIds) {
          registry.remove(stale);
          registryDirty = true;
        }
        if (registryDirty) {
          await _writePluginRegistry(pluginsDir.path, registry);
        }
      }
    } catch (_) {}

    // Restore enabled plugins and primary source selection from SharedPreferences
    try {
      final prefs = await SharedPreferences.getInstance();
      final migratedMulti = prefs.getBool(_prefMultiPluginMigratedKey) ?? false;
      final savedEnabled = prefs.getStringList(prefEnabledSourcesKey);
      if (!migratedMulti) {
        // First launch with multi-plugin support: enable all installed plugins
        // so upgraded multi-source setups immediately surface all catalogs.
        _enabledPluginIds
          ..clear()
          ..addAll(_sources.keys);
        await prefs.setBool(_prefMultiPluginMigratedKey, true);
        await prefs.setStringList(
            prefEnabledSourcesKey, _enabledPluginIds.toList());
      } else if (savedEnabled != null && savedEnabled.isNotEmpty) {
        _enabledPluginIds.clear();
        for (final id in savedEnabled) {
          if (_sources.containsKey(id)) {
            _enabledPluginIds.add(id);
          }
        }
      } else {
        _enabledPluginIds.addAll(_sources.keys);
      }

      final legacyPrimary = prefs.getString(prefPrimarySourceKey) ??
          prefs.getString(prefActiveSourceKey);
      final savedMoviePrimary = prefs.getString(prefPrimaryMovieSourceKey);
      final savedLivePrimary = prefs.getString(prefPrimaryLiveTvSourceKey);

      if (savedMoviePrimary != null) {
        final s = _sources[savedMoviePrimary];
        if (s != null && !s.manifest.isLiveTv) {
          _primaryMovieSourceId = savedMoviePrimary;
          _enabledPluginIds.add(savedMoviePrimary);
        }
      } else if (legacyPrimary != null) {
        final s = _sources[legacyPrimary];
        if (s != null && !s.manifest.isLiveTv) {
          _primaryMovieSourceId = legacyPrimary;
          _enabledPluginIds.add(legacyPrimary);
        }
      }

      if (savedLivePrimary != null) {
        final s = _sources[savedLivePrimary];
        if (s != null && s.manifest.isLiveTv) {
          _primaryLiveTvSourceId = savedLivePrimary;
          _enabledPluginIds.add(savedLivePrimary);
        }
      } else if (legacyPrimary != null) {
        final s = _sources[legacyPrimary];
        if (s != null && s.manifest.isLiveTv) {
          _primaryLiveTvSourceId = legacyPrimary;
          _enabledPluginIds.add(legacyPrimary);
        }
      }

      _reconcilePrimaryIds();
    } catch (_) {
      _enabledPluginIds.addAll(_sources.keys);
      _reconcilePrimaryIds();
    }
  }

  void registerSource(ContentSource source) {
    final existing = _sources[source.manifest.id];
    if (existing != null && !identical(existing, source)) {
      try {
        existing.close();
      } catch (_) {}
    }
    _sources[source.manifest.id] = source;
    // Auto-enable newly imported/registered plugins by default
    _enabledPluginIds.add(source.manifest.id);
    if (source.manifest.isLiveTv) {
      _primaryLiveTvSourceId ??= source.manifest.id;
    } else {
      _primaryMovieSourceId ??= source.manifest.id;
    }
    _reconcilePrimaryIds();
  }

  void setPluginEnabled(String sourceId, bool enabled) {
    final source = _sources[sourceId];
    if (source == null) return;
    if (enabled) {
      _enabledPluginIds.add(sourceId);
      if (source.manifest.isLiveTv) {
        _primaryLiveTvSourceId ??= sourceId;
      } else {
        _primaryMovieSourceId ??= sourceId;
      }
    } else {
      _enabledPluginIds.remove(sourceId);
      if (source.manifest.isLiveTv && _primaryLiveTvSourceId == sourceId) {
        _primaryLiveTvSourceId =
            enabledSourcesForCategory(isLiveTv: true).firstOrNull?.manifest.id;
      } else if (!source.manifest.isLiveTv && _primaryMovieSourceId == sourceId) {
        _primaryMovieSourceId =
            enabledSourcesForCategory(isLiveTv: false).firstOrNull?.manifest.id;
      }
    }
    _persistSelection();
  }

  void setPrimarySource(String sourceId) {
    final source = _sources[sourceId];
    if (source == null) return;
    if (source.manifest.isLiveTv) {
      _primaryLiveTvSourceId = sourceId;
    } else {
      _primaryMovieSourceId = sourceId;
    }
    _enabledPluginIds.add(sourceId);
    _persistSelection();
  }

  void setActiveSource(String sourceId) => setPrimarySource(sourceId);

  void _persistSelection() {
    SharedPreferences.getInstance().then((prefs) {
      prefs.setStringList(prefEnabledSourcesKey, _enabledPluginIds.toList());
      if (_primaryMovieSourceId != null) {
        prefs.setString(prefPrimaryMovieSourceKey, _primaryMovieSourceId!);
      } else {
        prefs.remove(prefPrimaryMovieSourceKey);
      }
      if (_primaryLiveTvSourceId != null) {
        prefs.setString(prefPrimaryLiveTvSourceKey, _primaryLiveTvSourceId!);
      } else {
        prefs.remove(prefPrimaryLiveTvSourceKey);
      }
      final fallbackPrimary = primarySource?.manifest.id;
      if (fallbackPrimary != null) {
        prefs.setString(prefPrimarySourceKey, fallbackPrimary);
        prefs.setString(prefActiveSourceKey, fallbackPrimary);
      } else {
        prefs.remove(prefPrimarySourceKey);
        prefs.remove(prefActiveSourceKey);
      }
    }).catchError((_) {});
  }

  static bool isValidPluginId(String id) {
    final validRegex = RegExp(r'^[a-zA-Z0-9_\-\.]+$');
    return validRegex.hasMatch(id) && !id.contains('..');
  }

  Future<void> deletePlugin(String sourceId) async {
    if (!isValidPluginId(sourceId)) return;
    final removed = _sources.remove(sourceId);
    _sourceSha256.remove(sourceId);
    try {
      removed?.close();
    } catch (_) {}
    _enabledPluginIds.remove(sourceId);
    if (_primaryMovieSourceId == sourceId) {
      _primaryMovieSourceId = null;
    }
    if (_primaryLiveTvSourceId == sourceId) {
      _primaryLiveTvSourceId = null;
    }
    _reconcilePrimaryIds();
    _persistSelection();
    try {
      final pluginsDir = Directory(await AppPaths.pluginsDir);
      if (pluginsDir.existsSync()) {
        final registry = await _readPluginRegistry(pluginsDir.path);
        final opaqueName = registry.remove(sourceId);
        if (opaqueName != null && opaqueName.isNotEmpty) {
          final opaqueFile = File(p.join(pluginsDir.path, p.basename(opaqueName)));
          if (opaqueFile.existsSync()) {
            opaqueFile.deleteSync();
          }
          await _writePluginRegistry(pluginsDir.path, registry);
        }
        for (final ext in const ['.fsv', '.yaml', '.yml']) {
          final targetPath = p.normalize(p.join(pluginsDir.path, '$sourceId$ext'));
          if (!p.canonicalize(targetPath).startsWith(p.canonicalize(pluginsDir.path))) {
            continue;
          }
          final file = File(targetPath);
          if (file.existsSync()) {
            file.deleteSync();
          }
        }
      }
    } catch (_) {}

    // Clean up associated local database files (and any encrypted opaque vault file)
    try {
      await EncryptedDbRegistry.removeEntry(sourceId);
      final dbDir = Directory(await AppPaths.databasesDir);
      await EncryptedDbRegistry.cleanupLegacyPlaintextFiles(
        dbDir.path,
        sourceId,
        removed?.manifest.database?.filename,
      );
    } catch (_) {}
  }

  /// Raw plugin YAML export is disabled; manifests are decrypted in RAM only.
  Future<String> getPluginYamlString(String sourceId) async => '';

  Future<ContentSource> savePluginYaml(String sourceId, String yamlString) async {
    final source = YamlSourceEngine.fromYamlString(yamlString);
    if (!isValidPluginId(source.manifest.id)) {
      throw FormatException('Invalid plugin identifier: ${source.manifest.id}');
    }
    if (source.manifest.id != sourceId) {
      final removed = _sources.remove(sourceId);
      _sourceSha256.remove(sourceId);
      try {
        removed?.close();
      } catch (_) {}
      if (_primaryMovieSourceId == sourceId) {
        _primaryMovieSourceId =
            source.manifest.isLiveTv ? null : source.manifest.id;
      }
      if (_primaryLiveTvSourceId == sourceId) {
        _primaryLiveTvSourceId =
            source.manifest.isLiveTv ? source.manifest.id : null;
      }
      if (_enabledPluginIds.remove(sourceId)) {
        _enabledPluginIds.add(source.manifest.id);
      }
      _persistSelection();
    }
    _sourceSha256[source.manifest.id] = _sha256Hex(yamlString);
    registerSource(source);

    final pluginsDir = Directory(await AppPaths.pluginsDir);
    if (!pluginsDir.existsSync()) {
      await pluginsDir.create(recursive: true);
    }
    final registry = await _readPluginRegistry(pluginsDir.path);
    for (final idToClean in {sourceId, source.manifest.id}) {
      if (!isValidPluginId(idToClean)) continue;
      for (final ext in const ['.fsv', '.yaml', '.yml']) {
        try {
          final legacyPath = p.normalize(p.join(pluginsDir.path, '$idToClean$ext'));
          if (p.canonicalize(legacyPath).startsWith(p.canonicalize(pluginsDir.path))) {
            final legacyFile = File(legacyPath);
            if (legacyFile.existsSync()) legacyFile.deleteSync();
          }
        } catch (_) {}
      }
    }
    if (source.manifest.id != sourceId && isValidPluginId(sourceId)) {
      final oldOpaque = registry.remove(sourceId);
      if (oldOpaque != null && oldOpaque.isNotEmpty) {
        try {
          final oldOpaqueFile = File(p.join(pluginsDir.path, p.basename(oldOpaque)));
          if (oldOpaqueFile.existsSync()) oldOpaqueFile.deleteSync();
        } catch (_) {}
      }
    }

    final opaqueFilename =
        registry[source.manifest.id] ?? EncryptedDbRegistry.generateOpaqueFilename();
    final targetPath = p.normalize(p.join(pluginsDir.path, p.basename(opaqueFilename)));
    if (!p.canonicalize(targetPath).startsWith(p.canonicalize(pluginsDir.path))) {
      throw const FileSystemException('Path traversal detected');
    }
    await LocalVaultStorage.writeEncryptedFile(
      File(targetPath),
      '$_opaquePluginLabelPrefix${source.manifest.id}',
      yamlString,
    );
    registry[source.manifest.id] = p.basename(opaqueFilename);
    await _writePluginRegistry(pluginsDir.path, registry);

    return source;
  }

  Future<ContentSource> importPluginFromYamlString(String yamlString) async {
    return savePluginYaml('', yamlString);
  }

  Future<void> wipeAllPlugins() async {
    for (final id in _sources.keys.toList()) {
      await deletePlugin(id);
    }
    _sourceSha256.clear();
    try {
      final pluginsDir = Directory(await AppPaths.pluginsDir);
      if (await pluginsDir.exists()) {
        for (final f in pluginsDir.listSync().whereType<File>()) {
          if (f.path.endsWith('.fsv') ||
              f.path.endsWith('.yaml') ||
              f.path.endsWith('.yml')) {
            try {
              f.deleteSync();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }

  /// Reconciles local plugins strictly against the server-managed plugin list:
  /// installs new plugins, updates modified ones, and removes plugins deleted
  /// or disabled on the server.
  Future<bool> syncFromRemote(List<RemotePluginPayload> remotePlugins) async {
    final targetById = <String, RemotePluginPayload>{};
    for (final rp in remotePlugins) {
      if (rp.id.isNotEmpty &&
          isValidPluginId(rp.id) &&
          rp.yamlContent.trim().isNotEmpty) {
        targetById[rp.id] = rp;
      }
    }

    var changed = false;

    // Delete any local plugin that is no longer provided by the server
    for (final existingId in _sources.keys.toList()) {
      if (!targetById.containsKey(existingId)) {
        await deletePlugin(existingId);
        changed = true;
      }
    }

    // Install or update plugins whose content hash changed
    for (final rp in targetById.values) {
      final targetHash = _sha256Hex(rp.yamlContent);
      final currentHash = _sourceSha256[rp.id];
      if (!_sources.containsKey(rp.id) || currentHash != targetHash) {
        try {
          await savePluginYaml(rp.id, rp.yamlContent);
          changed = true;
        } catch (_) {}
      }
    }

    if (changed) {
      _persistSelection();
    }
    return changed;
  }
}

class RemotePluginPayload {
  final String id;
  final String name;
  final String version;
  final String sha256;
  final String yamlContent;

  const RemotePluginPayload({
    required this.id,
    required this.name,
    required this.version,
    required this.sha256,
    required this.yamlContent,
  });
}

final pluginManagerProvider = Provider<PluginManager>((ref) {
  return PluginManager.instance;
});

class EnabledPluginIdsNotifier extends StateNotifier<Set<String>> {
  final PluginManager _manager;
  EnabledPluginIdsNotifier(this._manager) : super(_manager.enabledPluginIds);

  void setEnabled(String pluginId, bool enabled) {
    _manager.setPluginEnabled(pluginId, enabled);
    state = _manager.enabledPluginIds;
  }

  void refresh() {
    state = _manager.enabledPluginIds;
  }
}

final enabledPluginIdsProvider =
    StateNotifierProvider<EnabledPluginIdsNotifier, Set<String>>((ref) {
  return EnabledPluginIdsNotifier(PluginManager.instance);
});

final enabledSourcesProvider = Provider<List<ContentSource>>((ref) {
  final enabledIds = ref.watch(enabledPluginIdsProvider);
  return PluginManager.instance.sources
      .where((s) => enabledIds.contains(s.manifest.id))
      .toList();
});

/// Enabled sources filtered by the active Settings App Mode (`MOVIE` vs `LIVETV`).
final modeSourcesProvider = Provider<List<ContentSource>>((ref) {
  final mode = ref.watch(appModeProvider);
  final enabled = ref.watch(enabledSourcesProvider);
  final wantLive = mode == AppContentMode.liveTv;
  return enabled.where((s) => s.manifest.isLiveTv == wantLive).toList();
});

/// Enabled plugin IDs matching the active App Mode (`MOVIE` vs `LIVETV`).
final modePluginIdsProvider = Provider<Set<String>>((ref) {
  return ref.watch(modeSourcesProvider).map((s) => s.manifest.id).toSet();
});

class CategoryPrimaryIdsNotifier
    extends StateNotifier<Map<AppContentMode, String?>> {
  final PluginManager _manager;
  CategoryPrimaryIdsNotifier(this._manager)
      : super(_manager.categoryPrimaryIds);

  void refresh() {
    state = _manager.categoryPrimaryIds;
  }
}

final categoryPrimaryIdsProvider = StateNotifierProvider<
    CategoryPrimaryIdsNotifier, Map<AppContentMode, String?>>((ref) {
  return CategoryPrimaryIdsNotifier(PluginManager.instance);
});

class PrimarySourceNotifier extends StateNotifier<ContentSource?> {
  final PluginManager _manager;
  final Ref _ref;
  PrimarySourceNotifier(this._manager, this._ref)
      : super(_manager.primarySource);

  void setPrimary(String pluginId) {
    _manager.setPrimarySource(pluginId);
    state = _manager.primarySource;
    _ref.read(categoryPrimaryIdsProvider.notifier).refresh();
  }

  void refresh() {
    state = _manager.primarySource;
    _ref.read(categoryPrimaryIdsProvider.notifier).refresh();
  }
}

final primarySourceProvider =
    StateNotifierProvider<PrimarySourceNotifier, ContentSource?>((ref) {
  return PrimarySourceNotifier(PluginManager.instance, ref);
});

final modePrimarySourceProvider = Provider<ContentSource?>((ref) {
  final mode = ref.watch(appModeProvider);
  final primaryIds = ref.watch(categoryPrimaryIdsProvider);
  ref.watch(primarySourceProvider);
  final modeSources = ref.watch(modeSourcesProvider);
  final preferredId = primaryIds[mode];
  if (preferredId != null) {
    final match = modeSources
        .where((s) => s.manifest.id == preferredId)
        .firstOrNull;
    if (match != null) return match;
  }
  return modeSources.firstOrNull;
});

final activeSourceProvider = StateProvider<ContentSource?>((ref) {
  return ref.watch(modePrimarySourceProvider);
});

final installedSourcesProvider = StateProvider<List<ContentSource>>((ref) {
  return PluginManager.instance.sources;
});
