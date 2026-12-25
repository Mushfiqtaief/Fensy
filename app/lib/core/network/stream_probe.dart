import 'dart:async';
import 'package:dio/dio.dart';

import 'package:fensy/core/network/proxied_client.dart';

/// Outcome of a lightweight pre-flight check on a stream URL.
enum StreamProbeResult {
  /// Server answered with a media byte range.
  ok,

  /// 404/410 — the upstream file is gone.
  notFound,

  /// Server redirected somewhere else (typically the provider's web portal when
  /// the BDIX peering check fails), so libmpv would read an HTML page.
  redirected,

  /// Server answered with `text/html` instead of a media type.
  htmlResponse,

  /// Proxy node or upstream timed out.
  timeout,

  /// Anything else.
  failed,
}

extension StreamProbeMessage on StreamProbeResult {
  bool get isPlayable => this == StreamProbeResult.ok;

  /// User-facing explanation; null when the probe succeeded.
  String? get userMessage => switch (this) {
        StreamProbeResult.ok => null,
        StreamProbeResult.notFound =>
          'The file no longer exists on the server (HTTP 404).',
        StreamProbeResult.redirected =>
          'The source redirected to its web page instead of serving the video. '
              'Your proxy node is probably not peered with the media server — '
              'switch nodes under Settings > Proxies and retry.',
        StreamProbeResult.htmlResponse =>
          'The source returned a web page instead of a video. '
              'Your proxy node is probably not peered with the media server.',
        StreamProbeResult.timeout =>
          'The media server timed out. Switch proxy nodes under '
              'Settings > Proxies and retry.',
        StreamProbeResult.failed =>
          'The media server did not return a playable video stream.',
      };
}

/// Cheap `Range: bytes=0-0` probe so playback fails with an explanation
/// instead of handing an HTML portal page to libmpv.
///
/// The probe only reads headers: it never downloads the body, and redirects
/// are reported, never followed, so a portal page cannot masquerade as media.
class StreamProbe {
  const StreamProbe(this._dio);

  final Dio _dio;
  static StreamProbe? _shared;

  /// Builds a probe that shares the app's proxy routing rules.
  factory StreamProbe.proxied() => _shared ??= StreamProbe(createProxiedDio());

  static const Duration defaultTimeout = Duration(seconds: 12);

  Future<StreamProbeResult> probe(
    String url, {
    Map<String, String>? headers,
    Duration timeout = defaultTimeout,
  }) async {
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      // Local file or unsupported scheme: nothing to probe.
      return StreamProbeResult.ok;
    }

    try {
      final response = await _dio.get<ResponseBody>(
        url,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (_) => true,
          connectTimeout: timeout,
          receiveTimeout: timeout,
          sendTimeout: timeout,
          extra: const {'skip_retry': true},
          headers: {
            'Range': 'bytes=0-0',
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
            'Accept-Encoding': 'identity',
            ...?headers,
          },
        ),
      );

      try {
        final status = response.statusCode ?? 0;
        if (status >= 300 && status < 400) return StreamProbeResult.redirected;
        if (status == 404 || status == 410) return StreamProbeResult.notFound;
        if (status == 401 || status == 403) return StreamProbeResult.failed;
        if (status < 200 || status >= 300) return StreamProbeResult.failed;

        final contentType =
            response.headers.value(Headers.contentTypeHeader)?.toLowerCase() ?? '';
        if (contentType.startsWith('text/html') ||
            contentType.startsWith('application/xhtml')) {
          return StreamProbeResult.htmlResponse;
        }

        return StreamProbeResult.ok;
      } finally {
        final sub = response.data?.stream.listen((_) {});
        unawaited(sub?.cancel().catchError((_) {}));
      }
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.receiveTimeout ||
          e.type == DioExceptionType.sendTimeout) {
        return StreamProbeResult.timeout;
      }
      return StreamProbeResult.failed;
    } catch (_) {
      return StreamProbeResult.failed;
    }
  }
}
