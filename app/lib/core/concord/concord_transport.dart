import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:fensy/core/concord/concord_ipc_auth.dart';
import 'package:sqlite3/open.dart' as sqlite_open;

/// Bidirectional framed message transport to an embedded Concord core.
abstract interface class ConcordTransport {
  Stream<Uint8List> get frames;
  Stream<Object> get errors;
  Future<void> get onClosed;
  bool get isConnected;
  int? get processId;
  void send(Uint8List frame);
  Future<void> close();
}

/// Desktop transport launching `concord` / `fensyCore.exe` as a child process
/// connected over an authenticated loopback TCP socket with `u32` LE length
/// framing (`crates/ipc`).
class ConcordDesktopIpcTransport implements ConcordTransport {
  ConcordDesktopIpcTransport._({
    required Process process,
    required Socket socket,
    required String pidFilePath,
    required StreamController<Uint8List> framesController,
    required StreamController<Object> errorsController,
    required Completer<void> closedCompleter,
  })  : _process = process,
        _socket = socket,
        _pidFilePath = pidFilePath,
        _frames = framesController,
        _errors = errorsController,
        _closed = closedCompleter;

  static const int _maxFrameBytes = 64 * 1024 * 1024;

  final Process _process;
  final Socket _socket;
  final String _pidFilePath;
  final StreamController<Uint8List> _frames;
  final StreamController<Object> _errors;
  final Completer<void> _closed;
  StreamSubscription<Uint8List>? _socketSub;
  bool _isConnected = true;
  Future<void>? _closeFuture;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<Object> get errors => _errors.stream;

  @override
  Future<void> get onClosed => _closed.future;

  @override
  bool get isConnected => _isConnected;

  @override
  int? get processId => _process.pid;

  static Future<ConcordDesktopIpcTransport> connect({
    required String executablePath,
    required String pidFilePath,
    void Function(String line, {required bool isStderr})? onProcessLog,
    Duration handshakeTimeout = const Duration(seconds: 10),
  }) async {
    final server = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
    );

    final token = ConcordIpcHandshake.generateToken();
    final handshake = ConcordIpcHandshake(token);
    Process? process;
    Socket? socket;

    try {
      final firstClient = server.first.timeout(handshakeTimeout);
      process = await Process.start(
        executablePath,
        ['${server.port}'],
      );
      process.stdin.write('$token\n');
      await process.stdin.flush();
      await process.stdin.close();

      try {
        await File(pidFilePath).writeAsString('${process.pid}');
      } catch (_) {}

      process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(
        (line) {
          final text = line.trim();
          if (text.isNotEmpty) {
            onProcessLog?.call(text, isStderr: false);
          }
        },
        onError: (_) {},
      );
      process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(
        (line) {
          final text = line.trim();
          if (text.isNotEmpty) {
            onProcessLog?.call(text, isStderr: true);
          }
        },
        onError: (_) {},
      );

      final earlyExit = process.exitCode.then<Socket?>((code) => null);
      final accepted = firstClient.then<Socket?>((s) => s);
      socket = await Future.any<Socket?>([accepted, earlyExit]);
      await server.close();

      if (socket == null) {
        final code = await process.exitCode.timeout(
          const Duration(milliseconds: 500),
          onTimeout: () => -1,
        );
        throw StateError('Concord process exited before IPC connect (code $code)');
      }

      if (!socket.remoteAddress.isLoopback) {
        socket.destroy();
        throw const ConcordIpcAuthException(
          'Rejected non-loopback IPC connection',
        );
      }

      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}

      final framesController = StreamController<Uint8List>.broadcast();
      final errorsController = StreamController<Object>.broadcast();
      final closedCompleter = Completer<void>();

      final transport = ConcordDesktopIpcTransport._(
        process: process,
        socket: socket,
        pidFilePath: pidFilePath,
        framesController: framesController,
        errorsController: errorsController,
        closedCompleter: closedCompleter,
      );

      final handshakeDone = Completer<void>();
      final reader = _LengthPrefixedReader(
        maxFrameBytes: _maxFrameBytes,
        onFrame: (payload) {
          if (!handshake.isComplete) {
            try {
              final reply = handshake.receive(payload);
              if (reply != null) {
                transport.send(reply);
              }
              if (handshake.isComplete && !handshakeDone.isCompleted) {
                handshakeDone.complete();
              }
            } catch (e, st) {
              if (!handshakeDone.isCompleted) {
                handshakeDone.completeError(e, st);
              }
              unawaited(transport._handleDisconnect(e));
            }
            return;
          }
          if (!framesController.isClosed) {
            framesController.add(payload);
          }
        },
        onError: (e) {
          if (!handshakeDone.isCompleted) {
            handshakeDone.completeError(e);
          }
          unawaited(transport._handleDisconnect(e));
        },
      );

      transport._socketSub = socket.listen(
        reader.addChunk,
        onError: (Object err) {
          if (!handshakeDone.isCompleted) {
            handshakeDone.completeError(err);
          }
          unawaited(transport._handleDisconnect(err));
        },
        onDone: () {
          if (!handshakeDone.isCompleted) {
            handshakeDone.completeError(
              StateError('IPC socket closed before handshake completed'),
            );
          }
          unawaited(transport._handleDisconnect());
        },
        cancelOnError: true,
      );

      process.exitCode.then((code) {
        if (!handshakeDone.isCompleted) {
          handshakeDone.completeError(
            StateError('Concord exited during handshake (code $code)'),
          );
        }
        unawaited(
          transport._handleDisconnect(
            StateError('Concord process exited with code $code'),
          ),
        );
      });

      await handshakeDone.future.timeout(handshakeTimeout);
      return transport;
    } catch (e) {
      try {
        await server.close();
      } catch (_) {}
      try {
        socket?.destroy();
      } catch (_) {}
      if (process != null) {
        await _terminateProcess(process);
      }
      try {
        final pidFile = File(pidFilePath);
        if (await pidFile.exists()) {
          await pidFile.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  @override
  void send(Uint8List frame) {
    if (!_isConnected) {
      throw StateError('Concord IPC transport is closed');
    }
    final header = ByteData(4)..setUint32(0, frame.length, Endian.little);
    final packet = Uint8List(4 + frame.length);
    packet.setRange(0, 4, header.buffer.asUint8List());
    packet.setRange(4, packet.length, frame);
    _socket.add(packet);
  }

  Future<void> _handleDisconnect([Object? error]) async {
    if (!_isConnected) return;
    _isConnected = false;
    if (error != null && !_errors.isClosed) {
      _errors.add(error);
    }
    try {
      await _socketSub?.cancel();
    } catch (_) {}
    _socketSub = null;
    try {
      _socket.destroy();
    } catch (_) {}
    try {
      final pidFile = File(_pidFilePath);
      if (await pidFile.exists()) {
        await pidFile.delete();
      }
    } catch (_) {}
    if (!_frames.isClosed) {
      await _frames.close();
    }
    if (!_errors.isClosed) {
      await _errors.close();
    }
    if (!_closed.isCompleted) {
      _closed.complete();
    }
  }

  @override
  Future<void> close() {
    final existing = _closeFuture;
    if (existing != null) return existing;
    final future = _closeInternal();
    _closeFuture = future;
    return future;
  }

  Future<void> _closeInternal() async {
    final wasConnected = _isConnected;
    _isConnected = false;
    try {
      await _socketSub?.cancel();
    } catch (_) {}
    _socketSub = null;
    try {
      _socket.destroy();
    } catch (_) {}
    await _terminateProcess(_process);
    try {
      final pidFile = File(_pidFilePath);
      if (await pidFile.exists()) {
        await pidFile.delete();
      }
    } catch (_) {}
    if (wasConnected || !_closed.isCompleted) {
      if (!_frames.isClosed) {
        await _frames.close();
      }
      if (!_errors.isClosed) {
        await _errors.close();
      }
      if (!_closed.isCompleted) {
        _closed.complete();
      }
    }
  }

  static Future<void> _terminateProcess(Process process) async {
    final pid = process.pid;
    if (Platform.isWindows) {
      try {
        await Process.run('taskkill', ['/F', '/T', '/PID', '$pid']);
      } catch (_) {
        try {
          process.kill();
        } catch (_) {}
      }
      return;
    }
    try {
      process.kill();
      await process.exitCode.timeout(const Duration(milliseconds: 600));
    } catch (_) {
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }
  }
}

class _LengthPrefixedReader {
  _LengthPrefixedReader({
    required this.maxFrameBytes,
    required this.onFrame,
    required this.onError,
  });

  final int maxFrameBytes;
  final void Function(Uint8List payload) onFrame;
  final void Function(Object error) onError;
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int _offset = 0;

  void addChunk(Uint8List chunk) {
    if (chunk.isEmpty) return;
    _buffer.add(chunk);
    _drain();
  }

  void _drain() {
    var data = _buffer.toBytes();
    while (data.length - _offset >= 4) {
      final length = ByteData.sublistView(data, _offset, _offset + 4)
          .getUint32(0, Endian.little);
      if (length > maxFrameBytes) {
        _buffer.clear();
        _offset = 0;
        onError(StateError('IPC frame exceeds max size ($length bytes)'));
        return;
      }
      final frameEnd = _offset + 4 + length;
      if (data.length < frameEnd) {
        break;
      }
      final payload = Uint8List.fromList(data.sublist(_offset + 4, frameEnd));
      _offset = frameEnd;
      onFrame(payload);
      if (_offset >= data.length) {
        _buffer.clear();
        _offset = 0;
        return;
      }
    }
    if (_offset > 0) {
      final remaining = Uint8List.fromList(data.sublist(_offset));
      _buffer.clear();
      _buffer.add(remaining);
      _offset = 0;
    }
  }
}

// --- Android in-process FFI transport (`libconcord.so`) ---

typedef _ConcordStartNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> onThreadStart,
  ffi.Pointer<ffi.Void> context,
);
typedef _ConcordStartDart = int Function(
  ffi.Pointer<ffi.Void> onThreadStart,
  ffi.Pointer<ffi.Void> context,
);

typedef _ConcordInitDartApiNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void> data,
);
typedef _ConcordInitDartApiDart = int Function(
  ffi.Pointer<ffi.Void> data,
);

typedef _ConcordOpenNative = ffi.Uint64 Function(ffi.Int64 port);
typedef _ConcordOpenDart = int Function(int port);

typedef _ConcordSendNative = ffi.Int32 Function(
  ffi.Uint64 session,
  ffi.Pointer<ffi.Uint8> data,
  ffi.Size len,
);
typedef _ConcordSendDart = int Function(
  int session,
  ffi.Pointer<ffi.Uint8> data,
  int len,
);

typedef _ConcordCloseNative = ffi.Void Function(ffi.Uint64 session);
typedef _ConcordCloseDart = void Function(int session);

typedef _MallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr size);
typedef _MallocDart = ffi.Pointer<ffi.Uint8> Function(int size);
typedef _FreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8> ptr);
typedef _FreeDart = void Function(ffi.Pointer<ffi.Uint8> ptr);

abstract final class _PosixAllocator {
  static final ffi.DynamicLibrary _stdlib = Platform.isWindows
      ? ffi.DynamicLibrary.open('msvcrt.dll')
      : ffi.DynamicLibrary.process();

  static final _MallocDart _malloc =
      _stdlib.lookupFunction<_MallocNative, _MallocDart>('malloc');
  static final _FreeDart _free =
      _stdlib.lookupFunction<_FreeNative, _FreeDart>('free');

  static ffi.Pointer<ffi.Uint8> allocate(int byteCount) {
    // Keep sqlite_open referenced identically to FensyEngineBridge so linker
    // symbols remain live on Android.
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

class _ConcordFfiBindings {
  _ConcordFfiBindings(ffi.DynamicLibrary library)
      : start = library.lookupFunction<_ConcordStartNative, _ConcordStartDart>(
          'concord_start',
        ),
        initDartApi = library
            .lookupFunction<_ConcordInitDartApiNative, _ConcordInitDartApiDart>(
          'concord_init_dart_api',
          isLeaf: true,
        ),
        open = library.lookupFunction<_ConcordOpenNative, _ConcordOpenDart>(
          'concord_open',
          isLeaf: true,
        ),
        send = library.lookupFunction<_ConcordSendNative, _ConcordSendDart>(
          'concord_send',
          isLeaf: true,
        ),
        close = library.lookupFunction<_ConcordCloseNative, _ConcordCloseDart>(
          'concord_close',
          isLeaf: true,
        );

  final _ConcordStartDart start;
  final _ConcordInitDartApiDart initDartApi;
  final _ConcordOpenDart open;
  final _ConcordSendDart send;
  final _ConcordCloseDart close;
}

/// Android in-process transport speaking JSON-RPC directly to `libconcord.so`
/// via `dart:ffi` + `Dart_PostCObject` (`crates/ffi`).
class ConcordAndroidFfiTransport implements ConcordTransport {
  ConcordAndroidFfiTransport._({
    required _ConcordFfiBindings bindings,
    required ReceivePort port,
    required int session,
    required StreamController<Uint8List> frames,
    required StreamController<Object> errors,
    required Completer<void> closed,
  })  : _bindings = bindings,
        _port = port,
        _session = session,
        _frames = frames,
        _errors = errors,
        _closed = closed;

  static _ConcordFfiBindings? _cachedBindings;
  static bool _coreStarted = false;
  static bool _dartApiInitialized = false;

  final _ConcordFfiBindings _bindings;
  final ReceivePort _port;
  int _session;
  final StreamController<Uint8List> _frames;
  final StreamController<Object> _errors;
  final Completer<void> _closed;
  bool _isConnected = true;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<Object> get errors => _errors.stream;

  @override
  Future<void> get onClosed => _closed.future;

  @override
  bool get isConnected => _isConnected && _session != 0;

  @override
  int? get processId => null;

  static Future<ConcordAndroidFfiTransport> connect({
    String libraryPath = 'libconcord.so',
  }) async {
    final bindings = _cachedBindings ??= _ConcordFfiBindings(
      ffi.DynamicLibrary.open(libraryPath),
    );

    if (!_coreStarted) {
      final rc = bindings.start(ffi.nullptr, ffi.nullptr);
      if (rc != 0) {
        throw StateError('concord_start failed (rc=$rc)');
      }
      _coreStarted = true;
    }

    if (!_dartApiInitialized) {
      final rc = bindings.initDartApi(ffi.NativeApi.initializeApiDLData);
      if (rc != 0) {
        throw StateError('concord_init_dart_api failed (rc=$rc)');
      }
      _dartApiInitialized = true;
    }

    final port = ReceivePort();
    final session = bindings.open(port.sendPort.nativePort);
    if (session == 0) {
      port.close();
      throw StateError('concord_open refused to open a session');
    }

    final frames = StreamController<Uint8List>.broadcast();
    final errors = StreamController<Object>.broadcast();
    final closed = Completer<void>();

    final transport = ConcordAndroidFfiTransport._(
      bindings: bindings,
      port: port,
      session: session,
      frames: frames,
      errors: errors,
      closed: closed,
    );

    port.listen(
      (message) {
        if (message is Uint8List && !frames.isClosed) {
          frames.add(message);
        }
      },
      onError: (Object err) {
        if (!errors.isClosed) {
          errors.add(err);
        }
      },
      onDone: () {
        unawaited(transport.close());
      },
    );

    return transport;
  }

  @override
  void send(Uint8List frame) {
    final session = _session;
    if (!_isConnected || session == 0) {
      throw StateError('Concord FFI session is closed');
    }
    final buffer = _PosixAllocator.allocate(frame.isEmpty ? 1 : frame.length);
    try {
      if (frame.isNotEmpty) {
        buffer.asTypedList(frame.length).setAll(0, frame);
      }
      final ok = _bindings.send(session, buffer, frame.length) != 0;
      if (!ok) {
        final err = StateError('Concord FFI session $session closed by core');
        if (!_errors.isClosed) {
          _errors.add(err);
        }
        unawaited(close());
        throw err;
      }
    } finally {
      _PosixAllocator.free(buffer);
    }
  }

  @override
  Future<void> close() async {
    final session = _session;
    if (session == 0 && !_isConnected) return;
    _isConnected = false;
    _session = 0;
    if (session != 0) {
      try {
        _bindings.close(session);
      } catch (_) {}
    }
    try {
      _port.close();
    } catch (_) {}
    if (!_frames.isClosed) {
      await _frames.close();
    }
    if (!_errors.isClosed) {
      await _errors.close();
    }
    if (!_closed.isCompleted) {
      _closed.complete();
    }
  }
}
