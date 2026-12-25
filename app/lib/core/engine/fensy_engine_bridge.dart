import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:sqlite3/open.dart' as sqlite_open;

typedef _VersionNative = ffi.Pointer<ffi.Uint8> Function();
typedef _VersionDart = ffi.Pointer<ffi.Uint8> Function();

typedef _InvokeNative = ffi.Pointer<ffi.Uint8> Function(
  ffi.Pointer<ffi.Uint8> reqPtr,
);
typedef _InvokeDart = ffi.Pointer<ffi.Uint8> Function(
  ffi.Pointer<ffi.Uint8> reqPtr,
);

typedef _DrainLogsNative = ffi.Pointer<ffi.Uint8> Function();
typedef _DrainLogsDart = ffi.Pointer<ffi.Uint8> Function();

typedef _FreeStringNative = ffi.Void Function(ffi.Pointer<ffi.Uint8> ptr);
typedef _FreeStringDart = void Function(ffi.Pointer<ffi.Uint8> ptr);

class EngineCallResult {
  final bool ok;
  final Map<String, dynamic>? data;
  final String? error;
  final List<Map<String, dynamic>> logs;

  const EngineCallResult({
    required this.ok,
    this.data,
    this.error,
    this.logs = const [],
  });

  factory EngineCallResult.fromJson(Map<String, dynamic> json) {
    final rawData = json['data'];
    final rawLogs = json['logs'];
    final parsedLogs = <Map<String, dynamic>>[];
    if (rawLogs is List) {
      for (final item in rawLogs) {
        if (item is Map) {
          parsedLogs.add(Map<String, dynamic>.from(item));
        }
      }
    }
    return EngineCallResult(
      ok: json['ok'] == true,
      data: rawData is Map ? Map<String, dynamic>.from(rawData) : null,
      error: json['error']?.toString(),
      logs: parsedLogs,
    );
  }
}

/// Dual-Transport Bridge to the native Rust `fensy_engine` (`fensy-cli` loopback
/// dev daemon on `127.0.0.1:30610` OR in-process `fensy_engine.dll` /
/// `libfensy_engine.so` via `dart:ffi`).
///
/// Every Rust log entry returned in `EngineCallResult.logs` is automatically
/// piped into `AppLogger` under the `[RustEngine]` tag so it appears live in
/// `Settings -> View System Logs`.
class FensyEngineBridge {
  FensyEngineBridge._();
  static final FensyEngineBridge instance = FensyEngineBridge._();

  static const int defaultDevDaemonPort = 30610;

  String? _devDaemonBaseUrl;
  String? _resolvedLibPath;
  bool _probed = false;
  _NativeBindings? _bindings;

  final Dio _loopbackDio = Dio(
    BaseOptions(
      connectTimeout: const Duration(milliseconds: 800),
      receiveTimeout: const Duration(seconds: 30),
      sendTimeout: const Duration(seconds: 10),
    ),
  );

  /// Explicitly points the bridge at a running `fensy-cli serve` loopback URL
  /// (e.g. `http://127.0.0.1:30610`) for hot-reload debugging without locking
  /// `fensy_engine.dll`. Pass `null` to clear.
  void setDevDaemonUrl(String? url) {
    _devDaemonBaseUrl = (url != null && url.trim().isNotEmpty)
        ? url.trim().replaceAll(RegExp(r'/+$'), '')
        : null;
  }

  String? get devDaemonUrl => _devDaemonBaseUrl;

  /// Explicitly overrides the native shared library path for testing/custom builds.
  void setLibraryPath(String? path) {
    _resolvedLibPath = path;
    _bindings = null;
    _probed = false;
  }

  /// Resolves the path to `fensy_engine.dll` / `libfensy_engine.so` if present.
  String? get resolvedLibraryPath {
    if (!_probed) {
      _probeSync();
    }
    return _resolvedLibPath;
  }

  bool get isNativeAvailable {
    if (!_probed) {
      _probeSync();
    }
    return _bindings != null;
  }

  void _probeSync() {
    _probed = true;
    final envUrl = Platform.environment['FENSY_ENGINE_URL'];
    if (_devDaemonBaseUrl == null && envUrl != null && envUrl.trim().isNotEmpty) {
      _devDaemonBaseUrl = envUrl.trim().replaceAll(RegExp(r'/+$'), '');
    }

    final candidates = <String>[
      if (_resolvedLibPath != null && _resolvedLibPath!.isNotEmpty)
        _resolvedLibPath!,
      if (Platform.isWindows) ...[
        '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}fensy_engine.dll',
        'fensy_engine.dll',
        if (kDebugMode) ...[
          '${Directory.current.path}${Platform.pathSeparator}..${Platform.pathSeparator}core${Platform.pathSeparator}fensy_engine${Platform.pathSeparator}target${Platform.pathSeparator}release${Platform.pathSeparator}fensy_engine.dll',
          'D:\\3.APP&WEBSITE\\Fensy\\core\\fensy_engine\\target\\release\\fensy_engine.dll',
          'C:\\Users\\Mushf\\AppData\\Local\\Temp\\opencode\\fensy_engine_target\\release\\fensy_engine.dll',
        ],
      ] else if (Platform.isAndroid || Platform.isLinux) ...[
        'libfensy_engine.so',
      ] else if (Platform.isMacOS) ...[
        'libfensy_engine.dylib',
      ],
    ];

    for (final candidate in candidates) {
      try {
        if (candidate.contains(Platform.pathSeparator) &&
            !File(candidate).existsSync()) {
          continue;
        }
        final lib = ffi.DynamicLibrary.open(candidate);
        _bindings = _NativeBindings(lib);
        _resolvedLibPath = candidate;
        final ver = _bindings!.version();
        AppLogger.info(
          'RustEngine',
          'Mounted native Rust engine v$ver ($candidate)',
        );
        return;
      } catch (_) {}
    }
  }

  void _forwardLogs(List<Map<String, dynamic>> logs) {
    for (final entry in logs) {
      final level = (entry['level']?.toString() ?? 'INFO').toUpperCase();
      final tag = entry['tag']?.toString() ?? 'RustEngine';
      final msg = entry['message']?.toString() ?? '';
      if (msg.isEmpty) continue;
      if (level == 'ERROR') {
        AppLogger.error(tag, msg);
      } else if (level == 'WARN' || level == 'WARNING') {
        AppLogger.warn(tag, msg);
      } else {
        AppLogger.info(tag, msg);
      }
    }
  }

  /// Synchronous FFI invocation (for sub-millisecond calls like `ping`).
  /// Returns `null` if native FFI library is not loaded.
  EngineCallResult? invokeSync(Map<String, dynamic> request) {
    if (!_probed) _probeSync();
    final bindings = _bindings;
    if (bindings == null) return null;

    try {
      final rawJson = jsonEncode(request);
      final respJson = bindings.invokeJson(rawJson);
      final decoded = jsonDecode(respJson);
      if (decoded is Map) {
        final result =
            EngineCallResult.fromJson(Map<String, dynamic>.from(decoded));
        _forwardLogs(result.logs);
        return result;
      }
    } catch (e) {
      AppLogger.warn('RustEngine', 'FFI invokeSync failed: $e');
    }
    return null;
  }

  /// Asynchronous invocation:
  /// 1. Uses Loopback HTTP Dev Daemon (`_devDaemonBaseUrl`) if configured.
  /// 2. Otherwise runs native `dart:ffi` inside `Isolate.run` so heavy disk/CPU
  ///    operations never block the Flutter UI thread.
  /// 3. Returns `null` if neither dev daemon nor native library is available.
  Future<EngineCallResult?> invokeAsync(Map<String, dynamic> request) async {
    if (!_probed) _probeSync();

    final daemonUrl = _devDaemonBaseUrl;
    if (daemonUrl != null && daemonUrl.isNotEmpty) {
      try {
        final res = await _loopbackDio.post<String>(
          '$daemonUrl/invoke',
          data: jsonEncode(request),
          options: Options(
            contentType: 'application/json',
            responseType: ResponseType.plain,
          ),
        );
        if (res.data != null && res.data!.isNotEmpty) {
          final decoded = jsonDecode(res.data!);
          if (decoded is Map) {
            final result =
                EngineCallResult.fromJson(Map<String, dynamic>.from(decoded));
            _forwardLogs(result.logs);
            return result;
          }
        }
      } catch (e) {
        _devDaemonBaseUrl = null;
        AppLogger.warn(
          'RustEngine',
          'Dev daemon ($daemonUrl) unreachable ($e); falling back to FFI/Dart',
        );
      }
    }

    final libPath = _resolvedLibPath;
    if (libPath == null || _bindings == null) return null;

    try {
      final rawReq = jsonEncode(request);
      final rawResp = await _runNativeEngineInvokeInIsolate(libPath, rawReq);
      final decoded = jsonDecode(rawResp);
      if (decoded is Map) {
        final result =
            EngineCallResult.fromJson(Map<String, dynamic>.from(decoded));
        _forwardLogs(result.logs);
        return result;
      }
    } catch (e) {
      AppLogger.warn('RustEngine', 'Isolate FFI invokeAsync failed: $e');
    }
    return null;
  }

  /// Streams `.db.zst`, `.db.gz`, or raw `.db` from [inputPath] to [outputPath]
  /// in Rust, verifying the `SQLite format 3\0` header and returning the
  /// compressed artifact SHA-256 and final uncompressed byte size.
  Future<({String sha256Compressed, int sizeBytes})?> unpackDatabase({
    required String inputPath,
    required String outputPath,
  }) async {
    final res = await invokeAsync({
      'op': 'unpack_database',
      'input_path': inputPath,
      'output_path': outputPath,
    });
    if (res == null) return null;
    if (!res.ok) {
      throw FormatException(res.error ?? 'Rust unpack_database failed');
    }
    final data = res.data;
    if (data == null) return null;
    final sha = data['sha256_compressed']?.toString() ?? '';
    final sizeRaw = data['size_bytes'];
    final size = sizeRaw is int
        ? sizeRaw
        : (int.tryParse(sizeRaw?.toString() ?? '') ?? 0);
    return (sha256Compressed: sha, sizeBytes: size);
  }

  /// Computes deterministic 64-dim L2-normalized feature-hashed embeddings
  /// (base64-encoded 256-byte Float32 blobs) for a batch of items.
  /// Automatically chunks large batches (e.g. 10,000+ items) into 500-item slices
  /// to keep memory allocations bounded and prevent GC thrashing / OOM.
  Future<List<String>?> computeBatchEmbeddings(
    List<Map<String, dynamic>> items, {
    int chunkSize = 500,
  }) async {
    if (items.isEmpty) return const [];
    if (items.length <= chunkSize) {
      return _computeBatchEmbeddingsSingle(items);
    }
    final results = <String>[];
    for (var i = 0; i < items.length; i += chunkSize) {
      final end = (i + chunkSize < items.length) ? i + chunkSize : items.length;
      final chunk = items.sublist(i, end);
      final res = await _computeBatchEmbeddingsSingle(chunk);
      if (res == null) return null;
      results.addAll(res);
    }
    return results;
  }

  Future<List<String>?> _computeBatchEmbeddingsSingle(
    List<Map<String, dynamic>> items,
  ) async {
    final res = await invokeAsync({
      'op': 'compute_batch_embeddings',
      'items': items,
    });
    if (res == null || !res.ok || res.data == null) return null;
    final list = res.data!['embeddings'];
    if (list is List) {
      return list.map((e) => e.toString()).toList();
    }
    return null;
  }
}

class _NativeBindings {
  final ffi.DynamicLibrary lib;
  late final _VersionDart _version;
  late final _InvokeDart _invoke;
  late final _DrainLogsDart _drainLogs;
  late final _FreeStringDart _freeString;

  _NativeBindings(this.lib) {
    _version = lib
        .lookupFunction<_VersionNative, _VersionDart>('fensy_engine_version');
    _invoke =
        lib.lookupFunction<_InvokeNative, _InvokeDart>('fensy_engine_invoke');
    _drainLogs = lib.lookupFunction<_DrainLogsNative, _DrainLogsDart>(
        'fensy_engine_drain_logs');
    _freeString = lib.lookupFunction<_FreeStringNative, _FreeStringDart>(
        'fensy_engine_free_string');
  }

  String version() {
    final ptr = _version();
    return _takeCString(ptr);
  }

  String invokeJson(String rawJson) {
    final reqPtr = _toCString(rawJson);
    try {
      final respPtr = _invoke(reqPtr);
      return _takeCString(respPtr);
    } finally {
      _freeDartCString(reqPtr);
    }
  }

  String drainLogsJson() {
    final ptr = _drainLogs();
    return _takeCString(ptr);
  }

  String _takeCString(ffi.Pointer<ffi.Uint8> ptr, {int maxLen = 67108864}) {
    if (ptr == ffi.nullptr) return '';
    try {
      var len = 0;
      while (len < maxLen && ptr[len] != 0) {
        len++;
      }
      if (len >= maxLen) return '';
      final bytes = ptr.asTypedList(len);
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      _freeString(ptr);
    }
  }

  static ffi.Pointer<ffi.Uint8> _toCString(String s) {
    final units = utf8.encode(s);
    // Allocate via sqlite_open's underlying process heap or Dart FFI
    // Wait: let's use standard Windows GlobalAlloc / libc malloc so we don't need external ffi package!
    final ptr = _NativeAllocator.allocate(units.length + 1);
    final list = ptr.asTypedList(units.length + 1);
    list.setAll(0, units);
    list[units.length] = 0;
    return ptr;
  }

  static void _freeDartCString(ffi.Pointer<ffi.Uint8> ptr) {
    _NativeAllocator.free(ptr);
  }
}

typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr size);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int size);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Uint8> ptr);

abstract final class _NativeAllocator {
  static final ffi.DynamicLibrary _stdlib = Platform.isWindows
      ? ffi.DynamicLibrary.open('msvcrt.dll')
      : ffi.DynamicLibrary.process();

  static final _MallocDart _malloc =
      _stdlib.lookupFunction<_MallocNative, _MallocDart>('malloc');
  static final _FreeDart _free =
      _stdlib.lookupFunction<_FreeNative, _FreeDart>('free');

  static ffi.Pointer<ffi.Uint8> allocate(int byteCount) {
    // ignore: unused_local_variable
    final _ = sqlite_open.open;
    final ptr = _malloc(byteCount);
    if (ptr == ffi.nullptr) {
      throw OutOfMemoryError();
    }
    return ptr;
  }

  static void free(ffi.Pointer<ffi.Uint8> ptr) {
    if (ptr != ffi.nullptr) {
      _free(ptr);
    }
  }
}

Future<String> _runNativeEngineInvokeInIsolate(String libPath, String rawReq) {
  return Isolate.run<String>(() {
    final lib = ffi.DynamicLibrary.open(libPath);
    final isolateBindings = _NativeBindings(lib);
    return isolateBindings.invokeJson(rawReq);
  });
}
