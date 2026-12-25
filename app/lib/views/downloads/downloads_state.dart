import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';

enum DownloadStatus { queued, downloading, paused, completed, failed }

class DownloadTask {
  const DownloadTask({
    required this.id,
    this.mediaId,
    this.mediaTitle,
    this.mediaType = MediaType.movie,
    this.seasonNum,
    this.episodeNum,
    this.episodeTitle,
    required this.title,
    this.url = '',
    this.pluginName = '',
    this.pluginId,
    this.posterUrl,
    this.bannerUrl,
    this.duration,
    this.progress = 0.0,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.speedBytesPerSec = 0,
    this.status = DownloadStatus.downloading,
    this.localFilePath,
    this.localThumbnailPath,
    this.error,
    DateTime? createdAt,
    this.headers,
  }) : createdAt = createdAt ?? const _DefaultDateTime();

  final String id;
  final String? mediaId;
  final String? mediaTitle;
  final MediaType mediaType;
  final int? seasonNum;
  final int? episodeNum;
  final String? episodeTitle;
  final String title;
  final String url;
  final String pluginName;
  final String? pluginId;
  final String? posterUrl;
  final String? bannerUrl;
  final String? duration;
  final double progress;
  final int downloadedBytes;
  final int totalBytes;
  final int speedBytesPerSec;
  final DownloadStatus status;
  final String? localFilePath;
  final String? localThumbnailPath;
  final String? error;
  final DateTime createdAt;
  final Map<String, String>? headers;

  String get canonicalMediaId {
    if (mediaId != null && mediaId!.isNotEmpty) {
      return mediaId!;
    }
    return WatchHistoryItem.extractBaseMediaId(id);
  }

  /// Finds the task that represents [mediaId] (optionally a specific episode).
  ///
  /// Task ids embed the stream URL hash, so UI lookups by `widget.item.id`
  /// never match; matching must go through canonicalMediaId (+ season/episode
  /// when the media is a series).
  static DownloadTask? findFor(
    List<DownloadTask> tasks, {
    required String mediaId,
    int? seasonNum,
    int? episodeNum,
  }) {
    for (final t in tasks) {
      if (t.canonicalMediaId != mediaId) continue;
      if (t.seasonNum == null && t.episodeNum == null) return t;
      if (t.seasonNum == seasonNum && t.episodeNum == episodeNum) return t;
    }
    return null;
  }

  /// Finds a task by its remote URL (exact match either direction).
  static DownloadTask? byUrl(List<DownloadTask> tasks, String url) {
    if (url.isEmpty) return null;
    return tasks
        .where((t) => t.url == url || t.localFilePath == url)
        .firstOrNull;
  }

  bool get isQueued => status == DownloadStatus.queued;
  bool get isPaused => status == DownloadStatus.paused;
  bool get isCompleted => status == DownloadStatus.completed;
  bool get isDownloading => status == DownloadStatus.downloading;
  bool get isFailed => status == DownloadStatus.failed;

  DownloadTask copyWith({
    String? id,
    String? mediaId,
    String? mediaTitle,
    MediaType? mediaType,
    int? seasonNum,
    int? episodeNum,
    String? episodeTitle,
    String? title,
    String? url,
    String? pluginName,
    String? pluginId,
    String? posterUrl,
    String? bannerUrl,
    String? duration,
    double? progress,
    int? downloadedBytes,
    int? totalBytes,
    int? speedBytesPerSec,
    DownloadStatus? status,
    String? localFilePath,
    String? localThumbnailPath,
    String? error,
    DateTime? createdAt,
    Map<String, String>? headers,
  }) {
    return DownloadTask(
      id: id ?? this.id,
      mediaId: mediaId ?? this.mediaId,
      mediaTitle: mediaTitle ?? this.mediaTitle,
      mediaType: mediaType ?? this.mediaType,
      seasonNum: seasonNum ?? this.seasonNum,
      episodeNum: episodeNum ?? this.episodeNum,
      episodeTitle: episodeTitle ?? this.episodeTitle,
      title: title ?? this.title,
      url: url ?? this.url,
      pluginName: pluginName ?? this.pluginName,
      pluginId: pluginId ?? this.pluginId,
      posterUrl: posterUrl ?? this.posterUrl,
      bannerUrl: bannerUrl ?? this.bannerUrl,
      duration: duration ?? this.duration,
      progress: progress ?? this.progress,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      speedBytesPerSec: speedBytesPerSec ?? this.speedBytesPerSec,
      status: status ?? this.status,
      localFilePath: localFilePath ?? this.localFilePath,
      localThumbnailPath: localThumbnailPath ?? this.localThumbnailPath,
      error: error ?? this.error,
      createdAt: createdAt ?? this.createdAt,
      headers: headers ?? this.headers,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'mediaId': mediaId,
      'mediaTitle': mediaTitle,
      'mediaType': mediaType.name,
      'seasonNum': seasonNum,
      'episodeNum': episodeNum,
      'episodeTitle': episodeTitle,
      'title': title,
      'url': url,
      'pluginName': pluginName,
      'pluginId': pluginId,
      'posterUrl': posterUrl,
      'bannerUrl': bannerUrl,
      'duration': duration,
      'progress': progress,
      'downloadedBytes': downloadedBytes,
      'totalBytes': totalBytes,
      'speedBytesPerSec': speedBytesPerSec,
      'status': status.name,
      'localFilePath': localFilePath,
      'localThumbnailPath': localThumbnailPath,
      'error': error,
      'createdAt': createdAt.toIso8601String(),
      if (headers != null && headers!.isNotEmpty) 'headers': headers,
    };
  }

  factory DownloadTask.fromJson(Map<String, dynamic> json) {
    return DownloadTask(
      id: json['id'] as String? ?? '',
      mediaId: json['mediaId'] as String?,
      mediaTitle: json['mediaTitle'] as String?,
      mediaType: json['mediaType'] != null
          ? MediaItem.parseType(json['mediaType'] as String?)
          : MediaType.movie,
      seasonNum: json['seasonNum'] as int?,
      episodeNum: json['episodeNum'] as int?,
      episodeTitle: json['episodeTitle'] as String?,
      title: json['title'] as String? ?? '',
      url: json['url'] as String? ?? '',
      pluginName: json['pluginName'] as String? ?? '',
      pluginId: json['pluginId'] as String?,
      posterUrl: json['posterUrl'] as String?,
      bannerUrl: json['bannerUrl'] as String?,
      duration: json['duration'] as String?,
      progress: (json['progress'] as num?)?.toDouble() ?? 0.0,
      downloadedBytes: json['downloadedBytes'] as int? ?? 0,
      totalBytes: json['totalBytes'] as int? ?? 0,
      speedBytesPerSec: json['speedBytesPerSec'] as int? ?? 0,
      status: DownloadStatus.values.firstWhere(
        (s) => s.name == json['status'],
        orElse: () => DownloadStatus.downloading,
      ),
      localFilePath: json['localFilePath'] as String?,
      localThumbnailPath: json['localThumbnailPath'] as String?,
      error: json['error'] as String?,
      createdAt: DateTime.tryParse(json['createdAt'] as String? ?? '') ?? DateTime.now(),
      headers: (json['headers'] as Map?)?.map(
        (k, v) => MapEntry(k.toString(), v.toString()),
      ),
    );
  }
}

class _DefaultDateTime implements DateTime {
  const _DefaultDateTime();

  static final DateTime _captured = DateTime.now();
  DateTime get _now => _captured;

  @override
  bool isAfter(DateTime other) => _now.isAfter(other);
  @override
  bool isBefore(DateTime other) => _now.isBefore(other);
  @override
  bool isAtSameMomentAs(DateTime other) => _now.isAtSameMomentAs(other);
  @override
  int compareTo(DateTime other) => _now.compareTo(other);
  @override
  int get millisecondsSinceEpoch => _now.millisecondsSinceEpoch;
  @override
  int get microsecondsSinceEpoch => _now.microsecondsSinceEpoch;
  @override
  String get timeZoneName => _now.timeZoneName;
  @override
  Duration get timeZoneOffset => _now.timeZoneOffset;
  @override
  int get year => _now.year;
  @override
  int get month => _now.month;
  @override
  int get day => _now.day;
  @override
  int get hour => _now.hour;
  @override
  int get minute => _now.minute;
  @override
  int get second => _now.second;
  @override
  int get millisecond => _now.millisecond;
  @override
  int get microsecond => _now.microsecond;
  @override
  int get weekday => _now.weekday;
  @override
  DateTime toUtc() => _now.toUtc();
  @override
  DateTime toLocal() => _now.toLocal();
  @override
  String toIso8601String() => _now.toIso8601String();
  @override
  DateTime add(Duration duration) => _now.add(duration);
  @override
  DateTime subtract(Duration duration) => _now.subtract(duration);
  @override
  Duration difference(DateTime other) => _now.difference(other);
  @override
  bool get isUtc => _now.isUtc;
}

String formatTransferSpeed(int bytesPerSec) {
  if (bytesPerSec <= 0) return '0.0 KB/s';
  if (bytesPerSec < 1024) {
    return '$bytesPerSec B/s';
  } else if (bytesPerSec < 1024 * 1024) {
    final kb = bytesPerSec / 1024;
    return '${kb.toStringAsFixed(1)} KB/s';
  } else {
    final mb = bytesPerSec / (1024 * 1024);
    return '${mb.toStringAsFixed(1)} MB/s';
  }
}

class SpeedTracker {
  final List<({DateTime time, int bytes})> _samples = [];
  int _lastCalculatedSpeed = 0;

  void addSample(int bytes) {
    final now = DateTime.now();
    _samples.add((time: now, bytes: bytes));
    _samples.removeWhere((s) => now.difference(s.time).inMilliseconds > 2000);
  }

  int get currentSpeed {
    if (_samples.isEmpty ||
        DateTime.now().difference(_samples.last.time).inMilliseconds > 1500) {
      _lastCalculatedSpeed = 0;
      return 0;
    }
    if (_samples.length < 2) return _lastCalculatedSpeed;
    final first = _samples.first;
    final last = _samples.last;
    final ms = last.time.difference(first.time).inMilliseconds;
    if (ms >= 400) {
      final bytesDiff = last.bytes - first.bytes;
      if (bytesDiff >= 0) {
        _lastCalculatedSpeed = (bytesDiff * 1000 ~/ ms).clamp(0, 500000000);
      }
    }
    return _lastCalculatedSpeed;
  }
}

class DownloadsNotifier extends StateNotifier<List<DownloadTask>> {
  DownloadsNotifier({Dio? customDio})
      : _dio = customDio ?? createProxiedDio(maxConnectionsPerHost: 32),
        super([]) {
    _initFuture = _loadFromPrefs();
  }

  Future<void>? _initFuture;
  final Dio _dio;
  final Map<String, CancelToken> _cancelTokens = {};
  final Set<String> _activeExecutions = {};
  final Map<String, Future<String?>> _inFlightThumbCaches = {};
  final Map<String, String> _cachedThumbPathsByUrl = {};
  static const int kMaxConcurrentDownloads = 2;
  static const _key = 'fensy_downloads_tasks';

  Future<void> _loadFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw != null && raw.isNotEmpty) {
        final list = (jsonDecode(raw) as List)
            .map((item) => DownloadTask.fromJson(item as Map<String, dynamic>))
            .where((item) => item.id.isNotEmpty)
            .toList();

        // Mark any non-completed active/queued tasks as paused on launch so they don't appear stuck
        final mapped = list.map((task) {
          if (task.status == DownloadStatus.downloading ||
              task.status == DownloadStatus.queued) {
            return task.copyWith(status: DownloadStatus.paused);
          }
          return task;
        }).toList();

        state = mapped;
      }
    } catch (_) {}
  }

  Future<String> _getDownloadsDir() async {
    return await AppPaths.downloadsDir;
  }

  void addTask(DownloadTask task) {
    state = [...state.where((t) => t.id != task.id), task];
    _saveToPrefs();
  }

  void _pumpQueue() {
    while (_activeExecutions.length < kMaxConcurrentDownloads) {
      final nextQueued = state
          .where((t) => t.isQueued && !_activeExecutions.contains(t.id))
          .firstOrNull;
      if (nextQueued == null) break;
      final started = nextQueued.copyWith(
        status: DownloadStatus.downloading,
        error: null,
      );
      _updateTaskState(nextQueued.id, (_) => started);
      unawaited(_executeDownload(started, headers: started.headers));
    }
  }

  Future<void> startDownload({
    required String id,
    String? mediaId,
    String? mediaTitle,
    MediaType mediaType = MediaType.movie,
    int? seasonNum,
    int? episodeNum,
    String? episodeTitle,
    required String title,
    required String url,
    required String pluginName,
    String? pluginId,
    String? posterUrl,
    String? bannerUrl,
    String? duration,
    Map<String, String>? headers,
  }) async {
    if (_initFuture != null) await _initFuture;

    // Check if task exists
    final existing = state.where((t) => t.id == id).firstOrNull;
    if (existing != null) {
      if (existing.isCompleted && existing.localFilePath != null) {
        final file = File(existing.localFilePath!);
        if (file.existsSync()) {
          AppLogger.info('Downloads', 'File already downloaded: ${file.path}');
          return;
        }
      }
      if (existing.isPaused || existing.isFailed) {
        resumeDownload(id, headers: headers);
        return;
      }
      if (existing.isDownloading || existing.isQueued) {
        return;
      }
    }

    final downloadsDir = await _getDownloadsDir();
    final cleanId = id.replaceAll(RegExp(r'[^a-zA-Z0-9_\-]'), '');
    final cleanName = title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final ext = p.extension(Uri.tryParse(url)?.path ?? '');
    final fileExt = ext.isNotEmpty ? ext : '.mp4';
    final savePath = p.normalize(p.join(downloadsDir, '${cleanId}_$cleanName$fileExt'));
    if (!p.canonicalize(savePath).startsWith(p.canonicalize(downloadsDir))) {
      AppLogger.error('Downloads', 'Security: save path escapes downloads directory: $savePath');
      return;
    }

    // Pre-cache thumbnail image once per shared URL so season batches do not
    // issue N redundant concurrent thumbnail downloads.
    String? localThumbPath;
    final thumbUrl = bannerUrl ?? posterUrl;
    if (thumbUrl != null && thumbUrl.isNotEmpty) {
      final cachedByUrl = _cachedThumbPathsByUrl[thumbUrl];
      if (cachedByUrl != null && File(cachedByUrl).existsSync()) {
        localThumbPath = cachedByUrl;
      } else {
        final thumbExt = p.extension(Uri.tryParse(thumbUrl)?.path ?? '');
        final safeThumbExt = thumbExt.isNotEmpty ? thumbExt : '.jpg';
        final targetPath = p.normalize(
          p.join(downloadsDir, '${cleanId}_thumb$safeThumbExt'),
        );
        localThumbPath = targetPath;
        unawaited(_cacheThumbnailOnce(thumbUrl, targetPath, headers));
      }
    }

    final task = DownloadTask(
      id: id,
      mediaId: mediaId,
      mediaTitle: mediaTitle,
      mediaType: mediaType,
      seasonNum: seasonNum,
      episodeNum: episodeNum,
      episodeTitle: episodeTitle,
      title: title,
      url: url,
      pluginName: pluginName,
      pluginId: pluginId,
      posterUrl: posterUrl,
      bannerUrl: bannerUrl,
      duration: duration,
      localFilePath: savePath,
      localThumbnailPath: localThumbPath,
      status: DownloadStatus.queued,
      createdAt: DateTime.now(),
      headers: headers,
    );

    addTask(task);
    _pumpQueue();
  }

  Future<String?> _cacheThumbnailOnce(
    String url,
    String targetPath,
    Map<String, String>? headers,
  ) {
    final existingPath = _cachedThumbPathsByUrl[url];
    if (existingPath != null && File(existingPath).existsSync()) {
      return Future.value(existingPath);
    }
    final inFlight = _inFlightThumbCaches[url];
    if (inFlight != null) {
      return inFlight;
    }
    final future = () async {
      await _cacheThumbnailLocally(url, targetPath, headers);
      if (File(targetPath).existsSync()) {
        _cachedThumbPathsByUrl[url] = targetPath;
        return targetPath;
      }
      return null;
    }().whenComplete(() => _inFlightThumbCaches.remove(url));
    _inFlightThumbCaches[url] = future;
    return future;
  }

  Future<void> _cacheThumbnailLocally(
    String url,
    String targetPath,
    Map<String, String>? headers,
  ) async {
    try {
      final file = File(targetPath);
      if (file.existsSync() && file.lengthSync() > 0) return;
      final response = await _dio.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          headers: headers,
          receiveTimeout: const Duration(seconds: 12),
          sendTimeout: const Duration(seconds: 6),
        ),
      );
      if (response.data != null && response.data!.isNotEmpty) {
        await file.writeAsBytes(response.data!, flush: true);
        AppLogger.info('Downloads', 'Cached offline thumbnail: $targetPath');
      }
    } catch (e) {
      AppLogger.warn('Downloads', 'Bypassed offline thumbnail cache: $e');
    }
  }

  static const int kDownloadThreads = 4;
  static const int kMinMultiThreadSize = 8 * 1024 * 1024; // 8 MB

  Future<void> _executeDownload(DownloadTask task,
      {Map<String, String>? headers}) async {
    if (_activeExecutions.contains(task.id)) return;
    _activeExecutions.add(task.id);

    final cancelToken = CancelToken();
    _cancelTokens[task.id] = cancelToken;

    final isNetworkUrl =
        task.url.startsWith('http://') || task.url.startsWith('https://');
    if (!isNetworkUrl) {
      _cancelTokens.remove(task.id);
      _activeExecutions.remove(task.id);
      AppLogger.error('Downloads',
          'Refusing to download non-network url for ${task.title}: ${task.url}');
      _updateTaskState(
        task.id,
        (current) => current.copyWith(
          status: DownloadStatus.failed,
          error: 'Invalid download source (not an http(s) URL).',
          speedBytesPerSec: 0,
        ),
      );
      return;
    }

    final speedTracker = SpeedTracker();

    try {
      final file = File(task.localFilePath!);

      final rawHeaders = <String, String>{
        if (task.headers != null) ...task.headers!,
        if (headers != null) ...headers,
      };

      String? userAgent;
      final cleanHeaders = <String, String>{};
      for (final entry in rawHeaders.entries) {
        final keyLower = entry.key.toLowerCase();
        if (keyLower == 'user-agent') {
          userAgent = entry.value;
        } else if (keyLower != 'range') {
          cleanHeaders[entry.key] = entry.value;
        }
      }

      if (userAgent == null || userAgent.isEmpty) {
        userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)';
      }

      final reqHeaders = <String, dynamic>{
        'User-Agent': userAgent,
        ...cleanHeaders,
      };

      // Probe server for Range support and Content-Length
      int totalBytes = task.totalBytes;
      bool supportsRanges = false;

      try {
        final probeResponse = await _dio.get<ResponseBody>(
          task.url,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.stream,
            headers: {
              ...reqHeaders,
              'Range': 'bytes=0-1024',
            },
            receiveTimeout: const Duration(seconds: 10),
            sendTimeout: const Duration(seconds: 10),
            validateStatus: (s) => s != null && s > 0,
          ),
        );

        try {
          final probeStatus = probeResponse.statusCode ?? 200;
          final contentType = probeResponse.headers.value('content-type') ?? '';
          if (contentType.contains('text/html') || probeStatus == 428 || probeStatus >= 400) {
            supportsRanges = false;
          } else if (probeStatus == 206) {
            supportsRanges = true;
            final cr = probeResponse.headers.value('content-range');
            if (cr != null && cr.contains('/')) {
              final totalStr = cr.split('/').last.trim();
              totalBytes = int.tryParse(totalStr) ?? totalBytes;
            }
          } else if (probeStatus == 200) {
            final cl = probeResponse.headers.value('content-length');
            if (cl != null) {
              totalBytes = int.tryParse(cl) ?? totalBytes;
            }
          }
        } finally {
          final sub = probeResponse.data?.stream.listen((_) {});
          unawaited(sub?.cancel().catchError((_) {}));
        }
      } catch (e) {
        if (e is DioException && CancelToken.isCancel(e)) rethrow;
        AppLogger.warn('Downloads', 'Range probe soft-fail: $e; falling back to direct stream');
      }

      if (cancelToken.isCancelled) return;

      // If already has an active single-stream partial file, finish via single-stream
      final hasSingleStreamFile = file.existsSync() && file.lengthSync() > 0;

      if (supportsRanges &&
          totalBytes >= kMinMultiThreadSize &&
          !hasSingleStreamFile) {
        await _executeMultiThreadedDownload(
          task: task,
          totalBytes: totalBytes,
          headers: reqHeaders,
          cancelToken: cancelToken,
          speedTracker: speedTracker,
        );
      } else {
        await _executeSingleStreamDownload(
          task: task,
          totalBytes: totalBytes,
          headers: reqHeaders,
          cancelToken: cancelToken,
          speedTracker: speedTracker,
        );
      }
    } catch (e) {
      _cancelTokens.remove(task.id);
      if (e is DioException && CancelToken.isCancel(e)) {
        _updateTaskState(
          task.id,
          (current) => current.copyWith(
            status: DownloadStatus.paused,
            speedBytesPerSec: 0,
          ),
        );
      } else {
        AppLogger.error('Downloads', 'Download failed for ${task.title}: $e');
        _updateTaskState(
          task.id,
          (current) => current.copyWith(
            status: DownloadStatus.failed,
            error: e.toString(),
            speedBytesPerSec: 0,
          ),
        );
      }
      _saveToPrefs();
    } finally {
      _activeExecutions.remove(task.id);
      _pumpQueue();
    }
  }

  Future<void> _executeMultiThreadedDownload({
    required DownloadTask task,
    required int totalBytes,
    required Map<String, dynamic> headers,
    required CancelToken cancelToken,
    required SpeedTracker speedTracker,
  }) async {
    const numThreads = kDownloadThreads;
    final chunkSize = (totalBytes / numThreads).ceil();
    final basePath = task.localFilePath!;

    int totalDownloaded = 0;
    final partDownloadedBytes = List<int>.filled(numThreads, 0);

    for (int i = 0; i < numThreads; i++) {
      final partFile = File('$basePath.part$i');
      if (partFile.existsSync()) {
        final length = partFile.lengthSync();
        final chunkStart = i * chunkSize;
        final chunkEnd = math.min((i + 1) * chunkSize - 1, totalBytes - 1);
        final expectedSize = chunkEnd - chunkStart + 1;
        if (length <= expectedSize) {
          partDownloadedBytes[i] = length;
          totalDownloaded += length;
        } else {
          partFile.deleteSync();
          partDownloadedBytes[i] = 0;
        }
      }
    }

    speedTracker.addSample(totalDownloaded);
    DateTime lastUiUpdate = DateTime.now();
    double lastReportedProgress = 0.0;

    AppLogger.info(
      'Downloads',
      'Starting $numThreads-thread download for "${task.title}" (Total: ${(totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB, Resumed: ${(totalDownloaded / (1024 * 1024)).toStringAsFixed(1)} MB)',
    );

    final threadFutures = List.generate(numThreads, (i) async {
      final chunkStart = i * chunkSize;
      final chunkEnd = math.min((i + 1) * chunkSize - 1, totalBytes - 1);
      final expectedPartSize = chunkEnd - chunkStart + 1;
      final partFile = File('$basePath.part$i');

      for (int attempt = 0; attempt < 3; attempt++) {
        if (cancelToken.isCancelled) return;
        final currentPartBytes = partFile.existsSync() ? partFile.lengthSync() : 0;
        if (currentPartBytes >= expectedPartSize) {
          return;
        }

        final startOffset = chunkStart + currentPartBytes;
        final raf = partFile.openSync(
          mode: currentPartBytes > 0 ? FileMode.writeOnlyAppend : FileMode.write,
        );

        try {
          final threadHeaders = <String, dynamic>{
            ...headers,
            'Range': 'bytes=$startOffset-$chunkEnd',
          };

          final response = await _dio.get<ResponseBody>(
            task.url,
            cancelToken: cancelToken,
            options: Options(
              headers: threadHeaders,
              responseType: ResponseType.stream,
              receiveTimeout: const Duration(seconds: 20),
              sendTimeout: const Duration(seconds: 10),
              validateStatus: (s) => s == 206,
            ),
          );

          final stream = response.data?.stream;
          if (stream != null) {
            final writeBuffer = BytesBuilder(copy: false);
            const flushThreshold = 256 * 1024; // 256 KB buffer to maximize disk write throughput
            int bytesRemaining = expectedPartSize - currentPartBytes;

            await for (final chunk in stream) {
              if (cancelToken.isCancelled) break;
              final toTake = math.min(chunk.length, bytesRemaining);
              if (toTake > 0) {
                final slice = toTake == chunk.length ? chunk : chunk.sublist(0, toTake);
                writeBuffer.add(slice);
                if (writeBuffer.length >= flushThreshold) {
                  await raf.writeFrom(writeBuffer.takeBytes());
                }

                totalDownloaded += toTake;
                bytesRemaining -= toTake;
                speedTracker.addSample(totalDownloaded);

                final now = DateTime.now();
                final speed = speedTracker.currentSpeed;
                final progress = (totalDownloaded / totalBytes).clamp(0.0, 1.0);

                final timeDiff = now.difference(lastUiUpdate).inMilliseconds;
                final progressDiff = (progress - lastReportedProgress).abs();
                if (timeDiff >= 250 || progressDiff >= 0.01 || progress >= 1.0) {
                  lastUiUpdate = now;
                  lastReportedProgress = progress;
                  _updateTaskState(
                    task.id,
                    (current) => current.copyWith(
                      downloadedBytes: totalDownloaded,
                      totalBytes: totalBytes,
                      progress: progress,
                      speedBytesPerSec: speed,
                      status: DownloadStatus.downloading,
                    ),
                  );
                }
              }
              if (bytesRemaining <= 0) break;
            }
            if (writeBuffer.isNotEmpty) {
              await raf.writeFrom(writeBuffer.takeBytes());
            }
          }
          // Check if chunk completed
          if (cancelToken.isCancelled) return;
          final writtenSize = partFile.existsSync() ? partFile.lengthSync() : 0;
          if (writtenSize >= expectedPartSize) {
            return;
          }
          if (attempt == 2) {
            throw SocketException(
              'Chunk $i incomplete after 3 attempts ($writtenSize / $expectedPartSize bytes)',
            );
          }
        } catch (e) {
          if (e is DioException && CancelToken.isCancel(e)) rethrow;
          if (attempt == 2) rethrow;
          AppLogger.warn(
            'Downloads',
            'Chunk $i attempt ${attempt + 1}/3 failed ($e); retrying in ${attempt + 1}s...',
          );
        } finally {
          try {
            raf.closeSync();
          } catch (_) {}
        }
        await Future<void>.delayed(Duration(seconds: attempt + 1));
      }
    });

    await Future.wait(threadFutures);

    if (cancelToken.isCancelled) return;

    int finalSum = 0;
    for (int i = 0; i < numThreads; i++) {
      final partFile = File('$basePath.part$i');
      if (partFile.existsSync()) {
        finalSum += partFile.lengthSync();
      }
    }

    if (finalSum < totalBytes) {
      throw SocketException(
        '$numThreads-thread download incomplete: received $finalSum of $totalBytes bytes',
      );
    }

    AppLogger.info('Downloads', 'Merging $numThreads chunk parts into: $basePath');
    _updateTaskState(
      task.id,
      (current) => current.copyWith(
        speedBytesPerSec: 0,
        progress: 0.99,
      ),
    );
    await _runMergePartFilesInIsolate(basePath, numThreads);

    if (cancelToken.isCancelled) {
      try {
        final finalFile = File(basePath);
        if (finalFile.existsSync()) finalFile.deleteSync();
      } catch (_) {}
      return;
    }

    _cancelTokens.remove(task.id);
    _updateTaskState(
      task.id,
      (current) => current.copyWith(
        status: DownloadStatus.completed,
        downloadedBytes: totalBytes,
        progress: 1.0,
        speedBytesPerSec: 0,
      ),
    );
    _saveToPrefs();
    AppLogger.info('Downloads', '$numThreads-thread download completed: ${task.title}');
  }

  Future<void> _executeSingleStreamDownload({
    required DownloadTask task,
    required int totalBytes,
    required Map<String, dynamic> headers,
    required CancelToken cancelToken,
    required SpeedTracker speedTracker,
  }) async {
    final file = File(task.localFilePath!);
    int startByte = 0;
    if (file.existsSync()) {
      startByte = file.lengthSync();
    }
    speedTracker.addSample(startByte);

    // If file already fully downloaded, mark completed immediately
    if (totalBytes > 0 && startByte >= totalBytes) {
      _cancelTokens.remove(task.id);
      _updateTaskState(
        task.id,
        (current) => current.copyWith(
          status: DownloadStatus.completed,
          downloadedBytes: totalBytes,
          totalBytes: totalBytes,
          progress: 1.0,
          speedBytesPerSec: 0,
        ),
      );
      _saveToPrefs();
      return;
    }

    final reqHeaders = <String, dynamic>{
      ...headers,
    };
    reqHeaders.removeWhere((k, _) => k.toLowerCase() == 'range');

    if (startByte > 0) {
      reqHeaders['Range'] = 'bytes=$startByte-';
    }

    Response<ResponseBody> response;
    try {
      response = await _dio.get<ResponseBody>(
        task.url,
        cancelToken: cancelToken,
        options: Options(
          headers: reqHeaders,
          responseType: ResponseType.stream,
          validateStatus: (status) =>
              status != null && ((status >= 200 && status < 300) || status == 416),
        ),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode != 416) rethrow;
      response = e.response as Response<ResponseBody>;
    }

    // Handle HTTP 416 (Range Not Satisfiable): check if file completed or restart from 0
    if (response.statusCode == 416) {
      final cr = response.headers.value('content-range');
      final total = cr != null && cr.contains('/')
          ? int.tryParse(cr.split('/').last.trim())
          : null;
      if (total != null && startByte >= total) {
        _cancelTokens.remove(task.id);
        _updateTaskState(
          task.id,
          (current) => current.copyWith(
            status: DownloadStatus.completed,
            downloadedBytes: total,
            totalBytes: total,
            progress: 1.0,
            speedBytesPerSec: 0,
          ),
        );
        _saveToPrefs();
        return;
      }
      try {
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
      startByte = 0;
      reqHeaders.remove('Range');
      response = await _dio.get<ResponseBody>(
        task.url,
        cancelToken: cancelToken,
        options: Options(
          headers: reqHeaders,
          responseType: ResponseType.stream,
          validateStatus: (s) => s != null && s >= 200 && s < 300,
        ),
      );
    }

    final statusCode = response.statusCode ?? 200;
    final isPartial = statusCode == 206;

    int effectiveTotal = totalBytes > 0 ? totalBytes : task.totalBytes;
    final contentRange = response.headers.value('content-range');
    if (contentRange != null && contentRange.contains('/')) {
      final totalStr = contentRange.split('/').last.trim();
      effectiveTotal = int.tryParse(totalStr) ?? effectiveTotal;
    } else {
      final contentLength =
          int.tryParse(response.headers.value('content-length') ?? '');
      if (contentLength != null && contentLength > 0) {
        effectiveTotal = isPartial ? (startByte + contentLength) : contentLength;
      }
    }

    if (!isPartial) {
      startByte = 0;
    }

    final openMode = (isPartial && startByte > 0)
        ? FileMode.writeOnlyAppend
        : FileMode.write;
    final raf = file.openSync(mode: openMode);

    int receivedInThisSession = 0;
    DateTime lastUiUpdate = DateTime.now();
    double lastReportedProgress = 0.0;
    int effectiveReceived = startByte;
    try {
      final stream = response.data?.stream;
      if (stream != null) {
        final writeBuffer = BytesBuilder(copy: false);
        const flushThreshold = 256 * 1024; // 256 KB write buffer

        await for (final chunk in stream) {
          if (cancelToken.isCancelled) break;
          writeBuffer.add(chunk);
          if (writeBuffer.length >= flushThreshold) {
            await raf.writeFrom(writeBuffer.takeBytes());
          }
          receivedInThisSession += chunk.length;
          effectiveReceived = startByte + receivedInThisSession;
          speedTracker.addSample(effectiveReceived);

          final now = DateTime.now();
          final speed = speedTracker.currentSpeed;
          final progress = effectiveTotal > 0
              ? (effectiveReceived / effectiveTotal).clamp(0.0, 1.0)
              : 0.0;

          final timeDiff = now.difference(lastUiUpdate).inMilliseconds;
          final progressDiff = (progress - lastReportedProgress).abs();
          if (timeDiff >= 300 || progressDiff >= 0.02 || progress >= 1.0) {
            lastUiUpdate = now;
            lastReportedProgress = progress;
            _updateTaskState(
              task.id,
              (current) => current.copyWith(
                downloadedBytes: effectiveReceived,
                totalBytes: effectiveTotal > 0 ? effectiveTotal : current.totalBytes,
                progress: progress,
                speedBytesPerSec: speed,
                status: DownloadStatus.downloading,
              ),
            );
          }
        }
          if (writeBuffer.isNotEmpty) {
            await raf.writeFrom(writeBuffer.takeBytes());
          }
      }
    } finally {
      try {
        raf.closeSync();
      } catch (_) {}
    }

    if (cancelToken.isCancelled) {
      return;
    }

    if (effectiveTotal > 0 && effectiveReceived < effectiveTotal) {
      throw SocketException(
        'Download stream closed prematurely: received $effectiveReceived of $effectiveTotal bytes',
      );
    }

    _cancelTokens.remove(task.id);
    _updateTaskState(
      task.id,
      (current) => current.copyWith(
        status: DownloadStatus.completed,
        progress: 1.0,
        speedBytesPerSec: 0,
      ),
    );
    _saveToPrefs();
    AppLogger.info('Downloads',
        'Download completed: ${task.title} at ${task.localFilePath}');
  }

  void pauseDownload(String id) {
    final task = state.where((t) => t.id == id).firstOrNull;
    if (task == null || (!task.isDownloading && !task.isQueued)) return;
    _cancelTokens[id]?.cancel('Paused by user');
    _cancelTokens.remove(id);
    _updateTaskState(
      id,
      (current) => current.copyWith(
        status: DownloadStatus.paused,
        speedBytesPerSec: 0,
      ),
    );
    _saveToPrefs();
    _pumpQueue();
  }

  void resumeDownload(String id, {Map<String, String>? headers}) {
    final task = state.where((t) => t.id == id).firstOrNull;
    if (task != null && (task.isPaused || task.isFailed)) {
      final effectiveHeaders = headers ?? task.headers;
      _updateTaskState(
        id,
        (current) => current.copyWith(
          status: DownloadStatus.queued,
          error: null,
          headers: effectiveHeaders,
        ),
      );
      _saveToPrefs();
      _pumpQueue();
    }
  }

  void togglePause(String id) {
    final task = state.where((t) => t.id == id).firstOrNull;
    if (task == null) return;
    if (task.isDownloading || task.isQueued) {
      pauseDownload(id);
    } else if (task.isPaused || task.isFailed) {
      resumeDownload(id);
    }
  }

  void pauseAll(Iterable<String> taskIds) {
    final idSet = taskIds.toSet();
    var changed = false;
    final nextState = <DownloadTask>[];
    for (final t in state) {
      if (idSet.contains(t.id) && (t.isDownloading || t.isQueued)) {
        _cancelTokens[t.id]?.cancel('Paused by user');
        _cancelTokens.remove(t.id);
        nextState.add(
          t.copyWith(status: DownloadStatus.paused, speedBytesPerSec: 0),
        );
        changed = true;
      } else {
        nextState.add(t);
      }
    }
    if (changed) {
      state = nextState;
      _saveToPrefs();
      _pumpQueue();
    }
  }

  void resumeAll(Iterable<String> taskIds) {
    final idSet = taskIds.toSet();
    var changed = false;
    final nextState = <DownloadTask>[];
    for (final t in state) {
      if (idSet.contains(t.id) && (t.isPaused || t.isFailed)) {
        nextState.add(
          t.copyWith(status: DownloadStatus.queued, error: null),
        );
        changed = true;
      } else {
        nextState.add(t);
      }
    }
    if (changed) {
      state = nextState;
      _saveToPrefs();
      _pumpQueue();
    }
  }

  Future<void> deleteAll(Iterable<String> taskIds) async {
    for (final id in taskIds.toList()) {
      await cancelTask(id);
    }
  }

  Future<void> cancelTask(String id) async {
    _cancelTokens[id]?.cancel('Cancelled');
    _cancelTokens.remove(id);

    final task = state.where((t) => t.id == id).firstOrNull;
    state = state.where((t) => t.id != id).toList();
    _saveToPrefs();

    if (task?.localFilePath != null) {
      try {
        final file = File(task!.localFilePath!);
        final canonicalFile = p.canonicalize(file.path);
        final dir = await _getDownloadsDir();
        if (canonicalFile.startsWith(p.canonicalize(dir))) {
          void tryDeleteAll() {
            if (file.existsSync()) {
              try { file.deleteSync(); } catch (_) {}
            }
            final mergeFile = File('${file.path}.merging');
            if (mergeFile.existsSync()) {
              try { mergeFile.deleteSync(); } catch (_) {}
            }
            if (task.localThumbnailPath != null) {
              final thumb = File(task.localThumbnailPath!);
              if (thumb.existsSync()) {
                try { thumb.deleteSync(); } catch (_) {}
              }
            }
            for (int i = 0; i < 32; i++) {
              final part = File('${file.path}.part$i');
              if (part.existsSync()) {
                try { part.deleteSync(); } catch (_) {}
              }
            }
          }

          tryDeleteAll();
          // Retry briefly after stream/raf close on Windows
          await Future<void>.delayed(const Duration(milliseconds: 250));
          tryDeleteAll();
        }
      } catch (_) {}
    }
  }

  void clearCompleted() {
    state = state.where((task) => !task.isCompleted).toList();
    _saveToPrefs();
  }

  bool isDownloaded(String id) {
    return state.any((t) => t.id == id && t.isCompleted);
  }

  DownloadTask? getTask(String id) {
    return state.where((t) => t.id == id).firstOrNull;
  }

  void _updateTaskState(String id, DownloadTask Function(DownloadTask) updater) {
    state = [
      for (final t in state)
        if (t.id == id) updater(t) else t,
    ];
  }

  Future<void> _prefsSaveLock = Future.value();
  Timer? _prefsSaveDebounce;

  Future<void> _saveToPrefs() {
    _prefsSaveDebounce?.cancel();
    final completer = Completer<void>();
    _prefsSaveDebounce = Timer(const Duration(milliseconds: 120), () {
      _prefsSaveLock = _prefsSaveLock.then((_) async {
        try {
          final prefs = await SharedPreferences.getInstance();
          final data = jsonEncode(state.map((t) => t.toJson()).toList());
          await prefs.setString(_key, data);
        } catch (_) {}
      });
      _prefsSaveLock.whenComplete(() {
        if (!completer.isCompleted) completer.complete();
      });
    });
    return completer.future;
  }

  @override
  void dispose() {
    _prefsSaveDebounce?.cancel();
    for (final token in _cancelTokens.values) {
      token.cancel('Notifier disposed');
    }
    _cancelTokens.clear();
    super.dispose();
  }
}

final downloadsProvider =
    StateNotifierProvider<DownloadsNotifier, List<DownloadTask>>((ref) {
  return DownloadsNotifier();
});

sealed class DownloadDisplayEntry {
  const DownloadDisplayEntry();
}

final class DownloadMovieEntry extends DownloadDisplayEntry {
  final DownloadTask task;
  const DownloadMovieEntry(this.task);
}

final class DownloadSeriesPlaylistEntry extends DownloadDisplayEntry {
  final String groupKey;
  final String seriesTitle;
  final String? mediaId;
  final String? posterUrl;
  final String? bannerUrl;
  final String? localThumbnailPath;
  final String pluginName;
  final String? pluginId;
  final List<DownloadTask> episodes;

  const DownloadSeriesPlaylistEntry({
    required this.groupKey,
    required this.seriesTitle,
    required this.mediaId,
    required this.posterUrl,
    required this.bannerUrl,
    required this.localThumbnailPath,
    required this.pluginName,
    required this.pluginId,
    required this.episodes,
  });

  int get totalEpisodes => episodes.length;
  int get completedCount => episodes.where((e) => e.isCompleted).length;
  int get activeCount => episodes.where((e) => e.isDownloading).length;
  int get queuedCount => episodes.where((e) => e.isQueued).length;
  int get pausedCount => episodes.where((e) => e.isPaused).length;
  int get failedCount => episodes.where((e) => e.isFailed).length;

  bool get hasActiveDownloads => activeCount > 0 || queuedCount > 0;
  bool get hasPausedOrFailedDownloads => pausedCount > 0 || failedCount > 0;
  bool get allCompleted =>
      episodes.isNotEmpty && completedCount == episodes.length;

  int get totalDownloadedBytes =>
      episodes.fold<int>(0, (sum, e) => sum + e.downloadedBytes);

  int get totalBytes => episodes.fold<int>(0, (sum, e) => sum + e.totalBytes);

  int get combinedSpeedBytesPerSec => episodes
      .where((e) => e.isDownloading)
      .fold<int>(0, (sum, e) => sum + e.speedBytesPerSec);

  double get overallProgress {
    if (episodes.isEmpty) return 0.0;
    final knownTotal = episodes.fold<int>(
      0,
      (sum, e) => sum + (e.totalBytes > 0 ? e.totalBytes : 0),
    );
    if (knownTotal > 0) {
      final knownDone = episodes.fold<int>(
        0,
        (sum, e) =>
            sum +
            (e.totalBytes > 0
                ? (e.isCompleted ? e.totalBytes : e.downloadedBytes)
                : 0),
      );
      return (knownDone / knownTotal).clamp(0.0, 1.0);
    }
    final avg =
        episodes.fold<double>(0.0, (sum, e) => sum + e.progress) / episodes.length;
    return avg.clamp(0.0, 1.0);
  }

  List<int> get seasons {
    final s = <int>{};
    for (final ep in episodes) {
      if (ep.seasonNum != null && ep.seasonNum! > 0) {
        s.add(ep.seasonNum!);
      }
    }
    final sorted = s.toList()..sort();
    return sorted;
  }

  DownloadTask get primaryPlayableEpisode {
    return episodes.where((e) => e.isCompleted).firstOrNull ?? episodes.first;
  }
}

String _inferSeriesTitle(DownloadTask task) {
  final mt = task.mediaTitle?.trim();
  if (mt != null && mt.isNotEmpty) return mt;
  if (task.title.contains(' - ')) {
    final prefix = task.title.split(' - ').first.trim();
    if (prefix.isNotEmpty) return prefix;
  }
  return task.title;
}

String downloadPlaylistKeyForTask(DownloadTask task) {
  final canonical = task.canonicalMediaId.trim();
  if (canonical.isNotEmpty) return 'id:$canonical';
  return 'title:${_inferSeriesTitle(task).toLowerCase()}';
}

bool _isSeriesTask(DownloadTask task) {
  return task.mediaType == MediaType.series ||
      task.seasonNum != null ||
      task.episodeNum != null;
}

/// Collapses multi-episode series downloads (or tasks sharing a series ID)
/// into YouTube-style [DownloadSeriesPlaylistEntry] groups while preserving
/// standalone movies as individual [DownloadMovieEntry] cards.
List<DownloadDisplayEntry> groupDownloadTasks(List<DownloadTask> tasks) {
  if (tasks.isEmpty) return const [];

  final grouped = <String, List<DownloadTask>>{};
  final keyOrder = <String>[];

  for (final task in tasks) {
    final key = downloadPlaylistKeyForTask(task);
    final bucket = grouped[key];
    if (bucket == null) {
      grouped[key] = [task];
      keyOrder.add(key);
    } else {
      bucket.add(task);
    }
  }

  final entries = <DownloadDisplayEntry>[];
  for (final key in keyOrder) {
    final bucket = grouped[key]!;
    final isSeriesGroup = bucket.length > 1 || _isSeriesTask(bucket.first);
    if (!isSeriesGroup) {
      entries.add(DownloadMovieEntry(bucket.first));
      continue;
    }

    final sortedEpisodes = List<DownloadTask>.from(bucket)
      ..sort((a, b) {
        final sa = a.seasonNum ?? 0;
        final sb = b.seasonNum ?? 0;
        if (sa != sb) return sa.compareTo(sb);
        final ea = a.episodeNum ?? 0;
        final eb = b.episodeNum ?? 0;
        if (ea != eb) return ea.compareTo(eb);
        return a.title.compareTo(b.title);
      });

    final first = sortedEpisodes.first;
    final withPoster = sortedEpisodes
        .where((e) => e.posterUrl != null && e.posterUrl!.isNotEmpty)
        .firstOrNull;
    final withBanner = sortedEpisodes
        .where((e) => e.bannerUrl != null && e.bannerUrl!.isNotEmpty)
        .firstOrNull;
    final withLocalThumb = sortedEpisodes
        .where(
            (e) => e.localThumbnailPath != null && e.localThumbnailPath!.isNotEmpty)
        .firstOrNull;

    entries.add(
      DownloadSeriesPlaylistEntry(
        groupKey: key,
        seriesTitle: _inferSeriesTitle(first),
        mediaId: first.mediaId ?? first.canonicalMediaId,
        posterUrl: withPoster?.posterUrl ?? first.posterUrl,
        bannerUrl: withBanner?.bannerUrl ?? first.bannerUrl,
        localThumbnailPath:
            withLocalThumb?.localThumbnailPath ?? first.localThumbnailPath,
        pluginName: first.pluginName,
        pluginId: first.pluginId,
        episodes: sortedEpisodes,
      ),
    );
  }
  return entries;
}

final downloadMediaIndexProvider =
    Provider<Map<String, (bool, String?)>>((ref) {
  final list = ref.watch(downloadsProvider);
  final map = <String, (bool, String?)>{};
  for (final t in list) {
    final status = (t.isCompleted, t.localThumbnailPath);
    map.putIfAbsent(t.id, () => status);
    if (t.mediaId != null && t.mediaId!.isNotEmpty) {
      map.putIfAbsent(t.mediaId!, () => status);
      if (t.pluginId != null && t.pluginId!.isNotEmpty) {
        map.putIfAbsent('${t.pluginId}:${t.mediaId}', () => status);
      }
    }
  }
  return map;
});

final downloadMediaStatusProvider =
    Provider.autoDispose.family<(bool, String?), String>((ref, mediaId) {
  return ref.watch(
    downloadMediaIndexProvider.select((m) => m[mediaId] ?? (false, null)),
  );
});

Future<void> _runMergePartFilesInIsolate(String basePath, int numThreads) {
  return Isolate.run(() => _mergePartFilesTopLevel(basePath, numThreads));
}

void _mergePartFilesTopLevel(String basePath, int numThreads) {
  final mergeFile = File('$basePath.merging');
  if (mergeFile.existsSync()) {
    try {
      mergeFile.deleteSync();
    } catch (_) {}
  }
  final raf = mergeFile.openSync(mode: FileMode.write);
  const bufferSize = 1024 * 1024;
  final buffer = Uint8List(bufferSize);

  try {
    for (int i = 0; i < numThreads; i++) {
      final part = File('$basePath.part$i');
      if (part.existsSync()) {
        final partRaf = part.openSync(mode: FileMode.read);
        try {
          while (true) {
            final readBytes = partRaf.readIntoSync(buffer);
            if (readBytes <= 0) break;
            raf.writeFromSync(buffer, 0, readBytes);
          }
        } finally {
          partRaf.closeSync();
        }
      }
    }
  } finally {
    raf.closeSync();
  }

  for (int i = 0; i < numThreads; i++) {
    final part = File('$basePath.part$i');
    try {
      if (part.existsSync()) part.deleteSync();
    } catch (_) {}
  }

  final finalFile = File(basePath);
  if (finalFile.existsSync()) {
    finalFile.deleteSync();
  }
  mergeFile.renameSync(finalFile.path);
}
