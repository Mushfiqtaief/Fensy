import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/app_paths.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('AppPaths provides consistent paths for root, config, bin, and plugins', () async {
    final root = await AppPaths.rootDir;
    final config = await AppPaths.configDir;
    final bin = await AppPaths.binDir;
    final plugins = await AppPaths.pluginsDir;
    final downloads = await AppPaths.downloadsDir;

    expect(root, isNotEmpty);
    expect(config, contains('config'));
    expect(bin, contains('bin'));
    expect(plugins, contains('plugins'));
    expect(downloads, contains('downloads'));
  });
}
