import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/views/downloads/downloads_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestDirectHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('DownloadTask serialization and state properties', () {
    final task = DownloadTask(
      id: 'task-101',
      title: 'Bulbuli - Coke Studio Bangla',
      url: 'http://example.com/bulbuli.mp4',
      pluginName: 'CircleFTP',
      progress: 0.75,
      downloadedBytes: 75 * 1024 * 1024,
      totalBytes: 100 * 1024 * 1024,
      speedBytesPerSec: 2 * 1024 * 1024,
      status: DownloadStatus.downloading,
      localFilePath: '/storage/downloads/bulbuli.mp4',
      headers: const {
        'User-Agent': 'FensyTest/1.0',
        'Cookie': 'session=abc123xyz',
      },
    );

    expect(task.isDownloading, isTrue);
    expect(task.isCompleted, isFalse);
    expect(task.isPaused, isFalse);
    expect(task.headers?['User-Agent'], equals('FensyTest/1.0'));

    final json = task.toJson();
    final restored = DownloadTask.fromJson(json);

    expect(restored.id, equals('task-101'));
    expect(restored.title, equals('Bulbuli - Coke Studio Bangla'));
    expect(restored.url, equals('http://example.com/bulbuli.mp4'));
    expect(restored.progress, equals(0.75));
    expect(restored.status, equals(DownloadStatus.downloading));
    expect(restored.headers?['User-Agent'], equals('FensyTest/1.0'));
    expect(restored.headers?['Cookie'], equals('session=abc123xyz'));
  });

  test('DownloadsNotifier manages and queries download states', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);

    final notifier = container.read(downloadsProvider.notifier);

    notifier.addTask(
      const DownloadTask(
        id: 'item-1',
        title: 'Movie 1',
        url: 'http://example.com/1.mp4',
        pluginName: 'CircleFTP',
        status: DownloadStatus.completed,
      ),
    );

    expect(notifier.isDownloaded('item-1'), isTrue);
    expect(notifier.isDownloaded('item-2'), isFalse);
    expect(notifier.getTask('item-1')?.title, equals('Movie 1'));

    await notifier.cancelTask('item-1');
    expect(notifier.isDownloaded('item-1'), isFalse);
  });

  test('4-thread download retries transient chunk failure and completes merge cleanly', () async {
    final tmp = Directory.systemTemp.createTempSync('fensy_dl_merge_test_');
    AppPaths.setCustomRootDir(tmp.path);
    addTearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final total = 9 * 1024 * 1024;
    var chunk0Calls = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      final range = req.headers.value('range');
      int start = 0;
      int end = total - 1;
      if (range != null && range.startsWith('bytes=')) {
        final parts = range.substring(6).split('-');
        start = int.parse(parts[0]);
        if (parts[1].isNotEmpty) end = int.parse(parts[1]);
      }

      // Fail first chunk-0 body request (not the 0-1024 probe) with transient 502
      if (start == 0 && end > 1024) {
        chunk0Calls++;
        if (chunk0Calls == 1) {
          req.response.statusCode = 502;
          await req.response.close();
          return;
        }
      }

      final len = end - start + 1;
      req.response.statusCode = 206;
      req.response.headers.set('content-range', 'bytes $start-$end/$total');
      req.response.headers.set('content-length', len.toString());
      req.response.add(List<int>.filled(len, (start % 251) + 1));
      await req.response.close();
    });

    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = _TestDirectHttpOverrides();
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final dio = Dio();
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => HttpClient(),
    );
    final notifier = DownloadsNotifier(customDio: dio);
    await notifier.startDownload(
      id: 'spider-1',
      mediaId: 'spider',
      title: 'Spiderman 2002',
      url: 'http://127.0.0.1:${server.port}/spider.mp4',
      pluginName: 'Circle FTP',
      pluginId: 'bdix.circleftp',
    );

    for (int i = 0; i < 200; i++) {
      await Future.delayed(const Duration(milliseconds: 100));
      final t = notifier.getTask('spider-1');
      if (t != null && (t.isCompleted || t.isFailed)) break;
    }

    final task = notifier.getTask('spider-1')!;
    expect(task.isCompleted, isTrue, reason: 'error=${task.error}');
    expect(task.pluginId, 'bdix.circleftp');
    expect(File(task.localFilePath!).existsSync(), isTrue);
    expect(File(task.localFilePath!).lengthSync(), total);
    expect(File('${task.localFilePath!}.part0').existsSync(), isFalse);
    expect(File('${task.localFilePath!}.merging').existsSync(), isFalse);

    await notifier.cancelTask('spider-1');
    expect(File(task.localFilePath!).existsSync(), isFalse);
  });

  test('DownloadsNotifier queues season batches and caps active downloads to kMaxConcurrentDownloads', () async {
    final tmp = Directory.systemTemp.createTempSync('fensy_dl_queue_test_');
    AppPaths.setCustomRootDir(tmp.path);
    addTearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    final activePaths = <String>{};
    var maxObservedConcurrent = 0;
    final gates = <Completer<void>>[];

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      final key = req.uri.path;
      // Only gate body GETs (skip the range probe 0-1024)
      final isProbe = req.headers.value('range') == 'bytes=0-1024';
      if (isProbe) {
        req.response.statusCode = 200;
        req.response.headers.set('content-length', '1024');
        req.response.add(List<int>.filled(1024, 0x22));
        await req.response.close();
        return;
      }

      activePaths.add(key);
      if (activePaths.length > maxObservedConcurrent) {
        maxObservedConcurrent = activePaths.length;
      }
      final gate = Completer<void>();
      gates.add(gate);
      await gate.future;
      activePaths.remove(key);
      req.response.statusCode = 200;
      req.response.headers.set('content-length', '1024');
      req.response.add(List<int>.filled(1024, 0x33));
      await req.response.close();
    });

    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = _TestDirectHttpOverrides();
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final dio = Dio();
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => HttpClient(),
    );
    final notifier = DownloadsNotifier(customDio: dio);
    addTearDown(notifier.dispose);

    // Queue 5 episodes from a series simultaneously
    for (int ep = 1; ep <= 5; ep++) {
      await notifier.startDownload(
        id: 'jjk-ep-$ep',
        mediaId: 'jjk',
        mediaTitle: 'Jujutsu Kaisen',
        title: 'Jujutsu Kaisen - S1E$ep',
        url: 'http://127.0.0.1:${server.port}/ep$ep.mp4',
        pluginName: 'Circle FTP',
      );
    }

    // Wait briefly for first kMaxConcurrentDownloads probes to enter body gate
    for (int i = 0; i < 40 && gates.length < DownloadsNotifier.kMaxConcurrentDownloads; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }

    final statesNow = [for (int ep = 1; ep <= 5; ep++) notifier.getTask('jjk-ep-$ep')!];
    expect(
      statesNow.where((t) => t.isDownloading).length,
      lessThanOrEqualTo(DownloadsNotifier.kMaxConcurrentDownloads),
    );
    expect(
      statesNow.where((t) => t.isQueued).length,
      5 - DownloadsNotifier.kMaxConcurrentDownloads,
    );

    // Release active downloads iteratively until all 5 complete
    int guard = 0;
    while (guard++ < 400 &&
        statesNow.any((t) => !notifier.getTask(t.id)!.isCompleted)) {
      if (gates.isNotEmpty) {
        final g = gates.removeAt(0);
        if (!g.isCompleted) g.complete();
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (maxObservedConcurrent > DownloadsNotifier.kMaxConcurrentDownloads) break;
    }

    expect(
      maxObservedConcurrent,
      lessThanOrEqualTo(DownloadsNotifier.kMaxConcurrentDownloads),
    );
    for (int ep = 1; ep <= 5; ep++) {
      expect(notifier.getTask('jjk-ep-$ep')!.isCompleted, isTrue);
    }
  });
}
