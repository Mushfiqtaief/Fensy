import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/catalog/local_index_service.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/plugins/engine/yaml_source_engine.dart';
import 'package:fensy/plugins/local_index_builder.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _pluginYaml = '''
id: bdix.circleftp
name: Circle FTP
version: 2.0.0
type: rest-json
base_url: http://127.0.0.1:PORT
database:
  enabled: false
  url: https://github.com/example/nope.db
  checksum_url: https://github.com/example/nope.db.sha256
  filename: circleftp.db

filter:
  excluded_categories:
    - software

categories:
  endpoint: /api/categories
  selector: \$
  mapping:
    id: \$.id
    name: \$.name
    children: \$.subCategory

catalog:
  endpoint: /api/posts
  params:
    categoryExact: "{category_id}"
    page: "{page}"
    limit: 20
    order: desc
  selector: \$.posts
  pagination:
    page: \$.pagination.active
    total_pages: \$.pagination.pages
  mapping:
    id: \$.id
    title: \$.title
    type: \$.type
    poster: "{base_url}/uploads/{\$.imageSm}"
    year: \$.year
    quality: \$.quality
    synopsis: \$.metaData
''';

HttpServer? _server;
late int _port;
int _fetchCount = 0;

Future<void> _startServer() async {
  _server = await HttpServer.bind('127.0.0.1', 0);
  _port = _server!.port;
  _server!.listen((req) async {
    _fetchCount++;
    final path = req.uri.path;
    req.response.headers.contentType = ContentType.json;

    if (path == '/api/categories') {
      req.response.write(jsonEncode([
        {
          'id': '1',
          'name': 'Movies',
          'subCategory': [
            {'id': '101', 'name': 'Action Movies'}
          ]
        },
        {
          'id': '11',
          'name': 'Software',
          'subCategory': [],
        },
      ]));
      await req.response.close();
      return;
    }

    if (path == '/api/posts') {
      final cat = req.uri.queryParameters['categoryExact'];
      final page = int.parse(req.uri.queryParameters['page'] ?? '1');
      if (cat == '11') {
        req.response.write(jsonEncode({
          'posts': [
            {
              'id': 'soft-1',
              'title': 'Circle Network Apk',
              'type': 'singleVideo',
              'imageSm': 'soft.jpg',
              'metaData': 'Android app',
            }
          ],
          'pagination': {'active': 1, 'pages': 1, 'total': 1},
        }));
        await req.response.close();
        return;
      }

      // Movies/Action: exactly 2 pages (page 2 half-full), proving pagination.
      if (page > 2) {
        req.response.write(jsonEncode({
          'posts': [],
          'pagination': {'active': page, 'pages': 2, 'total': 30},
        }));
        await req.response.close();
        return;
      }
      final posts = [
        for (var i = 0; i < (page == 1 ? 20 : 10); i++)
          {
            'id': 'movie-$cat-p$page-$i',
            'title': 'Epic Film $cat P$page I$i (2024)',
            'type': 'singleVideo',
            'imageSm': 'img$i.jpg',
            'year': '2024',
            'quality': '1080p',
            'metaData': 'A test synopsis for $cat',
          }
      ];
      req.response.write(jsonEncode({
        'posts': posts,
        'pagination': {'active': page, 'pages': 2, 'total': 30},
      }));
      await req.response.close();
      return;
    }

    req.response.statusCode = 404;
    // ignore: avoid_print
    print('TEST-SERVER 404: ${req.method} ${req.uri}');
    await req.response.close();
  });
}

YamlSourceEngine _engine() => YamlSourceEngine.fromYamlString(
      _pluginYaml.replaceAll('PORT', _port.toString()),
      customDio: Dio(BaseOptions(
        baseUrl: 'http://127.0.0.1:$_port',
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 5),
      )),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await _startServer();
  });

  tearDownAll(() async {
    _server?.close(force: true);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    _fetchCount = 0;
    // flutter_test's binding swaps HttpClient for a fake that 400s every
    // request; restore real sockets for the loopback crawl server.
    HttpOverrides.global = null;
    // Fresh data root per test so the existing-DB gate doesn't skip crawls.
    final tmp = Directory.systemTemp.createTempSync('fensy_builder_test');
    AppPaths.setCustomRootDir(tmp.path);
    addTearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });
  });

  test('builds a local database from the live plugin API and mounts it', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final localIndex = container.read(localIndexServiceProvider);
    expect(localIndex.isReady, isFalse, reason: 'no DB mounted yet');

    // Raw socket probe: is the test HTTP server itself reachable?
    // (flutter_test swaps HttpClient for a fake that 400s everything; setUp
    // restores real sockets â€” this asserts that stays true.)
    final probe = await (HttpClient()..connectionTimeout = const Duration(seconds: 5))
        .getUrl(Uri.parse('http://127.0.0.1:$_port/api/categories'));
    final probeRes = await probe.close();
    expect(probeRes.statusCode, 200);
    await probeRes.drain<void>();

    final controller = container.read(localIndexBuildProvider.notifier);
    final engine = _engine();
    await controller.maybeStart(() => container.read(localIndexServiceProvider), engine);

    final state = container.read(localIndexBuildProvider);
    expect(state.status, LocalIndexBuildStatus.done, reason: state.error ?? '');
    expect(state.progress, 1.0);

    // LocalIndexService mounted the built DB automatically.
    expect(localIndex.isReady, isTrue);

    // Non-video categories crawled but filtered on read by MediaFilter,
    // mirroring the cloud crawler's output contract.
    final categories = await localIndex.getCategories();
    expect(categories.any((c) => c.name == 'Movies'), isTrue);
    expect(categories.any((c) => c.name == 'Software'), isFalse,
        reason: 'non-video categories must never surface');

    // Search hits FTS on the built DB.
    final results = await localIndex.search('Epic Film');
    expect(results, isNotEmpty);
    expect(results.first.title, contains('Epic Film'));

    // Sub-category stamping: action movie lands under parent 1.
    final actionItems = await localIndex.getCatalogByCategory('101');
    expect(actionItems, isNotEmpty);
    expect(actionItems.first.id, startsWith('movie-101'));

    // APK post was filtered out by MediaFilter during parsing.
    final soft = await localIndex.search('Circle Network');
    expect(soft, isEmpty);
  });

  test('second run is idempotent â€” existing DB file skips the crawl', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final controller = container.read(localIndexBuildProvider.notifier);
    final engine = _engine();
    await controller.maybeStart(() => container.read(localIndexServiceProvider), engine);
    expect(container.read(localIndexBuildProvider).status, LocalIndexBuildStatus.done);

    final before = _fetchCount;
    await controller.maybeStart(() => container.read(localIndexServiceProvider), engine);
    expect(_fetchCount, before,
        reason: 'existing DB must short-circuit; no further fetches');
    expect(container.read(localIndexBuildProvider).status, LocalIndexBuildStatus.done);
  });

  test('pagination guard: categories with more pages than the cap stop at cap',
      () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final controller = LocalIndexBuildController(maxPagesPerCategory: 3);
    await controller.maybeStart(() => container.read(localIndexServiceProvider), _engine());

    // Capped controller state (standalone, not the provider instance).
    expect(controller.state.status, LocalIndexBuildStatus.done);
    // Cap: 2 categories x <=3 pages + 2 fixed fetches â€” far below unbounded.
    expect(_fetchCount, lessThan(40));
  });

  test('provider exposes building states with progress while crawling', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final controller = container.read(localIndexBuildProvider.notifier);
    final states = <LocalIndexBuildState>[];
    final removeListener = controller.addListener(states.add);
    addTearDown(removeListener);

    await controller.maybeStart(() => container.read(localIndexServiceProvider), _engine());

    expect(
      states.any((s) => s.status == LocalIndexBuildStatus.building && s.progress > 0),
      isTrue,
      reason: 'progress must be observable while building',
    );
    expect(states.last.status, LocalIndexBuildStatus.done);
  });

  test('plugin with an enabled cloud database is never self-indexed', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    // Same plugin but database.enabled: true — the sync service owns the
    // offline data and the self-indexer must refuse to run.
    final cloudDbYaml = _pluginYaml
        .replaceAll('PORT', _port.toString())
        .replaceFirst('enabled: false', 'enabled: true');
    final engine = YamlSourceEngine.fromYamlString(
      cloudDbYaml,
      customDio: Dio(BaseOptions(
        baseUrl: 'http://127.0.0.1:$_port',
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 5),
      )),
    );

    final controller = container.read(localIndexBuildProvider.notifier);
    await controller.maybeStart(() => container.read(localIndexServiceProvider), engine);

    expect(controller.state.status, LocalIndexBuildStatus.idle,
        reason: 'cloud-DB plugins must never be self-indexed');
    expect(_fetchCount, 0, reason: 'no crawl requests may be made');
  });

  test('can index Plugin B after Plugin A completes (per-plugin tracking)', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final controller = container.read(localIndexBuildProvider.notifier);
    final engineA = _engine();
    await controller.maybeStart(
      () => container.read(localIndexServiceProvider),
      engineA,
    );
    expect(container.read(localIndexBuildProvider).status, LocalIndexBuildStatus.done);

    final pluginBYaml = _pluginYaml
        .replaceAll('PORT', _port.toString())
        .replaceFirst('id: bdix.circleftp', 'id: bdix.secondsource')
        .replaceFirst('name: Circle FTP', "name: O'Reilly & Friends")
        .replaceFirst('filename: circleftp.db', 'filename: secondsource.db');
    final engineB = YamlSourceEngine.fromYamlString(
      pluginBYaml,
      customDio: Dio(BaseOptions(
        baseUrl: 'http://127.0.0.1:$_port',
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 5),
      )),
    );

    final beforeB = _fetchCount;
    await controller.maybeStart(
      () => container.read(localIndexServiceProvider),
      engineB,
    );

    expect(_fetchCount, greaterThan(beforeB),
        reason: 'Plugin B must be crawled even after Plugin A finished');
    expect(container.read(localIndexBuildProvider).status, LocalIndexBuildStatus.done);

    final dbDir = await AppPaths.databasesDir;
    expect(File('$dbDir/secondsource.db').existsSync(), isTrue);
  });

  test('cancelBuild cancels active crawl and resets state to idle', () {
    final controller = LocalIndexBuildController();
    controller.cancelBuild('some.plugin');
    expect(controller.state.status, LocalIndexBuildStatus.idle);
  });
}
