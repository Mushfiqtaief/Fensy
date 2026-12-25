import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/core/network/thumbnail_cache.dart';
import 'package:fensy/views/downloads/downloads_state.dart';

void main() {
  group('Thumbnail Caching and DownloadTask', () {
    test('AppThumbnailCache has 150MB quota cap and handles empty url', () async {
      expect(AppThumbnailCache.maxCacheBytes, equals(150 * 1024 * 1024));
      expect(AppThumbnailCache.lowWatermarkBytes, equals(135 * 1024 * 1024));
      final file = await AppThumbnailCache.getCachedFile('');
      expect(file, isNull);
    });

    test('DownloadTask persists localThumbnailPath through copyWith and JSON serialization', () {
      const task = DownloadTask(
        id: '12345',
        title: 'Jujutsu Kaisen',
        url: 'http://example.com/stream.mkv',
        pluginName: 'Circle FTP',
        posterUrl: 'http://example.com/poster.jpg',
        localFilePath: r'C:\Downloads\12345.mkv',
        localThumbnailPath: r'C:\Downloads\12345_thumb.jpg',
      );

      expect(task.localThumbnailPath, equals(r'C:\Downloads\12345_thumb.jpg'));

      final json = task.toJson();
      expect(json['localThumbnailPath'], equals(r'C:\Downloads\12345_thumb.jpg'));

      final restored = DownloadTask.fromJson(json);
      expect(restored.localThumbnailPath, equals(r'C:\Downloads\12345_thumb.jpg'));

      final updated = restored.copyWith(localThumbnailPath: r'C:\Downloads\new_thumb.jpg');
      expect(updated.localThumbnailPath, equals(r'C:\Downloads\new_thumb.jpg'));
    });

    test('CachedThumbnailImage never forces dual decode dimensions that stretch aspect ratio', () {
      final defaultDims = CachedThumbnailImage.resolveDecodeDimensions();
      expect(defaultDims.width, equals(480));
      expect(defaultDims.height, isNull);

      final dualDims = CachedThumbnailImage.resolveDecodeDimensions(
        cacheWidth: 360,
        cacheHeight: 540,
      );
      expect(dualDims.width, equals(360));
      expect(dualDims.height, isNull);

      final heightOnlyDims = CachedThumbnailImage.resolveDecodeDimensions(
        cacheHeight: 540,
      );
      expect(heightOnlyDims.width, isNull);
      expect(heightOnlyDims.height, equals(540));
    });
  });
}
