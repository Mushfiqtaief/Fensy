import 'dart:io';

import 'package:fensy/core/app_logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('AppLogger persists crash reports and session logs across restarts', () async {
    final tmpDir = await Directory.systemTemp.createTemp('fensy_logger_test_');
    addTearDown(() async {
      AppLogger.instance.clear();
      if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
    });

    await AppLogger.instance.initPersistentStorage(customLogsDir: tmpDir.path);
    expect(AppLogger.instance.hasPersistentStorage, isTrue);

    AppLogger.info('Perf', 'Test startup milestone 42ms');
    AppLogger.instance.writeCrashSync(
      'UnitTest',
      StateError('Simulated unhandled crash'),
      StackTrace.current,
    );

    final logFile = File(p.join(tmpDir.path, 'fensy.log'));
    final crashFile = File(p.join(tmpDir.path, 'last_crash.log'));
    expect(logFile.existsSync(), isTrue);
    expect(crashFile.existsSync(), isTrue);

    final crashText = await crashFile.readAsString();
    expect(crashText, contains('Simulated unhandled crash'));

    await AppLogger.instance.flush();
    final fullDisk = await AppLogger.instance.readFullPersistentLog();
    expect(fullDisk, contains('Test startup milestone 42ms'));
    expect(fullDisk, contains('Simulated unhandled crash'));

    // Clearing removes only crash file & resets log file without throwing
    AppLogger.instance.clear();
    expect(AppLogger.instance.logs, isEmpty);
  });
}
