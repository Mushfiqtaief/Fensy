import 'dart:convert';
import 'dart:io';

import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/engine/fensy_engine_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    HttpOverrides.global = null;
    AppLogger.instance.clear();
    FensyEngineBridge.instance.setDevDaemonUrl(null);
  });

  test('FensyEngineBridge loopback dev daemon transport forwards [RustEngine] logs to AppLogger',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      if (req.method == 'POST' && req.uri.path == '/invoke') {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        expect(decoded['op'], 'ping');
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'ok': true,
          'data': {'pong': true, 'version': '2.2.0-dev'},
          'error': null,
          'logs': [
            {
              'timestamp_ms': 1700000000000,
              'level': 'INFO',
              'tag': 'RustEngine',
              'message': 'Loopback dev daemon handled ping',
            }
          ],
        }));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    FensyEngineBridge.instance
        .setDevDaemonUrl('http://127.0.0.1:${server.port}');
    final res = await FensyEngineBridge.instance.invokeAsync({'op': 'ping'});
    expect(res, isNotNull);
    expect(res!.ok, isTrue);
    expect(res.data?['version'], '2.2.0-dev');

    final rustLogs =
        AppLogger.instance.logs.where((l) => l.tag == 'RustEngine').toList();
    expect(rustLogs, isNotEmpty);
    expect(
      rustLogs.any((l) => l.message.contains('Loopback dev daemon handled ping')),
      isTrue,
    );
  });

  test('FensyEngineBridge native FFI executes ping, batch embeddings, and unpack_database',
      () async {
    if (!FensyEngineBridge.instance.isNativeAvailable) {
      return;
    }

    final ping = FensyEngineBridge.instance.invokeSync({'op': 'ping'});
    expect(ping, isNotNull);
    expect(ping!.ok, isTrue);
    expect(ping.data?['pong'], isTrue);

    final embeddings =
        await FensyEngineBridge.instance.computeBatchEmbeddings([
      {
        'id': '1',
        'title': 'Interstellar (2014)',
        'synopsis': 'Space wormhole exploration',
        'genres': 'Sci-Fi',
        'category': 'Movies',
      },
      {
        'id': '2',
        'title': 'The Dark Knight (2008)',
        'synopsis': 'Gotham vigilante thriller',
        'genres': 'Action',
        'category': 'Movies',
      },
    ]);
    expect(embeddings, isNotNull);
    expect(embeddings, hasLength(2));
    expect(base64.decode(embeddings!.first), hasLength(256));

    final tmp = Directory.systemTemp.createTempSync('fensy_bridge_unpack_');
    addTearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final rawSqlite = <int>[
      ...'SQLite format 3\x00'.codeUnits,
      ...List<int>.filled(2048, 0),
    ];
    final gzPath = '${tmp.path}${Platform.pathSeparator}test.db.gz';
    final outPath = '${tmp.path}${Platform.pathSeparator}test.db';
    File(gzPath).writeAsBytesSync(gzip.encode(rawSqlite));

    final unpacked = await FensyEngineBridge.instance.unpackDatabase(
      inputPath: gzPath,
      outputPath: outPath,
    );
    expect(unpacked, isNotNull);
    expect(unpacked!.sizeBytes, rawSqlite.length);
    expect(unpacked.sha256Compressed.length, 64);
    expect(File(outPath).existsSync(), isTrue);
    expect(File(outPath).lengthSync(), rawSqlite.length);
  });
}
