import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/catalog/ml/feed_bandit.dart';
import 'package:fensy/catalog/ml/feed_generator.dart';
import 'package:fensy/catalog/ml/user_taste_profile.dart';
import 'package:fensy/catalog/ml/vector_math.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/providers/history_providers.dart';

Uint8List _createDummyVector(int dominantDimension) {
  final floats = Float32List(64);
  floats[dominantDimension % 64] = 1.0;
  return Uint8List.view(floats.buffer);
}

void main() {
  group('On-Device ML Recommendation & VectorMath', () {
    test('VectorMath cosineSimilarity accurately detects similarity', () {
      final vecA = _createDummyVector(5);
      final vecB = _createDummyVector(5);
      final vecC = _createDummyVector(12);

      // Identical vectors have cosine similarity = 1.0
      expect(VectorMath.cosineSimilarity(vecA, vecB), closeTo(1.0, 0.001));

      // Orthogonal vectors have cosine similarity = 0.0
      expect(VectorMath.cosineSimilarity(vecA, vecC), closeTo(0.0, 0.001));
    });

    test('UserTasteProfile shifts centroid towards liked genres and away from disliked', () {
      final vecAnime = _createDummyVector(1);
      final vecDrama = _createDummyVector(2);

      final vectors = {
        'item-anime': vecAnime,
        'item-drama': vecDrama,
      };

      // Completed anime (positive weight), dropped drama (negative weight)
      final history = [
        WatchHistoryItem(
          id: 'item-anime',
          title: 'Jujutsu Kaisen',
          streamUrl: 'http://example.com/jujutsu.mkv',
          positionMs: 1400000,
          durationMs: 1435000,
          isCompleted: true,
          lastWatchedAt: DateTime.now(),
        ),
        WatchHistoryItem(
          id: 'item-drama',
          title: 'Boring Drama',
          streamUrl: 'http://example.com/drama.mkv',
          positionMs: 65000,
          durationMs: 3600000,
          isCompleted: false,
          lastWatchedAt: DateTime.now(),
        ),
      ];

      final centroid = UserTasteProfile.buildUserCentroid(
        history: history,
        favoriteIds: [],
        itemVectors: vectors,
      );

      final animeAffinity = VectorMath.cosineSimilarity(centroid, vecAnime);
      final dramaAffinity = VectorMath.cosineSimilarity(centroid, vecDrama);

      expect(animeAffinity, greaterThan(0.8));
      expect(dramaAffinity, lessThan(0.0)); // Negative penalty
    });

    test('FeedGenerator rankWithMmr selects diverse items', () {
      final target = _createDummyVector(0);

      // Create candidates: 3 very similar items and 2 distinct items
      final itemA = const MediaItem(id: 'a', title: 'Anime 1', type: MediaType.movie);
      final itemB = const MediaItem(id: 'b', title: 'Anime 2', type: MediaType.movie);
      final itemC = const MediaItem(id: 'c', title: 'SciFi', type: MediaType.movie);

      final itemVectors = {
        'a': _createDummyVector(0),
        'b': _createDummyVector(0),
        'c': _createDummyVector(10),
      };

      final ranked = FeedGenerator.rankWithMmr(
        userCentroid: target,
        candidates: [itemA, itemB, itemC],
        itemVectors: itemVectors,
        count: 2,
        diversityLambda: 0.5,
      );

      expect(ranked.length, equals(2));
      expect(ranked.first.id, equals('a'));
    });

    test('VectorMath ensureAligned and parseYear handle irregular data', () {
      // 1. Unaligned buffer check
      final rawData = Uint8List(260);
      final unalignedSlice = Uint8List.view(rawData.buffer, 3, 256);
      expect(unalignedSlice.offsetInBytes % 16, isNot(0));
      final aligned = VectorMath.ensureAligned(unalignedSlice);
      expect(aligned.offsetInBytes % 16, equals(0));

      // 2. Year parser tests
      expect(VectorMath.parseYear('2024'), equals(2024));
      expect(VectorMath.parseYear('2021-2023'), equals(2021));
      expect(VectorMath.parseYear('', title: 'Dune: Part Two (2024) 1080p'), equals(2024));
      expect(VectorMath.parseYear('invalid', title: 'No Year Movie', fallbackYear: 2015), equals(2015));
    });

    test('UserTasteProfile buildDualCentroids clusters distinct interests into 2 centroids', () {
      final vecAnime = _createDummyVector(1);
      final vecSciFi = _createDummyVector(15);

      final vectors = {
        'anime-1': vecAnime,
        'anime-2': vecAnime,
        'scifi-1': vecSciFi,
        'scifi-2': vecSciFi,
      };

      final history = [
        WatchHistoryItem(
          id: 'anime-1',
          title: 'Attack on Titan',
          streamUrl: 'http://example.com/aot.mkv',
          positionMs: 1400000,
          durationMs: 1435000,
          isCompleted: true,
          lastWatchedAt: DateTime.now(),
        ),
        WatchHistoryItem(
          id: 'scifi-1',
          title: 'Interstellar',
          streamUrl: 'http://example.com/interstellar.mkv',
          positionMs: 7000000,
          durationMs: 7200000,
          isCompleted: true,
          lastWatchedAt: DateTime.now(),
        ),
      ];

      final profile = UserTasteProfile.buildDualCentroids(
        history: history,
        favoriteIds: [],
        itemVectors: vectors,
      );

      expect(profile.hasProfile, isTrue);
      // Dual clusters should remain distinct
      final clusterSimilarity = VectorMath.cosineSimilarity(profile.primary, profile.secondary);
      expect(clusterSimilarity, lessThan(0.60));
    });

    test('FeedGenerator rankCompositeFeed boosts sequels and respects category saturation guard', () {
      final vecDune = _createDummyVector(5);
      final profile = DualClusterProfile(
        primary: vecDune,
        secondary: vecDune,
        hasProfile: true,
      );

      final candidate1 = const MediaItem(
        id: 'dune-2',
        title: 'Dune: Part Two',
        type: MediaType.movie,
        year: '2024',
        rating: 8.8,
        genres: 'Sci-Fi',
      );
      final candidate2 = const MediaItem(
        id: 'action-1',
        title: 'Generic Action 1',
        type: MediaType.movie,
        year: '2023',
        rating: 6.5,
        genres: 'Action',
      );
      final candidate3 = const MediaItem(
        id: 'action-2',
        title: 'Generic Action 2',
        type: MediaType.movie,
        year: '2023',
        rating: 6.5,
        genres: 'Action',
      );
      final candidate4 = const MediaItem(
        id: 'action-3',
        title: 'Generic Action 3',
        type: MediaType.movie,
        year: '2023',
        rating: 6.5,
        genres: 'Action',
      );

      final itemVectors = {
        'dune-2': vecDune,
        'action-1': _createDummyVector(30),
        'action-2': _createDummyVector(30),
        'action-3': _createDummyVector(30),
      };

      final ranked = FeedGenerator.rankCompositeFeed(
        profile: profile,
        candidates: [candidate2, candidate3, candidate4, candidate1],
        itemVectors: itemVectors,
        franchiseAnchors: {'dune'},
        count: 4,
      );

      // Franchise sequel with high rating must rank #1
      expect(ranked.first.id, equals('dune-2'));

      // Franchise root extractor verification
      expect(FeedGenerator.extractFranchiseRoot('John Wick: Chapter 4 (2023)'), equals('john wick'));
      expect(FeedGenerator.extractFranchiseRoot('Spider-Man 2 1080p'), equals('spider-man'));
    });

    test('UserTasteProfile supports 3+ distinct clusters (DP-Means) without negative centroid leakage', () {
      final vecAnime = _createDummyVector(1);
      final vecSciFi = _createDummyVector(15);
      final vecDoc = _createDummyVector(30);
      final vecAbandoned = _createDummyVector(45);

      final vectors = {
        'anime-1': vecAnime,
        'scifi-1': vecSciFi,
        'doc-1': vecDoc,
        'bad-1': vecAbandoned,
      };

      final history = [
        WatchHistoryItem(
          id: 'anime-1',
          title: 'Demon Slayer',
          streamUrl: 'http://example.com/1.mkv',
          positionMs: 1400000,
          durationMs: 1435000,
          isCompleted: true,
          lastWatchedAt: DateTime.now(),
        ),
        WatchHistoryItem(
          id: 'scifi-1',
          title: 'Ex Machina',
          streamUrl: 'http://example.com/2.mkv',
          positionMs: 6000000,
          durationMs: 6500000,
          isCompleted: true,
          lastWatchedAt: DateTime.now().subtract(const Duration(days: 1)),
        ),
        WatchHistoryItem(
          id: 'doc-1',
          title: 'Free Solo',
          streamUrl: 'http://example.com/3.mkv',
          positionMs: 5500000,
          durationMs: 6000000,
          isCompleted: true,
          lastWatchedAt: DateTime.now().subtract(const Duration(days: 2)),
        ),
        WatchHistoryItem(
          id: 'bad-1',
          title: 'Abandoned Trash',
          streamUrl: 'http://example.com/4.mkv',
          positionMs: 75000,
          durationMs: 3600000,
          isCompleted: false,
          lastWatchedAt: DateTime.now(),
        ),
      ];

      final profile = UserTasteProfile.buildDualCentroids(
        history: history,
        favoriteIds: const [],
        itemVectors: vectors,
      );

      expect(profile.hasProfile, isTrue);
      expect(profile.clusters.length, greaterThanOrEqualTo(3));
      expect(profile.negativeVectors.length, equals(1));
      expect(profile.shortTermIntent, isNotNull);
      for (final c in profile.clusters) {
        expect(VectorMath.cosineSimilarity(c, vecAbandoned), lessThan(0.0));
      }
    });

    test('FeedGenerator uses token-normalized genre guard, scored serendipity, and impression fatigue', () {
      // Verify token parser treats comma/order variants uniformly
      expect(
        FeedGenerator.parseGenreTokens('Sci-Fi, Action'),
        equals(FeedGenerator.parseGenreTokens('Action / Sci-Fi')),
      );

      final items = <MediaItem>[
        const MediaItem(id: 'p1', title: 'Action Pair 1', type: MediaType.movie, year: '2026', rating: 8.6, genres: 'Action, Sci-Fi'),
        const MediaItem(id: 'p2', title: 'Action Pair 2', type: MediaType.movie, year: '2026', rating: 8.5, genres: 'Sci-Fi, Action'),
        const MediaItem(id: 'p3', title: 'Action Streak 3', type: MediaType.movie, year: '2026', rating: 8.4, genres: 'Action, Adventure'),
        const MediaItem(id: 'p4', title: 'Similar Action 4', type: MediaType.movie, year: '2026', rating: 8.3, genres: 'Drama'),
        const MediaItem(id: 'p5', title: 'Similar Drama 5', type: MediaType.movie, year: '2026', rating: 8.2, genres: 'Thriller'),
        const MediaItem(id: 'p6', title: 'Similar Crime 6', type: MediaType.movie, year: '2026', rating: 8.1, genres: 'Crime'),
        const MediaItem(id: 'p_fatigued', title: 'High Impressions', type: MediaType.movie, year: '2026', rating: 8.5, genres: 'Comedy'),
        const MediaItem(id: 's_bad', title: 'Divergent Neg', type: MediaType.movie, year: '2026', rating: 9.5, genres: 'Horror'),
        const MediaItem(id: 's_low', title: 'Divergent Low', type: MediaType.movie, year: '2018', rating: 7.6, genres: 'Documentary'),
        const MediaItem(id: 's_best', title: 'Divergent Best', type: MediaType.movie, year: '2026', rating: 9.2, genres: 'Animation'),
      ];

      // Distinct correlated vectors so MMR keeps slots 0..5 filled with positive matches
      final vectors = <String, Uint8List>{
        'p1': _createDummyVector(0),
        'p2': _createDummyVector(1),
        'p3': _createDummyVector(2),
        'p4': _createDummyVector(3),
        'p5': _createDummyVector(4),
        'p6': _createDummyVector(5),
        'p_fatigued': _createDummyVector(6),
        's_bad': _createDummyVector(50),
        's_low': _createDummyVector(20),
        's_best': _createDummyVector(25),
      };

      // Multi-axis profile covering dims 0..6 evenly except divergent dims 20, 25, 50
      final multiClusterVec = Float32List(64);
      for (var d = 0; d <= 6; d++) {
        multiClusterVec[d] = 0.37796; // 1 / sqrt(7)
      }
      final multiProfile = DualClusterProfile(
        primary: Uint8List.view(multiClusterVec.buffer),
        secondary: Uint8List.view(multiClusterVec.buffer),
        clusters: [Uint8List.view(multiClusterVec.buffer)],
        negativeVectors: [_createDummyVector(50)],
        hasProfile: true,
      );

      final ranked = FeedGenerator.rankCompositeFeed(
        profile: multiProfile,
        candidates: items,
        itemVectors: vectors,
        impressionCounts: const {'p_fatigued': 3},
        count: 10,
      );

      expect(ranked.length, equals(10));
      // Slot index 6 (selected.length % 6 == 0) is serendipity slot -> must pick s_best over s_low & s_bad
      expect(ranked[6].id, equals('s_best'));
      // Fatigued p_fatigued is demoted behind unfatigued p4/p5
      expect(
        ranked.indexWhere((m) => m.id == 'p_fatigued'),
        greaterThan(ranked.indexWhere((m) => m.id == 'p5')),
      );
    });

    test('FeedBanditWeights adapts safely within normalized bounds', () async {
      final bandit = FeedBanditWeights.instance;
      bandit.resetForTest();
      final before = bandit.weights;
      expect(before.vector + before.rating + before.recency + before.franchise, closeTo(1.0, 0.001));

      await bandit.recordInteraction(
        vectorFeat: 1.0,
        ratingFeat: 0.9,
        recencyFeat: 0.2,
        franchiseFeat: 0.9,
        reward: 1.0,
      );

      final after = bandit.weights;
      expect(after.vector + after.rating + after.recency + after.franchise, closeTo(1.0, 0.001));
      expect(after.franchise, greaterThan(before.franchise));
      expect(after.recency, lessThanOrEqualTo(before.recency));
    });
  });
}
