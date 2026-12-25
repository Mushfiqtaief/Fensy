import 'dart:async';

import 'package:fensy/core/mihomo_controller.dart';
import 'package:fensy/core/network/service_probe_engine.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class ServiceStatusNotifier
    extends StateNotifier<Map<String, ServiceProbeResult>> {
  ServiceStatusNotifier() : super({}) {
    if (MihomoController.instance.status == MihomoStatus.running) {
      unawaited(probeAll());
    }
  }

  bool _isProbing = false;
  bool get isProbing => _isProbing;

  Future<void> probeAll() async {
    if (_isProbing) return;
    if (MihomoController.instance.status != MihomoStatus.running) return;
    _isProbing = true;

    final results = <String, ServiceProbeResult>{};
    await Future.wait(
      kAllServiceTargets.map((target) async {
        final res = await ServiceProbeEngine.probe(
          target,
          proxyPort: MihomoController.instance.mixedPort,
        );
        results[target.id] = res;
      }),
    );

    _isProbing = false;
    if (mounted) state = results;
  }
}

final serviceStatusProvider = StateNotifierProvider<ServiceStatusNotifier,
    Map<String, ServiceProbeResult>>((ref) {
  return ServiceStatusNotifier();
});
