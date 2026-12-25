import 'dart:async';

import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/models/mihomo_telemetry_models.dart';
import 'package:fensy/core/network/mihomo_api_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final mihomoApiClientProvider = Provider<MihomoApiClient>((ref) {
  return MihomoApiClient();
});

final coreStatusProvider = StreamProvider<MihomoStatus>((ref) {
  return MihomoController.instance.statusStream;
});

final currentCoreStatusProvider = Provider<MihomoStatus>((ref) {
  final asyncVal = ref.watch(coreStatusProvider);
  return asyncVal.value ?? MihomoController.instance.status;
});

class TrafficHistoryState {
  const TrafficHistoryState({
    required this.upHistory,
    required this.downHistory,
    required this.currentUp,
    required this.currentDown,
    required this.totalUp,
    required this.totalDown,
    this.revision = 0,
  });

  final List<double> upHistory;
  final List<double> downHistory;
  final int currentUp;
  final int currentDown;
  final int totalUp;
  final int totalDown;
  final int revision;

  TrafficHistoryState copyWith({
    List<double>? upHistory,
    List<double>? downHistory,
    int? currentUp,
    int? currentDown,
    int? totalUp,
    int? totalDown,
    int? revision,
  }) {
    return TrafficHistoryState(
      upHistory: upHistory ?? this.upHistory,
      downHistory: downHistory ?? this.downHistory,
      currentUp: currentUp ?? this.currentUp,
      currentDown: currentDown ?? this.currentDown,
      totalUp: totalUp ?? this.totalUp,
      totalDown: totalDown ?? this.totalDown,
      revision: revision ?? this.revision,
    );
  }
}

class TrafficHistoryNotifier extends StateNotifier<TrafficHistoryState> {
  TrafficHistoryNotifier(this._client)
      : super(
          TrafficHistoryState(
            upHistory: List.filled(60, 0.0),
            downHistory: List.filled(60, 0.0),
            currentUp: 0,
            currentDown: 0,
            totalUp: 0,
            totalDown: 0,
          ),
        ) {
    if (MihomoController.instance.status == MihomoStatus.running) {
      _startStream();
    }
    _statusSub = MihomoController.instance.statusStream.listen((status) {
      if (status == MihomoStatus.running) {
        _startStream();
      } else {
        _stopStream();
      }
    });
  }

  final MihomoApiClient _client;
  StreamSubscription<Traffic>? _subscription;
  StreamSubscription<MihomoStatus>? _statusSub;

  void _startStream() {
    _subscription?.cancel();
    _subscription = _client.getTrafficStream().listen((traffic) {
      final newUp = List<double>.from(state.upHistory.skip(1))..add(traffic.up.toDouble());
      final newDown = List<double>.from(state.downHistory.skip(1))..add(traffic.down.toDouble());
      if (mounted) {
        state = state.copyWith(
          upHistory: newUp,
          downHistory: newDown,
          currentUp: traffic.up,
          currentDown: traffic.down,
          totalUp: state.totalUp + traffic.up,
          totalDown: state.totalDown + traffic.down,
          revision: state.revision + 1,
        );
      }
    });
  }

  void _stopStream() {
    _subscription?.cancel();
    _subscription = null;
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _subscription?.cancel();
    super.dispose();
  }
}

final trafficHistoryProvider =
    StateNotifierProvider.autoDispose<TrafficHistoryNotifier, TrafficHistoryState>((ref) {
  final client = ref.watch(mihomoApiClientProvider);
  return TrafficHistoryNotifier(client);
});

class MemoryStatsNotifier extends StateNotifier<CoreMemoryStats> {
  MemoryStatsNotifier(this._client) : super(const CoreMemoryStats()) {
    _statusSub = MihomoController.instance.statusStream.listen((status) {
      if (status == MihomoStatus.running) {
        _poll();
        _timer?.cancel();
        _timer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
      } else {
        _timer?.cancel();
        _timer = null;
      }
    });
    if (MihomoController.instance.status == MihomoStatus.running) {
      _poll();
      _timer = Timer.periodic(const Duration(seconds: 2), (_) => _poll());
    }
  }

  final MihomoApiClient _client;
  StreamSubscription<MihomoStatus>? _statusSub;
  Timer? _timer;

  Future<void> _poll() async {
    if (MihomoController.instance.status != MihomoStatus.running) return;
    final stats = await _client.getMemoryStats();
    if (mounted) state = stats;
  }

  Future<void> triggerGc() async {
    await _client.triggerGc();
    await _poll();
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _timer?.cancel();
    super.dispose();
  }
}

final memoryStatsProvider =
    StateNotifierProvider.autoDispose<MemoryStatsNotifier, CoreMemoryStats>((ref) {
  final client = ref.watch(mihomoApiClientProvider);
  return MemoryStatsNotifier(client);
});

class ConnectionsNotifier extends StateNotifier<ConnectionsSnapshot> {
  ConnectionsNotifier(this._client) : super(const ConnectionsSnapshot()) {
    _statusSub = MihomoController.instance.statusStream.listen((status) {
      if (status == MihomoStatus.running) {
        _poll();
        _timer?.cancel();
        _timer = Timer.periodic(const Duration(milliseconds: 2500), (_) => _poll());
      } else {
        _timer?.cancel();
        _timer = null;
      }
    });
    if (MihomoController.instance.status == MihomoStatus.running) {
      _poll();
      _timer = Timer.periodic(const Duration(milliseconds: 2500), (_) => _poll());
    }
  }

  final MihomoApiClient _client;
  StreamSubscription<MihomoStatus>? _statusSub;
  Timer? _timer;

  Future<void> _poll() async {
    if (MihomoController.instance.status != MihomoStatus.running) return;
    final snapshot = await _client.getConnections();
    if (mounted) state = snapshot;
  }

  Future<void> closeConnection(String id) async {
    await _client.closeConnection(id);
    await _poll();
  }

  Future<void> closeAllConnections() async {
    await _client.closeAllConnections();
    await _poll();
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _timer?.cancel();
    super.dispose();
  }
}

final connectionsProvider =
    StateNotifierProvider.autoDispose<ConnectionsNotifier, ConnectionsSnapshot>((ref) {
  final client = ref.watch(mihomoApiClientProvider);
  return ConnectionsNotifier(client);
});

class ClashConfigNotifier extends StateNotifier<ClashConfigModel> {
  ClashConfigNotifier(this._client) : super(const ClashConfigModel()) {
    _statusSub = MihomoController.instance.statusStream.listen((status) {
      if (status == MihomoStatus.running) {
        _load();
      }
    });
    if (MihomoController.instance.status == MihomoStatus.running) {
      _load();
    }
  }

  final MihomoApiClient _client;
  StreamSubscription<MihomoStatus>? _statusSub;

  Future<void> _load() async {
    final cfg = await _client.getConfigs();
    if (mounted) state = cfg;
  }

  Future<void> setMode(String mode) async {
    await _client.patchMode(mode);
    state = ClashConfigModel(
      port: state.port,
      socksPort: state.socksPort,
      redirPort: state.redirPort,
      tproxyPort: state.tproxyPort,
      mixedPort: state.mixedPort,
      mode: mode.toLowerCase(),
      logLevel: state.logLevel,
      allowLan: state.allowLan,
    );
  }

  Future<void> setAllowLan(bool allow) async {
    await _client.patchAllowLan(allow);
    state = ClashConfigModel(
      port: state.port,
      socksPort: state.socksPort,
      redirPort: state.redirPort,
      tproxyPort: state.tproxyPort,
      mixedPort: state.mixedPort,
      mode: state.mode,
      logLevel: state.logLevel,
      allowLan: allow,
    );
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    super.dispose();
  }
}

final clashConfigProvider =
    StateNotifierProvider.autoDispose<ClashConfigNotifier, ClashConfigModel>((ref) {
  final client = ref.watch(mihomoApiClientProvider);
  return ClashConfigNotifier(client);
});

class ProxyGroupsNotifier extends StateNotifier<List<ProxyGroupModel>> {
  ProxyGroupsNotifier(this._client) : super([]) {
    _statusSub = MihomoController.instance.statusStream.listen((status) {
      if (status == MihomoStatus.running) {
        _poll();
        _timer?.cancel();
        _timer = Timer.periodic(const Duration(seconds: 4), (_) => _poll());
      } else {
        _timer?.cancel();
        _timer = null;
      }
    });
    if (MihomoController.instance.status == MihomoStatus.running) {
      _poll();
      _timer = Timer.periodic(const Duration(seconds: 4), (_) => _poll());
    }
  }

  final MihomoApiClient _client;
  StreamSubscription<MihomoStatus>? _statusSub;
  Timer? _timer;

  Future<void> _poll() async {
    if (MihomoController.instance.status != MihomoStatus.running) return;
    final groups = await _client.getProxyGroups();
    if (mounted && groups.isNotEmpty) state = groups;
  }

  Future<void> selectProxy(String groupName, String proxyName) async {
    await _client.selectProxy(groupName, proxyName);
    state = [
      for (final g in state)
        if (g.name == groupName) g.copyWith(now: proxyName) else g,
    ];
  }

  Future<void> testGroupDelay(String groupName) async {
    final group = state.firstWhere(
      (g) => g.name == groupName,
      orElse: () => const ProxyGroupModel(name: '', type: '', now: '', all: []),
    );
    if (group.name.isEmpty) return;

    final updatedDelays = Map<String, int>.from(group.delays);
    for (final node in group.all) {
      final delay = await _client.testDelay(node);
      if (delay != null) {
        updatedDelays[node] = delay;
      }
    }
    if (mounted) {
      state = [
        for (final g in state)
          if (g.name == groupName) g.copyWith(delays: updatedDelays) else g,
      ];
    }
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _timer?.cancel();
    super.dispose();
  }
}

final proxyGroupsProvider =
    StateNotifierProvider.autoDispose<ProxyGroupsNotifier, List<ProxyGroupModel>>((ref) {
  final client = ref.watch(mihomoApiClientProvider);
  return ProxyGroupsNotifier(client);
});
