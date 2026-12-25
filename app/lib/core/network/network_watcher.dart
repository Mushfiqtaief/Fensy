import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum NetworkStatus { online, offline }

class NetworkWatcherNotifier extends StateNotifier<NetworkStatus> {
  NetworkWatcherNotifier() : super(NetworkStatus.online) {
    _init();
  }

  StreamSubscription<List<ConnectivityResult>>? _subscription;

  Future<void> _init() async {
    try {
      final results = await Connectivity().checkConnectivity();
      _handleConnectivity(results);
      _subscription = Connectivity().onConnectivityChanged.listen(
        _handleConnectivity,
        onError: (_) {},
        cancelOnError: false,
      );
    } catch (_) {}
  }

  void _handleConnectivity(List<ConnectivityResult> results) {
    final isOffline =
        results.isEmpty || results.every((r) => r == ConnectivityResult.none);
    final newStatus = isOffline ? NetworkStatus.offline : NetworkStatus.online;
    if (state != newStatus) {
      state = newStatus;
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }
}

final networkStatusProvider =
    StateNotifierProvider<NetworkWatcherNotifier, NetworkStatus>((ref) {
  return NetworkWatcherNotifier();
});
