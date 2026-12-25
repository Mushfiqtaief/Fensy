import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';

typedef _Hit = ({
  String method,
  String path,
  String query,
  String? body,
  Map<String, String> headers,
});

Future<HttpServer> _startServer(
  Future<void> Function(HttpRequest req) handler,
) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((req) async {
    try {
      await handler(req);
    } catch (_) {
      try {
        req.response.statusCode = 500;
        await req.response.close();
      } catch (_) {}
    }
  });
  return server;
}

Future<void> _json(HttpRequest req, Object body, {int status = 200}) async {
  req.response.statusCode = status;
  req.response.headers.contentType = ContentType.json;
  req.response.write(jsonEncode(body));
  await req.response.close();
}

Future<_Hit> _record(HttpRequest req) async {
  final body = await utf8.decoder.bind(req).join();
  final headers = <String, String>{};
  req.headers.forEach((name, values) {
    headers[name] = values.first;
  });
  return (
    method: req.method,
    path: req.uri.path,
    query: req.uri.query,
    body: body.isEmpty ? null : body,
    headers: headers,
  );
}

YamlSourceEngine _engine(String yaml) {
  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 5),
    receiveTimeout: const Duration(seconds: 5),
  ));
  return YamlSourceEngine.fromYamlString(yaml, customDio: dio);
}

const _categoryList = [
  {'id': '1', 'name': 'Movies', 'subCategory': []},
];

extension on HttpServer {
  String get base => 'http://127.0.0.1:$port';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    // flutter_test's binding swaps HttpClient for a fake that 400s every
    // request; restore real sockets for the loopback test servers.
    HttpOverrides.global = null;
  });

  test('fallback_url takes over when the primary host is unreachable',
      () async {
    final hits = <_Hit>[];
    final live = await _startServer((req) async {
      hits.add(await _record(req));
      await _json(req, _categoryList);
    });
    addTearDown(() => live.close(force: true));
    // Reserve then release a port nothing listens on.
    final dead = await HttpServer.bind('127.0.0.1', 0);
    final deadPort = dead.port;
    await dead.close(force: true);

    final yaml = r'''
id: t.failover
name: Failover Source
base_url: http://127.0.0.1:DEAD
fallback_url: http://127.0.0.1:LIVE
categories:
  endpoint: /api/categories
  selector: $
  mapping:
    id: $.id
    name: $.name
'''
        .replaceAll('DEAD', deadPort.toString())
        .replaceAll('LIVE', live.port.toString());

    final categories = await _engine(yaml).getCategories();

    expect(categories.single.name, 'Movies',
        reason: 'request must succeed via fallback_url');
    expect(hits.single.path, '/api/categories');
  });

  test('legacy GET plugins keep replaceAll params and exact mapping',
      () async {
    final hits = <_Hit>[];
    final server = await _startServer((req) async {
      hits.add(await _record(req));
      if (req.uri.path == '/api/categories') {
        await _json(req, _categoryList);
      } else {
        await _json(req, {
          'posts': [
            {
              'id': 'm1',
              'title': 'Legacy Film',
              'type': 'singleVideo',
              'imageSm': 'img.jpg',
            },
          ],
        });
      }
    });
    addTearDown(() => server.close(force: true));

    final yaml = r'''
id: bdix.circleftp
name: Circle FTP
version: 2.0.0
type: rest-json
base_url: http://127.0.0.1:PORT
categories:
  endpoint: /api/categories
  selector: $
  mapping:
    id: $.id
    name: $.name
    children: $.subCategory
catalog:
  endpoint: /api/posts
  params:
    categoryExact: "{category_id}"
    page: "{page}"
    limit: 20
    order: desc
  selector: $.posts
  mapping:
    id: $.id
    title: $.title
    type: $.type
    poster: "{base_url}/uploads/{$.imageSm}"
search:
  endpoint: /api/posts
  params:
    s: "{query}"
  selector: $.posts
  mapping:
    id: $.id
    title: $.title
resolve:
  endpoint: /api/posts/{id}
  movie:
    link: $.content
'''.replaceAll('PORT', server.port.toString());

    final engine = _engine(yaml);

    final catalog = await engine.getCatalog(categoryId: '5', page: 2);
    final postHit = hits.firstWhere((h) => h.path == '/api/posts');
    expect(postHit.method, 'GET', reason: 'legacy plugins must stay GET');
    expect(postHit.query, contains('categoryExact=5'));
    expect(postHit.query, contains('page=2'));
    expect(catalog.single.title, 'Legacy Film');
    expect(catalog.single.posterUrl,
        'http://127.0.0.1:${server.port}/uploads/img.jpg');

    final categories = await engine.getCategories();
    expect(categories.single.name, 'Movies');

    final results = await engine.search('batman');
    final searchHit = hits.where((h) => h.path == '/api/posts').last;
    expect(searchHit.method, 'GET');
    expect(searchHit.query, contains('s=batman'));
    expect(results.single.title, 'Legacy Film');
  });

  test('getCategories() forwards categories.params as query parameters',
      () async {
    final hits = <_Hit>[];
    final server = await _startServer((req) async {
      hits.add(await _record(req));
      await _json(req, _categoryList);
    });
    addTearDown(() => server.close(force: true));

    final engine = _engine('''
id: t.catparams
name: Category Params Source
base_url: ${server.base}
categories:
  endpoint: /api/categories
  params:
    platform: web
    version: 2
  selector: \$
  mapping:
    id: \$.id
    name: \$.name
''');
    addTearDown(engine.close);

    final cats = await engine.getCategories();
    expect(cats.single.name, 'Movies');
    expect(hits.single.query, contains('platform=web'));
    expect(hits.single.query, contains('version=2'));
  });

  test('legacy single-GET resolve stays unchanged', () async {
    final hits = <_Hit>[];
    final server = await _startServer((req) async {
      hits.add(await _record(req));
      await _json(req, {
        'title': 'Solo Film',
        'type': 'singleVideo',
        'content': 'ftp://ftp7.circleftp.net/Horror/x.mkv',
      });
    });
    addTearDown(() => server.close(force: true));

    final yaml = '''
id: bdix.legacy
name: Legacy Resolve
base_url: ${server.base}
resolve:
  endpoint: /api/posts/{id}
  movie:
    link: \$.content
  series:
    seasons: \$.content
    season_name: \$.seasonName
    episodes: \$.episodes
    episode_title: \$.title
    episode_link: \$.link
''';

    final src = await _engine(yaml).resolve('42');
    expect(src.isMovie, isTrue);
    expect(src.directUrl, 'ftp://ftp7.circleftp.net/Horror/x.mkv');
    expect(src.headers, isEmpty,
        reason: 'no manifest headers declared -> empty map, unchanged');
    expect(hits, hasLength(1), reason: 'legacy resolve is one GET');
    expect(hits.single.path, '/api/posts/42');
  });
}
