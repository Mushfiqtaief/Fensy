enum PluginSyncStatus {
  idle,
  checking,
  syncing,
  synced,
  updateAvailable,
  failed,
}

class PluginSyncState {
  final String pluginId;
  final PluginSyncStatus status;
  final double progress;
  final String? message;
  final DateTime? lastSyncedAt;
  final int totalItems;
  final int databaseSizeBytes;
  final String? localDbPath;
  final String? checksum;
  final String? error;

  const PluginSyncState({
    required this.pluginId,
    this.status = PluginSyncStatus.idle,
    this.progress = 0.0,
    this.message,
    this.lastSyncedAt,
    this.totalItems = 0,
    this.databaseSizeBytes = 0,
    this.localDbPath,
    this.checksum,
    this.error,
  });

  bool get isSyncing => status == PluginSyncStatus.syncing || status == PluginSyncStatus.checking;
  bool get isSynced => status == PluginSyncStatus.synced;
  bool get hasDatabase => databaseSizeBytes > 0 && localDbPath != null;

  String get formattedSize {
    if (databaseSizeBytes <= 0) return '0 MB';
    final mb = databaseSizeBytes / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB';
  }

  PluginSyncState copyWith({
    String? pluginId,
    PluginSyncStatus? status,
    double? progress,
    String? message,
    DateTime? lastSyncedAt,
    int? totalItems,
    int? databaseSizeBytes,
    String? localDbPath,
    String? checksum,
    String? error,
    bool clearError = false,
  }) {
    return PluginSyncState(
      pluginId: pluginId ?? this.pluginId,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      message: message ?? this.message,
      lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
      totalItems: totalItems ?? this.totalItems,
      databaseSizeBytes: databaseSizeBytes ?? this.databaseSizeBytes,
      localDbPath: localDbPath ?? this.localDbPath,
      checksum: checksum ?? this.checksum,
      error: clearError ? null : (error ?? this.error),
    );
  }
}
