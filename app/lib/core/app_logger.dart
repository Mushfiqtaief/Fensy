import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:fensy/core/app_paths.dart';

enum LogLevel {
  debug,
  info,
  warning,
  error,
}

class LogEntry {
  final DateTime timestamp;
  final LogLevel level;
  final String tag;
  final String message;
  final String? error;

  const LogEntry({
    required this.timestamp,
    required this.level,
    required this.tag,
    required this.message,
    this.error,
  });

  String format() {
    final timeStr =
        '${timestamp.year.toString().padLeft(4, '0')}-'
        '${timestamp.month.toString().padLeft(2, '0')}-'
        '${timestamp.day.toString().padLeft(2, '0')} '
        '${timestamp.hour.toString().padLeft(2, '0')}:'
        '${timestamp.minute.toString().padLeft(2, '0')}:'
        '${timestamp.second.toString().padLeft(2, '0')}.'
        '${timestamp.millisecond.toString().padLeft(3, '0')}';
    final levelStr = level.name.toUpperCase().padRight(5);
    final tagStr = '[$tag]'.padRight(12);
    if (error != null) {
      return '$timeStr $levelStr $tagStr $message (Error: $error)';
    }
    return '$timeStr $levelStr $tagStr $message';
  }
}

class AppLogger {
  AppLogger._();
  static final instance = AppLogger._();

  static const int maxLogs = 1000;
  static const int _maxDiskBytes = 2 * 1024 * 1024; // 2 MB rotation cap
  static const int _tailReadBytes = 64 * 1024;
  static final RegExp _persistedLineRegex = RegExp(
    r'^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3})\s+(\w+)\s+\[([^\]]+)\]\s*(.*)$',
  );

  final ListQueue<LogEntry> _logs = ListQueue<LogEntry>(maxLogs);
  final _logStreamController = StreamController<LogEntry>.broadcast();

  File? _logFile;
  File? _crashFile;
  final List<String> _pendingLines = [];
  Timer? _flushTimer;
  bool _initializedDisk = false;
  bool _isFlushing = false;
  int _revision = 0;

  List<LogEntry> get logs => List.unmodifiable(_logs);
  int get revision => _revision;
  Stream<LogEntry> get logStream => _logStreamController.stream;
  String? get logFilePath => _logFile?.path;
  String? get crashFilePath => _crashFile?.path;
  bool get hasPersistentStorage => _initializedDisk;

  static Future<List<String>> _readTailLines(
    File file, {
    int maxBytes = _tailReadBytes,
    int maxLines = 250,
  }) async {
    final len = await file.length();
    if (len <= 0) return const [];
    final offset = len > maxBytes ? len - maxBytes : 0;
    final raf = await file.open(mode: FileMode.read);
    try {
      await raf.setPosition(offset);
      final bytes = await raf.read(len - offset);
      var text = utf8.decode(bytes, allowMalformed: true);
      if (offset > 0) {
        final firstNl = text.indexOf('\n');
        text = firstNl >= 0 ? text.substring(firstNl + 1) : '';
      }
      final lines = const LineSplitter().convert(text);
      if (lines.length <= maxLines) return lines;
      return lines.sublist(lines.length - maxLines);
    } finally {
      await raf.close();
    }
  }

  /// Mounts persistent file logging under `<logsDir>/fensy.log` and loads
  /// trailing lines from prior runs so crashes/ANRs survive restarts.
  Future<void> initPersistentStorage({String? customLogsDir}) async {
    if (customLogsDir == null && AppPaths.isTestEnvironment) return;
    try {
      final dirPath = customLogsDir ?? await AppPaths.logsDir;
      final dir = Directory(dirPath);
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }

      final logFile = File(p.join(dirPath, 'fensy.log'));
      final prevLogFile = File(p.join(dirPath, 'fensy.prev.log'));
      final crashFile = File(p.join(dirPath, 'last_crash.log'));

      if (logFile.existsSync() && logFile.lengthSync() > _maxDiskBytes) {
        try {
          if (prevLogFile.existsSync()) prevLogFile.deleteSync();
          logFile.renameSync(prevLogFile.path);
        } catch (_) {}
      }

      _logFile = logFile;
      _crashFile = crashFile;
      _initializedDisk = true;

      // Seed recent trailing lines from previous session(s) in O(64KB)
      final loadedLines = <String>[];
      if (logFile.existsSync()) {
        try {
          loadedLines.addAll(
            await _readTailLines(logFile, maxBytes: _tailReadBytes, maxLines: 250),
          );
        } catch (_) {}
      }
      if (crashFile.existsSync()) {
        try {
          final cLines = await _readTailLines(
            crashFile,
            maxBytes: _tailReadBytes,
            maxLines: 40,
          );
          if (cLines.isNotEmpty) {
            final seen = loadedLines.toSet();
            for (final line in cLines) {
              if (seen.add(line)) {
                loadedLines.add(line);
              }
            }
          }
        } catch (_) {}
      }

      if (loadedLines.isNotEmpty) {
        for (final line in loadedLines) {
          final parsed = _parsePersistedLine(line);
          if (parsed != null) {
            _enqueueInMemory(parsed);
          }
        }
      }

      final header =
          '=== Session started ${DateTime.now().toIso8601String()} (${Platform.operatingSystem}) ===';
      _pendingLines.add(header);
      await flush();

      _flushTimer?.cancel();
      _flushTimer = Timer.periodic(
        const Duration(milliseconds: 600),
        (_) => unawaited(flush()),
      );
    } catch (_) {}
  }

  static LogEntry? _parsePersistedLine(String raw) {
    final line = raw.trimRight();
    if (line.isEmpty) return null;
    if (line.startsWith('===')) {
      return LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.info,
        tag: 'Session',
        message: line,
      );
    }
    // Format: YYYY-MM-DD HH:mm:ss.mmm LEVEL [Tag] ...
    final m = _persistedLineRegex.firstMatch(line);
    if (m == null) {
      return LogEntry(
        timestamp: DateTime.now(),
        level: LogLevel.debug,
        tag: 'DiskLog',
        message: line,
      );
    }
    final ts = DateTime.tryParse(m.group(1)!.replaceFirst(' ', 'T')) ??
        DateTime.now();
    final lvlRaw = m.group(2)!.toLowerCase();
    final lvl = LogLevel.values.firstWhere(
      (v) => v.name == lvlRaw,
      orElse: () => LogLevel.info,
    );
    return LogEntry(
      timestamp: ts,
      level: lvl,
      tag: m.group(3)!.trim(),
      message: m.group(4)!,
    );
  }

  void _enqueueInMemory(LogEntry entry) {
    _logs.add(entry);
    while (_logs.length > maxLogs) {
      _logs.removeFirst();
    }
    _revision++;
  }

  Future<void> flush() async {
    if (!_initializedDisk || _logFile == null || _isFlushing) return;
    if (_pendingLines.isEmpty) return;
    _isFlushing = true;
    try {
      final batch = List<String>.from(_pendingLines);
      _pendingLines.clear();
      await _logFile!.writeAsString(
        '${batch.join('\n')}\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {
    } finally {
      _isFlushing = false;
    }
  }

  /// Synchronously writes a fatal exception + stack trace to both `fensy.log`
  /// and `last_crash.log` so diagnostics survive sudden termination/ANR.
  void writeCrashSync(
    String source,
    Object error, [
    StackTrace? stackTrace,
  ]) {
    final msg = '[$source] $error';
    final stackStr = stackTrace != null ? '\n$stackTrace' : '';
    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: LogLevel.error,
      tag: 'Crash',
      message: '$msg$stackStr',
    );
    _enqueueInMemory(entry);
    if (!_logStreamController.isClosed) {
      _logStreamController.add(entry);
    }
    if (_initializedDisk) {
      final formatted = entry.format();
      try {
        _logFile?.writeAsStringSync(
          '$formatted\n',
          mode: FileMode.append,
          flush: true,
        );
      } catch (_) {}
      try {
        _crashFile?.writeAsStringSync(
          '$formatted\n',
          mode: FileMode.append,
          flush: true,
        );
      } catch (_) {}
    }
  }

  Future<String> readFullPersistentLog() async {
    await flush();
    final buf = StringBuffer();
    if (_logFile != null && _logFile!.existsSync()) {
      try {
        buf.writeln(await _logFile!.readAsString());
      } catch (_) {}
    }
    if (buf.isEmpty && _logs.isNotEmpty) {
      for (final e in _logs) {
        buf.writeln(e.format());
      }
    }
    return buf.toString();
  }

  void log(
    LogLevel level,
    String tag,
    String message, [
    Object? error,
    StackTrace? stackTrace,
  ]) {
    final fullMsg = stackTrace != null && level == LogLevel.error
        ? '$message\n$stackTrace'
        : message;
    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: level,
      tag: tag,
      message: fullMsg,
      error: error?.toString(),
    );

    _enqueueInMemory(entry);

    if (_initializedDisk) {
      _pendingLines.add(entry.format());
      if (_pendingLines.length >= 25) {
        unawaited(flush());
      }
    }

    if (!_logStreamController.isClosed) {
      _logStreamController.add(entry);
    }

    if (kDebugMode) {
      // ignore: avoid_print
      print(entry.format());
    }
  }

  static void debug(String tag, String message) {
    instance.log(LogLevel.debug, tag, message);
  }

  static void info(String tag, String message) {
    instance.log(LogLevel.info, tag, message);
  }

  static void warn(String tag, String message) {
    instance.log(LogLevel.warning, tag, message);
  }

  static void error(
    String tag,
    String message, [
    Object? error,
    StackTrace? stackTrace,
  ]) {
    instance.log(LogLevel.error, tag, message, error, stackTrace);
  }

  void clear() {
    _logs.clear();
    _pendingLines.clear();
    if (_initializedDisk) {
      try {
        if (_logFile != null && _logFile!.existsSync()) {
          _logFile!.writeAsStringSync('', flush: true);
        }
        if (_crashFile != null && _crashFile!.existsSync()) {
          _crashFile!.deleteSync();
        }
      } catch (_) {}
    }
  }
}
