class PluginDatabaseConfig {
  final bool enabled;
  final String format;
  final String url;
  final String checksumUrl;
  final int syncIntervalHours;
  final String filename;
  final bool? isFtp;
  final bool? encrypted;

  const PluginDatabaseConfig({
    this.enabled = false,
    this.format = 'sqlite-zstd',
    required this.url,
    required this.checksumUrl,
    this.syncIntervalHours = 6,
    this.filename = 'catalog.db',
    this.isFtp,
    this.encrypted,
  });

  factory PluginDatabaseConfig.fromYaml(
    Map<dynamic, dynamic>? yaml, {
    String defaultFilename = 'catalog.db',
  }) {
    if (yaml == null) {
      return PluginDatabaseConfig(
        url: '',
        checksumUrl: '',
        filename: defaultFilename,
      );
    }
    final rawFilename = yaml['filename']?.toString().trim() ?? '';
    return PluginDatabaseConfig(
      enabled: yaml['enabled'] == true,
      format: yaml['format']?.toString() ?? 'sqlite-zstd',
      url: yaml['url']?.toString() ?? '',
      checksumUrl: yaml['checksum_url']?.toString() ?? '',
      syncIntervalHours:
          int.tryParse(yaml['sync_interval_hours']?.toString() ?? '6') ?? 6,
      filename: rawFilename.isEmpty ? defaultFilename : rawFilename,
      isFtp: yaml['is_ftp'] is bool ? yaml['is_ftp'] as bool : null,
      encrypted: yaml['encrypted'] is bool ? yaml['encrypted'] as bool : null,
    );
  }
}

class SourceManifest {
  final String id;
  final String name;
  final String version;
  final String category;
  final String type;
  final String baseUrl;
  final String? fallbackUrl;
  final Map<String, String> headers;
  final PluginDatabaseConfig? database;

  const SourceManifest({
    required this.id,
    required this.name,
    this.version = '1.0.0',
    this.category = 'MOVIE',
    this.type = 'rest-json',
    required this.baseUrl,
    this.fallbackUrl,
    this.headers = const {},
    this.database,
  });

  bool get isLiveTv => normalizeCategory(category) == 'LIVETV';
  bool get isMovie => !isLiveTv;

  static String normalizeCategory(String? raw) {
    final norm = (raw ?? '').trim().toUpperCase().replaceAll('_', '');
    if (norm == 'LIVETV' || norm == 'LIVE') return 'LIVETV';
    return 'MOVIE';
  }

  factory SourceManifest.fromYaml(Map<dynamic, dynamic> yaml) {
    final rawHeaders = yaml['headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        headers[entry.key.toString()] = entry.value.toString();
      }
    }

    final rawId = yaml['id']?.toString().trim() ?? '';
    final id = rawId.isEmpty ? 'unknown' : rawId;

    final rawDb = yaml['database'];
    final dbConfig = rawDb is Map
        ? PluginDatabaseConfig.fromYaml(
            rawDb,
            defaultFilename: '${id == "unknown" ? "catalog" : id}.db',
          )
        : null;

    return SourceManifest(
      id: id,
      name: yaml['name']?.toString() ?? 'Untitled Source',
      version: yaml['version']?.toString() ?? '1.0.0',
      category: normalizeCategory(yaml['category']?.toString()),
      type: yaml['type']?.toString() ?? 'rest-json',
      baseUrl: yaml['base_url']?.toString() ?? '',
      fallbackUrl: yaml['fallback_url']?.toString(),
      headers: headers,
      database: dbConfig,
    );
  }
}
