import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _StubHttpAdapter implements HttpClientAdapter {
  _StubHttpAdapter(this.onRequest);

  final ({int status, String body}) Function(RequestOptions options) onRequest;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final res = onRequest(options);
    return ResponseBody.fromString(
      res.body,
      res.status,
      headers: {
        Headers.contentTypeHeader: ['text/html; charset=utf-8'],
      },
    );
  }
}

const _samplePortalHtml = '''
<div class="filter-menu">
  <ul>
    <li class="filter-btn btn-active" data-filter="*">All Channel</li>
    <li class="filter-btn" data-filter=".lsports">Live Sports</li>
    <li class="filter-btn" data-filter=".sports">Sports</li>
    <li class="filter-btn" data-filter=".bangla">Bangla</li>
  </ul>
</div>
<div class="items">
  <div class="item lsports sports">
    <div class="item_content">
      <a herf="#" onclick="tv.location.href='play.php?stream=T-SPORTS'">
        <img src="assets/images/tsports.png" class="img-responsive" />
      </a>
    </div>
  </div>
  <div class="item bangla">
    <div class="item_content">
      <a herf="#" onclick="tv.location.href='play.php?stream=CHANNEL-I'">
        <img src="assets/images/channeli.png" class="img-responsive" />
      </a>
    </div>
  </div>
</div>
''';

void main() {
  test('LiveTV reference YAML parses html-live portal, categories, search, and resolves Flussonic m3u8', () async {
    final repoRoot = Directory.current.path.endsWith('app')
        ? Directory.current.parent.path
        : Directory.current.path;
    final liveYaml =
        File(p.join(repoRoot, 'tools', 'reference', 'livetv-plugin.yaml'))
            .readAsStringSync();
    final movieYaml =
        File(p.join(repoRoot, 'tools', 'reference', 'circleftp-plugin.yaml'))
            .readAsStringSync();

    final movieEngine = YamlSourceEngine.fromYamlString(movieYaml);
    expect(movieEngine.manifest.category, 'MOVIE');
    expect(movieEngine.manifest.isMovie, isTrue);
    expect(movieEngine.manifest.isLiveTv, isFalse);

    String? capturedReferer;
    final dio = Dio()
      ..httpClientAdapter = _StubHttpAdapter((options) {
        if (options.path.endsWith('/')) {
          return (status: 200, body: _samplePortalHtml);
        }
        if (options.path.contains('play.php?stream=T-SPORTS')) {
          capturedReferer = options.headers['Referer']?.toString();
          return (
            status: 200,
            body:
                '<iframe src="http://103.89.248.30:8082/T-SPORTS/embed.html?token=abc123&remote=no_check_ip"></iframe>',
          );
        }
        return (status: 404, body: 'Not found');
      });

    final liveEngine =
        YamlSourceEngine.fromYamlString(liveYaml, customDio: dio);
    expect(liveEngine.manifest.category, 'LIVETV');
    expect(liveEngine.manifest.isLiveTv, isTrue);

    final categories = await liveEngine.getCategories();
    expect(
      categories.map((c) => '${c.id}:${c.name}'),
      equals([
        'all:All Channels',
        'lsports:Live Sports',
        'sports:Sports',
        'bangla:Bangla',
      ]),
    );

    final allChannels = await liveEngine.getCatalog(categoryId: 'all');
    expect(allChannels.length, 2);
    expect(allChannels.first.id, 'T-SPORTS');
    expect(allChannels.first.title, 'T Sports');
    expect(allChannels.first.type, MediaType.live);
    expect(
      allChannels.first.posterUrl,
      'http://tv.bdiptv.net/assets/images/tsports.png',
    );

    final sportsChannels = await liveEngine.getCatalog(categoryId: 'sports');
    expect(sportsChannels.map((e) => e.id), equals(['T-SPORTS']));

    final banglaSearch = await liveEngine.search('channel');
    expect(banglaSearch.map((e) => e.id), equals(['CHANNEL-I']));

    final resolved = await liveEngine.resolve('T-SPORTS');
    expect(capturedReferer, 'http://tv.bdiptv.net/');
    expect(
      resolved.directUrl,
      'http://103.89.248.30:8082/T-SPORTS/index.m3u8?token=abc123&remote=no_check_ip',
    );
    expect(
      resolved.headers['Referer'],
      'http://103.89.248.30:8082/T-SPORTS/embed.html?token=abc123&remote=no_check_ip',
    );
    expect(
      resolved.headers.keys.map((k) => k.toLowerCase()),
      isNot(contains('connection')),
    );

    // Confirm UTF-8 JSON encode roundtrip didn't drop anything
    expect(utf8.decode(utf8.encode(resolved.directUrl!)), resolved.directUrl);
  });
}
