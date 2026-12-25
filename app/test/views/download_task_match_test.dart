import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/views/downloads/downloads_state.dart';

void main() {
  group('DownloadTask media matching', () {
    test('completed episode task is found by mediaId + season/episode',
        () {
      const task = DownloadTask(
        id: 'test-dune_677816696',
        mediaId: 'test-dune',
        mediaTitle: 'Dune: Part Two',
        mediaType: MediaType.series,
        seasonNum: 1,
        episodeNum: 1,
        episodeTitle: 'S1E1',
        title: 'Dune - S1E1',
        url: 'http://ftp.example.test/FILE/S01E01.mkv',
        pluginName: 'CircleFTP',
        status: DownloadStatus.completed,
        localFilePath: '/downloads/test-dune_677816696_S1E1.mkv',
      );

      final match = DownloadTask.findFor(
        [],
        mediaId: 'test-dune',
        seasonNum: 1,
        episodeNum: 1,
      );
      expect(match, isNull);

      final found = DownloadTask.findFor(
        [task],
        mediaId: 'test-dune',
        seasonNum: 1,
        episodeNum: 1,
      );
      expect(found, isNotNull);
      expect(found!.isCompleted, isTrue);
    });

    test('matching prefers exact episode over other episodes of same series',
        () {
      final tasks = [
        const DownloadTask(
          id: 'test-dune_111',
          mediaId: 'test-dune',
          mediaType: MediaType.series,
          seasonNum: 1,
          episodeNum: 1,
          title: 'Dune - S1E1',
          url: 'http://ftp.example.test/FILE/S01E01.mkv',
          pluginName: 'CircleFTP',
          status: DownloadStatus.completed,
          localFilePath: '/downloads/a.mkv',
        ),
        const DownloadTask(
          id: 'test-dune_222',
          mediaId: 'test-dune',
          mediaType: MediaType.series,
          seasonNum: 1,
          episodeNum: 2,
          title: 'Dune - S1E2',
          url: 'http://ftp.example.test/FILE/S01E02.mkv',
          pluginName: 'CircleFTP',
          status: DownloadStatus.completed,
          localFilePath: '/downloads/b.mkv',
        ),
      ];

      final ep2 = DownloadTask.findFor(
        tasks,
        mediaId: 'test-dune',
        seasonNum: 1,
        episodeNum: 2,
      );
      expect(ep2!.id, 'test-dune_222');

      final noEp3 = DownloadTask.findFor(
        tasks,
        mediaId: 'test-dune',
        seasonNum: 1,
        episodeNum: 3,
      );
      expect(noEp3, isNull);
    });

    test('movie task (no season/episode) matches by mediaId alone', () {
      const task = DownloadTask(
        id: 'test-movie_999',
        mediaId: 'test-movie',
        mediaType: MediaType.movie,
        title: 'Some Movie',
        url: 'http://ftp.example.test/FILE/movie.mp4',
        pluginName: 'CircleFTP',
        status: DownloadStatus.completed,
        localFilePath: '/downloads/movie.mp4',
      );

      final found = DownloadTask.findFor([task], mediaId: 'test-movie');
      expect(found, isNotNull);
      expect(found!.id, 'test-movie_999');

      final notFound = DownloadTask.findFor([task], mediaId: 'other');
      expect(notFound, isNull);
    });

    test('legacy task without mediaId falls back to id-based extraction', () {
      const task = DownloadTask(
        id: 'test-legacy_12345',
        title: 'Legacy Movie',
        url: 'http://ftp.example.test/FILE/movie.mp4',
        pluginName: 'CircleFTP',
        status: DownloadStatus.completed,
        localFilePath: '/downloads/legacy.mkv',
      );

      final found = DownloadTask.findFor([task], mediaId: 'test-legacy');
      expect(found, isNotNull);
    });

    test('legacy compound id keeps underscores in media part', () {
      const task = DownloadTask(
        id: 'movie_123_99999',
        title: 'Compound',
        url: 'http://ftp.example.test/FILE/x.mp4',
        pluginName: 'CircleFTP',
        status: DownloadStatus.completed,
      );

      final found = DownloadTask.findFor([task], mediaId: 'movie_123');
      expect(found, isNotNull);
    });

    test('byUrl finds tasks by exact remote url match', () {
      const task = DownloadTask(
        id: 'test-dune_111',
        mediaId: 'test-dune',
        title: 'Dune',
        url: 'http://ftp.example.test/FILE/S01E01.mkv',
        pluginName: 'CircleFTP',
        status: DownloadStatus.completed,
      );

      final found = DownloadTask.byUrl(
        [task],
        'http://ftp.example.test/FILE/S01E01.mkv',
      );
      expect(found, isNotNull);

      final none = DownloadTask.byUrl([task], 'http://other/episode.mkv');
      expect(none, isNull);
    });

    test('downloading task counts as existing for idempotency check', () {
      const task = DownloadTask(
        id: 'test-dune_111',
        mediaId: 'test-dune',
        mediaType: MediaType.series,
        seasonNum: 1,
        episodeNum: 1,
        title: 'Dune - S1E1',
        url: 'http://ftp.example.test/FILE/S01E01.mkv',
        pluginName: 'CircleFTP',
        status: DownloadStatus.downloading,
        progress: 0.3,
      );

      final found = DownloadTask.findFor(
        [task],
        mediaId: 'test-dune',
        seasonNum: 1,
        episodeNum: 1,
      );
      expect(found, isNotNull);
      expect(found!.isDownloading, isTrue);
    });
  });
}
