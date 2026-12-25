import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/catalog/media_dedupe.dart';
import 'package:fensy/plugins/models/media_item.dart';

void main() {
  group('MediaTitleNormalizer & Deduplication Contract', () {
    test('cleans noise tokens and bracketed tags while preserving title', () {
      expect(
        MediaTitleNormalizer.cleanTitle(
          'Deadpool & Wolverine (2024) [Hindi-English] 1080p WEB-DL x265 DDP5.1',
        ),
        'deadpool and wolverine',
      );

      expect(
        MediaTitleNormalizer.cleanTitle('Inception [Dual Audio] [Hindi + Eng] BluRay'),
        'inception',
      );
    });

    test('preserves titles that naturally have parentheses or numbers', () {
      expect(
        MediaTitleNormalizer.cleanTitle('(500) Days of Summer'),
        '500 days of summer',
      );

      expect(
        MediaTitleNormalizer.cleanTitle('[REC]'),
        'rec',
      );
    });

    test('extracts aliases from bracketed expressions', () {
      final aliases = MediaTitleNormalizer.extractAliases(
        'Tinker Bell and the Pirate Fairy [The Pirate Fairy] (2014)',
      );
      expect(aliases, contains('the pirate fairy'));
    });

    test('never merges items from the same pluginId', () {
      const item1 = MediaItem(
        id: '1',
        title: 'Inception (2010)',
        type: MediaType.movie,
        pluginId: 'bdix.circleftp',
        year: '2010',
      );
      const item2 = MediaItem(
        id: '2',
        title: 'Inception (2010)',
        type: MediaType.movie,
        pluginId: 'bdix.circleftp',
        year: '2010',
      );

      expect(MediaTitleNormalizer.isMatch(item1, item2), isFalse);
    });

    test('never merges series seasons or volume parts into single item', () {
      const s1 = MediaItem(
        id: 's1',
        title: 'Breaking Bad Season 1',
        type: MediaType.series,
        pluginId: 'plugin_a',
        year: '2008',
      );
      const s2 = MediaItem(
        id: 's2',
        title: 'Breaking Bad Season 2',
        type: MediaType.series,
        pluginId: 'plugin_b',
        year: '2009',
      );

      expect(MediaTitleNormalizer.isMatch(s1, s2), isFalse);

      const vol1 = MediaItem(
        id: 'v1',
        title: 'Kill Bill: Vol. 1',
        type: MediaType.movie,
        pluginId: 'plugin_a',
        year: '2003',
      );
      const vol2 = MediaItem(
        id: 'v2',
        title: 'Kill Bill: Vol. 2',
        type: MediaType.movie,
        pluginId: 'plugin_b',
        year: '2004',
      );

      expect(MediaTitleNormalizer.isMatch(vol1, vol2), isFalse);
    });

    test('merges same movie across two different plugins and consolidates mirrors', () {
      const itemCircle = MediaItem(
        id: '98217',
        title: 'Deadpool & Wolverine (2024) [Hindi-English] 1080p WEB-DL',
        type: MediaType.movie,
        pluginId: 'bdix.circleftp',
        year: '2024',
        rating: 7.8,
        posterUrl: 'http://circleftp.net/deadpool.jpg',
      );

      const itemSourceB = MediaItem(
        id: '6207982430134357800',
        title: 'Deadpool & Wolverine [Dual Audio]',
        type: MediaType.movie,
        pluginId: 'com.sourceb',
        year: '2024',
        rating: 8.2,
        posterUrl: 'https://cdn.sourceb.example/highres_deadpool.jpg',
      );

      expect(MediaTitleNormalizer.isMatch(itemCircle, itemSourceB), isTrue);

      final merged = MediaTitleNormalizer.deduplicate([itemCircle, itemSourceB]);
      expect(merged.length, 1);
      final single = merged.first;

      // Winner has higher score (rating 8.2 & https poster)
      expect(single.rating, 8.2);
      expect(single.posterUrl, 'https://cdn.sourceb.example/highres_deadpool.jpg');
      expect(single.alternateSources.length, 2);
      expect(
        single.alternateSources.map((s) => s.pluginId),
        containsAll(['bdix.circleftp', 'com.sourceb']),
      );
    });

    test('canonical IMDb ID matches even if titles are completely different', () {
      const item1 = MediaItem(
        id: '101',
        title: 'Money Heist',
        type: MediaType.series,
        pluginId: 'plugin_a',
        imdbId: 'tt6468322',
      );

      const item2 = MediaItem(
        id: '202',
        title: 'La Casa de Papel',
        type: MediaType.series,
        pluginId: 'plugin_b',
        imdbId: 'tt6468322',
      );

      expect(MediaTitleNormalizer.isMatch(item1, item2), isTrue);
    });

    test('fuzzy year tolerance allows matches within 1 year', () {
      const item1 = MediaItem(
        id: '1',
        title: 'Dune: Part Two',
        type: MediaType.movie,
        pluginId: 'plugin_a',
        year: '2023', // early festival release
      );

      const item2 = MediaItem(
        id: '2',
        title: 'Dune Part Two',
        type: MediaType.movie,
        pluginId: 'plugin_b',
        year: '2024', // global theatrical release
      );

      expect(MediaTitleNormalizer.isMatch(item1, item2), isTrue);
    });
  });
}
