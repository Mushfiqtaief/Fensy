import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/views/downloads/downloads_state.dart';

void main() {
  group('DownloadTask createdAt determinism', () {
    test('default createdAt is stable across reads', () async {
      const task = DownloadTask(id: 'x', title: 'T', pluginName: 'P');

      final a = task.createdAt;
      final b = task.createdAt;
      expect(a.toIso8601String(), equals(b.toIso8601String()));

      await Future<void>.delayed(const Duration(milliseconds: 2));
      final c = task.createdAt;
      expect(c.toIso8601String(), equals(a.toIso8601String()));
    });
  });
}
