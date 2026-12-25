import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

abstract final class AppPaths {
  static String? _customRootDir;

  static void setCustomRootDir(String path) {
    _customRootDir = path;
  }

  static bool get isTestEnvironment =>
      Platform.environment.containsKey('FLUTTER_TEST');

  /// The root fixed data directory for Fensy.
  /// - Windows: %APPDATA%\Fensy (e.g. C:\Users\<User>\AppData\Roaming\Fensy)
  /// - Linux: ~/.config/fensy
  /// - macOS: ~/Library/Application Support/Fensy
  /// - Mobile: getApplicationSupportDirectory()
  static Future<String> get rootDir async {
    if (_customRootDir != null) {
      return _ensureDir(_customRootDir!);
    }

    if (isTestEnvironment) {
      return _ensureDir(p.join(Directory.systemTemp.path, 'fensy_test'));
    }

    if (Platform.isWindows) {
      final appData = Platform.environment['APPDATA'];
      if (appData != null && appData.isNotEmpty) {
        return _ensureDir(p.join(appData, 'Fensy'));
      }
    } else if (Platform.isLinux) {
      final xdg = Platform.environment['XDG_CONFIG_HOME'];
      final home = Platform.environment['HOME'];
      if (xdg != null && xdg.isNotEmpty) {
        return _ensureDir(p.join(xdg, 'fensy'));
      } else if (home != null && home.isNotEmpty) {
        return _ensureDir(p.join(home, '.config', 'fensy'));
      }
    } else if (Platform.isMacOS) {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        return _ensureDir(p.join(home, 'Library', 'Application Support', 'Fensy'));
      }
    }

    try {
      final dir = await getApplicationSupportDirectory();
      return _ensureDir(dir.path);
    } catch (_) {
      return _ensureDir(p.join(Directory.systemTemp.path, 'fensy'));
    }
  }

  static Future<String> get configDir async =>
      _ensureDir(p.join(await rootDir, 'config'));

  static Future<String> get binDir async =>
      _ensureDir(p.join(await rootDir, 'bin'));

  static Future<String> get pluginsDir async =>
      _ensureDir(p.join(await rootDir, 'plugins'));

  static Future<String> get databasesDir async =>
      _ensureDir(p.join(await rootDir, 'databases'));

  static Future<String> get cacheDir async =>
      _ensureDir(p.join(await rootDir, 'cache'));

  static Future<String> get downloadsDir async =>
      _ensureDir(p.join(await rootDir, 'downloads'));

  static Future<String> get logsDir async =>
      _ensureDir(p.join(await rootDir, 'logs'));

  static String _ensureDir(String path) {
    try {
      final dir = Directory(path);
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
    } catch (_) {}
    return path;
  }
}
