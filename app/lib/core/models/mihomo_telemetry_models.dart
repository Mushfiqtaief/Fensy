import 'dart:math' as math;

class Traffic {
  const Traffic({this.up = 0, this.down = 0});

  final int up;
  final int down;

  factory Traffic.fromJson(Map<String, dynamic> json) {
    return Traffic(
      up: (json['up'] as num?)?.toInt() ?? 0,
      down: (json['down'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  String toString() => 'Traffic(up: $up, down: $down)';
}

class CoreMemoryStats {
  const CoreMemoryStats({
    this.inuse = 0,
    this.osl = 0,
    this.appRss = 0,
  });

  final int inuse;
  final int osl;
  final int appRss;

  int get heapInuse => inuse;
  int get heapIdle => math.max(0, osl - inuse);
  int get rss => osl;
  int get runtimeTotal => inuse;
  int get stackInuse => 0;
  int get runtimeOther => 0;

  factory CoreMemoryStats.fromJson(Map<String, dynamic> json, {int appRss = 0}) {
    return CoreMemoryStats(
      inuse: (json['inuse'] as num?)?.toInt() ?? (json['inuse'] as num?)?.toInt() ?? 0,
      osl: (json['osl'] as num?)?.toInt() ?? (json['os'] as num?)?.toInt() ?? 0,
      appRss: appRss,
    );
  }
}

class TrackerInfo {
  const TrackerInfo({
    required this.id,
    required this.metadata,
    required this.upload,
    required this.download,
    required this.start,
    required this.chains,
    required this.rule,
  });

  final String id;
  final Map<String, dynamic> metadata;
  final int upload;
  final int download;
  final DateTime start;
  final List<String> chains;
  final String rule;

  factory TrackerInfo.fromJson(Map<String, dynamic> json) {
    final startStr = json['start'] as String?;
    return TrackerInfo(
      id: json['id']?.toString() ?? '',
      metadata: json['metadata'] is Map<String, dynamic>
          ? json['metadata'] as Map<String, dynamic>
          : {},
      upload: (json['upload'] as num?)?.toInt() ?? 0,
      download: (json['download'] as num?)?.toInt() ?? 0,
      start: startStr != null ? (DateTime.tryParse(startStr) ?? DateTime.now()) : DateTime.now(),
      chains: (json['chains'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .toList() ??
          [],
      rule: json['rule']?.toString() ?? '',
    );
  }
}

class ConnectionsSnapshot {
  const ConnectionsSnapshot({
    this.uploadTotal = 0,
    this.downloadTotal = 0,
    this.connections = const [],
  });

  final int uploadTotal;
  final int downloadTotal;
  final List<TrackerInfo> connections;

  factory ConnectionsSnapshot.fromJson(Map<String, dynamic> json) {
    final list = json['connections'] as List<dynamic>? ?? [];
    return ConnectionsSnapshot(
      uploadTotal: (json['uploadTotal'] as num?)?.toInt() ?? 0,
      downloadTotal: (json['downloadTotal'] as num?)?.toInt() ?? 0,
      connections: list
          .whereType<Map<String, dynamic>>()
          .map((c) => TrackerInfo.fromJson(c))
          .toList(),
    );
  }
}

class ProxyGroupModel {
  const ProxyGroupModel({
    required this.name,
    required this.type,
    required this.now,
    required this.all,
    this.delays = const {},
  });

  final String name;
  final String type;
  final String now;
  final List<String> all;
  final Map<String, int> delays;

  ProxyGroupModel copyWith({
    String? now,
    Map<String, int>? delays,
  }) {
    return ProxyGroupModel(
      name: name,
      type: type,
      now: now ?? this.now,
      all: all,
      delays: delays ?? this.delays,
    );
  }

  factory ProxyGroupModel.fromJson(Map<String, dynamic> json) {
    final history = json['history'] as List<dynamic>? ?? [];
    final delayMap = <String, int>{};
    for (final item in history) {
      if (item is Map) {
        final delay = item['delay'] as num?;
        if (delay != null && delay > 0) {
          delayMap[json['name']?.toString() ?? ''] = delay.toInt();
        }
      }
    }
    return ProxyGroupModel(
      name: json['name']?.toString() ?? '',
      type: json['type']?.toString() ?? '',
      now: json['now']?.toString() ?? '',
      all: (json['all'] as List<dynamic>?)?.map((e) => e.toString()).toList() ?? [],
      delays: delayMap,
    );
  }
}

class ClashConfigModel {
  const ClashConfigModel({
    this.port = 30609,
    this.socksPort = 30609,
    this.redirPort = 0,
    this.tproxyPort = 0,
    this.mixedPort = 30609,
    this.mode = 'rule',
    this.logLevel = 'info',
    this.allowLan = true,
  });

  final int port;
  final int socksPort;
  final int redirPort;
  final int tproxyPort;
  final int mixedPort;
  final String mode;
  final String logLevel;
  final bool allowLan;

  factory ClashConfigModel.fromJson(Map<String, dynamic> json) {
    return ClashConfigModel(
      port: (json['port'] as num?)?.toInt() ?? 30609,
      socksPort: (json['socks-port'] as num?)?.toInt() ?? 30609,
      redirPort: (json['redir-port'] as num?)?.toInt() ?? 0,
      tproxyPort: (json['tproxy-port'] as num?)?.toInt() ?? 0,
      mixedPort: (json['mixed-port'] as num?)?.toInt() ?? 30609,
      mode: json['mode']?.toString().toLowerCase() ?? 'rule',
      logLevel: json['log-level']?.toString() ?? 'info',
      allowLan: json['allow-lan'] == true,
    );
  }
}
