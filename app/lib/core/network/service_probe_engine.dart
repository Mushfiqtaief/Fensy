import 'dart:async';
import 'dart:io';

enum ServiceProbeStatus { available, restricted, failed, pending }

class ServiceTargetInfo {
  const ServiceTargetInfo({
    required this.id,
    required this.name,
    required this.assetSvg,
    required this.probeUrl,
  });

  final String id;
  final String name;
  final String assetSvg;
  final String probeUrl;
}

const List<ServiceTargetInfo> kAllServiceTargets = [
  ServiceTargetInfo(
    id: 'google',
    name: 'Google',
    assetSvg: 'assets/images/services/google.svg',
    probeUrl: 'https://www.google.com/generate_204',
  ),
  ServiceTargetInfo(
    id: 'github',
    name: 'GitHub',
    assetSvg: 'assets/images/services/github.svg',
    probeUrl: 'https://github.com',
  ),
  ServiceTargetInfo(
    id: 'youtube',
    name: 'YouTube',
    assetSvg: 'assets/images/services/youtube.svg',
    probeUrl: 'https://www.youtube.com',
  ),
  ServiceTargetInfo(
    id: 'openai',
    name: 'OpenAI',
    assetSvg: 'assets/images/services/openai.svg',
    probeUrl: 'https://api.openai.com',
  ),
  ServiceTargetInfo(
    id: 'netflix',
    name: 'Netflix',
    assetSvg: 'assets/images/services/netflix.svg',
    probeUrl: 'https://www.netflix.com',
  ),
  ServiceTargetInfo(
    id: 'disneyplus',
    name: 'Disney+',
    assetSvg: 'assets/images/services/disneyplus.svg',
    probeUrl: 'https://www.disneyplus.com',
  ),
  ServiceTargetInfo(
    id: 'spotify',
    name: 'Spotify',
    assetSvg: 'assets/images/services/spotify.svg',
    probeUrl: 'https://www.spotify.com',
  ),
  ServiceTargetInfo(
    id: 'discord',
    name: 'Discord',
    assetSvg: 'assets/images/services/discord.svg',
    probeUrl: 'https://discord.com',
  ),
];

class ServiceProbeResult {
  const ServiceProbeResult({
    required this.target,
    required this.status,
    this.latencyMs,
  });

  final ServiceTargetInfo target;
  final ServiceProbeStatus status;
  final int? latencyMs;
}

class ServiceProbeEngine {
  static Future<ServiceProbeResult> probe(
    ServiceTargetInfo target, {
    String proxyHost = '127.0.0.1',
    int proxyPort = 30609,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final client = HttpClient();
    client.findProxy = (uri) => 'PROXY $proxyHost:$proxyPort';
    client.connectionTimeout = timeout;

    final stopwatch = Stopwatch()..start();
    try {
      final request = await client.getUrl(Uri.parse(target.probeUrl));
      final response = await request.close().timeout(timeout);
      stopwatch.stop();

      final latency = stopwatch.elapsedMilliseconds;
      if (response.statusCode >= 200 && response.statusCode < 400) {
        return ServiceProbeResult(
          target: target,
          status: ServiceProbeStatus.available,
          latencyMs: latency,
        );
      } else if (response.statusCode == 403 || response.statusCode == 451) {
        return ServiceProbeResult(
          target: target,
          status: ServiceProbeStatus.restricted,
          latencyMs: latency,
        );
      } else {
        return ServiceProbeResult(
          target: target,
          status: ServiceProbeStatus.failed,
          latencyMs: latency,
        );
      }
    } catch (_) {
      return ServiceProbeResult(
        target: target,
        status: ServiceProbeStatus.failed,
      );
    } finally {
      client.close(force: true);
    }
  }
}
