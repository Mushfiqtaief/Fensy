import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/security/encrypted_db_vault.dart';
import 'package:fensy/player/playback_state.dart';
import 'package:fensy/player/player_factory.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/views/downloads/downloads_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'FensyEncryptedDbVfs opens legacy-key DB when legacyMasterKey fallback matches',
    () async {
      final tmpDir = await Directory.systemTemp.createTemp('fensy_legacy_key_');
      addTearDown(() async {
        try {
          if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
        } catch (_) {}
      });

      final stagingPath = p.join(tmpDir.path, 'plain.sqlite');
      final db = sqlite3.open(stagingPath);
      db.execute('''
        CREATE TABLE media_items (id TEXT PRIMARY KEY, title TEXT NOT NULL);
        INSERT INTO media_items (id, title) VALUES ('m1', 'Legacy Vault Item');
      ''');
      db.dispose();

      final plainBytes = await File(stagingPath).readAsBytes();
      await File(stagingPath).delete();

      final oldKey = Uint8List.fromList(List.generate(32, (i) => i + 1));
      final newKey = Uint8List.fromList(List.generate(32, (i) => i + 100));
      final wrongKey = Uint8List.fromList(List.generate(32, (i) => 255 - i));

      final vaultPath = p.join(tmpDir.path, 'opaque_legacy.fsv');
      await Fsvp1Storage.writeEncryptedFromBytes(plainBytes, vaultPath, oldKey);
      expect(Fsvp1Storage.containerFormatLabel(vaultPath), 'FSVP2');

      // Register with newKey + wrong legacy -> must fail with SqliteException.
      FensyEncryptedDbVfs.ensureRegistered(newKey, legacyMasterKey: wrongKey);
      expect(
        () {
          final opened = sqlite3.open(
            vaultPath,
            vfs: FensyEncryptedDbVfs.vfsName,
            mode: OpenMode.readOnly,
          );
          opened.dispose();
        },
        throwsA(isA<SqliteException>()),
      );

      // Register with newKey + valid legacy oldKey -> must open cleanly.
      FensyEncryptedDbVfs.ensureRegistered(newKey, legacyMasterKey: oldKey);
      final opened = sqlite3.open(
        vaultPath,
        vfs: FensyEncryptedDbVfs.vfsName,
        mode: OpenMode.readOnly,
      );
      try {
        final rows = opened.select('SELECT title FROM media_items WHERE id = ?', ['m1']);
        expect(rows.length, 1);
        expect(rows.first['title'], 'Legacy Vault Item');
      } finally {
        opened.dispose();
      }
    },
  );

  test(
    'AppLogger.revision continues incrementing once ring buffer is saturated at maxLogs',
    () {
      AppLogger.instance.clear();
      for (var i = 0; i < AppLogger.maxLogs + 25; i++) {
        AppLogger.debug('RevisionTest', 'msg $i');
      }
      expect(AppLogger.instance.logs.length, AppLogger.maxLogs);
      final before = AppLogger.instance.revision;
      AppLogger.debug('RevisionTest', 'after cap 1');
      AppLogger.debug('RevisionTest', 'after cap 2');
      expect(AppLogger.instance.logs.length, AppLogger.maxLogs);
      expect(AppLogger.instance.revision, before + 2);
      AppLogger.instance.clear();
    },
  );

  test(
    'PlaybackNotifier.seekBy clamps below zero and closePlayer preserves user prefs',
    () async {
      SharedPreferences.setMockInitialValues({
        'fensy_playback_speed': 1.25,
        'fensy_sub_font_size': 38.0,
        'fensy_sub_has_background': false,
      });

      final notifier = PlaybackNotifier(
        customPlayer: PlayerFactory.createPlayer(),
      );
      addTearDown(notifier.dispose);

      // Allow async _loadSavedRate() to settle.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await notifier.openMedia(
        url: 'http://example.com/movie.mkv',
        title: 'Seek Clamp Test',
      );
      await notifier.seek(const Duration(seconds: 3));
      await notifier.seekBy(const Duration(seconds: -10));
      expect(notifier.state.position, Duration.zero);

      notifier.closePlayer();
      expect(notifier.state.mediaUrl, isNull);
      expect(notifier.state.rate, 1.25);
      expect(notifier.state.subFontSize, 38.0);
      expect(notifier.state.subHasBackground, isFalse);
    },
  );

  test(
    'downloadMediaStatusProvider resolves completed status via O(1) index across keys',
    () async {
      final task = DownloadTask(
        id: 'dl_1',
        mediaId: 'tt1234',
        pluginId: 'bdix.circleftp',
        mediaTitle: 'Sample Film',
        mediaType: MediaType.movie,
        title: 'Sample Film',
        status: DownloadStatus.completed,
        localThumbnailPath: '/cache/thumb.jpg',
      );
      SharedPreferences.setMockInitialValues({
        'fensy_downloads_tasks': jsonEncode([task.toJson()]),
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);

      container.read(downloadsProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        container.read(downloadMediaStatusProvider('dl_1')),
        (true, '/cache/thumb.jpg'),
      );
      expect(
        container.read(downloadMediaStatusProvider('tt1234')),
        (true, '/cache/thumb.jpg'),
      );
      expect(
        container.read(downloadMediaStatusProvider('bdix.circleftp:tt1234')),
        (true, '/cache/thumb.jpg'),
      );
      expect(
        container.read(downloadMediaStatusProvider('missing')),
        (false, null),
      );
    },
  );
}
