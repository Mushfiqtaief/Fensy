import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/network/proxied_client.dart';

void main() {
  group('Network Proxy Interceptor', () {
    test('ProxiedHttpOverrides instantiates HttpClient properly', () {
      final overrides = ProxiedHttpOverrides(
        proxyHost: '127.0.0.1',
        proxyPort: 30609,
        enableProxy: true,
      );

      final client = overrides.createHttpClient(null);
      expect(client, isNotNull);
    });

    test('createProxiedDio builds Dio with configured adapter', () {
      final dio = createProxiedDio(
        proxyHost: '127.0.0.1',
        proxyPort: 30609,
      );
      expect(dio, isNotNull);
      expect(dio.httpClientAdapter, isNotNull);
    });
  });
}
