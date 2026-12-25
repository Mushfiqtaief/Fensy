import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/network/stream_probe.dart';

/// Adapter that answers with a canned status/body without touching the network.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter({
    required this.statusCode,
    this.contentType = 'video/mp4',
    this.location,
    this.throwTimeout = false,
  });

  final int statusCode;
  final String contentType;
  final String? location;
  final bool throwTimeout;
  int calls = 0;
  RequestOptions? lastOptions;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    calls++;
    lastOptions = options;
    if (throwTimeout) {
      throw DioException(
        requestOptions: options,
        type: DioExceptionType.receiveTimeout,
      );
    }
    return ResponseBody.fromString(
      '',
      statusCode,
      headers: {
        Headers.contentTypeHeader: [contentType],
        if (location != null) 'location': [location!],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

StreamProbe _probeWith(_FakeAdapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'http://ftp.example.test'));
  dio.httpClientAdapter = adapter;
  return StreamProbe(dio);
}

void main() {
  group('StreamProbe', () {
    test('reports ok for a media range response and sends Range header',
        () async {
      final adapter = _FakeAdapter(statusCode: 206, contentType: 'video/mp4');
      final result = await _probeWith(adapter).probe('http://ftp.example.test/a.mp4');

      expect(result, StreamProbeResult.ok);
      expect(result.isPlayable, isTrue);
      expect(result.userMessage, isNull);
      expect(adapter.lastOptions?.headers['Range'], 'bytes=0-0');
      expect(adapter.lastOptions?.followRedirects, isFalse);
    });

    test('reports notFound for HTTP 404', () async {
      final result = await _probeWith(_FakeAdapter(statusCode: 404))
          .probe('http://ftp.example.test/missing.mp4');

      expect(result, StreamProbeResult.notFound);
      expect(result.isPlayable, isFalse);
      expect(result.userMessage, contains('404'));
    });

    test('reports redirected when the portal answers with a 3xx', () async {
      final result = await _probeWith(
        _FakeAdapter(
          statusCode: 301,
          contentType: 'text/html',
          location: 'https://circleftp.net/',
        ),
      ).probe('http://ftp.example.test/film.mkv');

      expect(result, StreamProbeResult.redirected);
      expect(result.userMessage, contains('proxy node'));
    });

    test('reports htmlResponse when a 200 serves a web page', () async {
      final result = await _probeWith(
        _FakeAdapter(statusCode: 200, contentType: 'text/html; charset=utf-8'),
      ).probe('http://ftp.example.test/film.mkv');

      expect(result, StreamProbeResult.htmlResponse);
      expect(result.isPlayable, isFalse);
    });

    test('reports timeout for a receive timeout', () async {
      final result = await _probeWith(_FakeAdapter(statusCode: 200, throwTimeout: true))
          .probe('http://ftp.example.test/film.mkv');

      expect(result, StreamProbeResult.timeout);
      expect(result.userMessage, contains('Settings > Proxies'));
    });

    test('treats local file paths as playable without a request', () async {
      final adapter = _FakeAdapter(statusCode: 500);
      final result = await _probeWith(adapter).probe(r'C:\media\film.mkv');

      expect(result, StreamProbeResult.ok);
      expect(adapter.calls, 0);
    });

    test('every failure message is non-empty and actionable', () {
      for (final result in StreamProbeResult.values) {
        if (result == StreamProbeResult.ok) continue;
        final message = result.userMessage;
        expect(message, isNotNull, reason: '$result needs a message');
        expect(message!.length, greaterThan(20), reason: '$result too vague');
      }
    });
  });
}
