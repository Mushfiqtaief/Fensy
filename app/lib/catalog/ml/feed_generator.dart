import 'dart:math' as math;
import 'dart:typed_data';
import 'package:fensy/catalog/ml/feed_bandit.dart';
import 'package:fensy/catalog/ml/user_taste_profile.dart';
import 'package:fensy/catalog/ml/vector_math.dart';
import 'package:fensy/plugins/models/media_item.dart';

class ScoredMediaItem {
  final MediaItem item;
  final double score;

  const ScoredMediaItem({required this.item, required this.score});
}

abstract final class FeedGenerator {
  /// Extracts the canonical franchise base title (e.g. "Dune" from "Dune: Part Two", "John Wick" from "John Wick 4").
  static String extractFranchiseRoot(String title) {
    if (title.isEmpty) return '';
    var clean = title
        .replaceAll(RegExp(r'\((?:19|20)\d\d\)', caseSensitive: false), '')
        .replaceAll(RegExp(r'\[.*?\]'), '')
        .replaceAll(
          RegExp(r'\b(?:1080p|720p|2160p|4k|uhd|web-dl|bluray|hdrip|dual\s+audio)\b', caseSensitive: false),
          '',
        )
        .trim();

    // Split on subtitle delimiters (colon or hyphen with surrounding spaces) or season/part keywords
    final sepMatch = RegExp(
      r'^(.+?)(?:\s*:\s*|\s+[\-–—\|]\s+|\s+(?:Season|S\d+|Part|Chapter|Vol|Episode)\b)',
      caseSensitive: false,
    ).firstMatch(clean);
    if (sepMatch != null) {
      final root = sepMatch.group(1)!.trim();
      if (root.length >= 3) return root.toLowerCase();
    }

    // Trailing Arabic or Roman numerals
    final numMatch = RegExp(
      r'^(.+?)(?:\s+(?:\d+|I|II|III|IV|V|VI|VII|VIII|IX|X))\b',
      caseSensitive: false,
    ).firstMatch(clean);
    if (numMatch != null) {
      final root = numMatch.group(1)!.trim();
      if (root.length >= 3) return root.toLowerCase();
    }

    return clean.toLowerCase();
  }

  /// Parses normalized lowercase genre tokens for order-independent comparison.
  static Set<String> parseGenreTokens(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const {};
    return {
      for (final part in raw.split(RegExp(r'[,/|•·]+')))
        if (part.trim().isNotEmpty) part.trim().toLowerCase(),
    };
  }

  /// Enterprise-grade Multi-Factor Composite Feed Ranking.
  /// Combines:
  /// - Adaptive Multi-Cluster + Short-Term Vector Similarity
  /// - Critic/Audience Rating + Quality Tier
  /// - Year Recency Decay
  /// - Franchise / Sequel Continuation Bonus
  /// - Hard Negative Suppression & Impression Fatigue Cool-Off
  /// - Token-Normalized Category Saturation Guard
  /// - Scored Serendipity Exploration Injection
  static List<MediaItem> rankCompositeFeed({
    required DualClusterProfile profile,
    required List<MediaItem> candidates,
    required Map<String, Uint8List> itemVectors,
    Set<String> franchiseAnchors = const {},
    Map<String, int> impressionCounts = const {},
    FeedScoringWeights weights = const FeedScoringWeights(),
    int count = 40,
    double diversityLambda = 0.65,
  }) {
    if (candidates.isEmpty) return const [];

    // Precompute candidate scores
    final remaining = List<MediaItem>.from(candidates);
    final selected = <MediaItem>[];
    final currentYear = DateTime.now().year;

    final staticScores = <String, double>{};
    final serendipityQualityScores = <String, double>{};
    final isHardNegative = <String, bool>{};
    final candidateGenres = <String, Set<String>>{
      for (final c in candidates) c.id: parseGenreTokens(c.genres),
    };

    for (final c in candidates) {
      final cVec = itemVectors[c.id];

      // 1. Adaptive multi-cluster similarity + short-term session intent
      double vectorScore = 0.5; // neutral fallback
      double maxClusterSim = 0.0;
      bool negativeMatched = false;

      if (profile.hasProfile && cVec != null) {
        maxClusterSim = -1.0;
        for (final clusterVec in profile.clusters) {
          final sim = VectorMath.cosineSimilarity(cVec, clusterVec);
          if (sim > maxClusterSim) maxClusterSim = sim;
        }
        if (profile.shortTermIntent != null) {
          final shortSim =
              VectorMath.cosineSimilarity(cVec, profile.shortTermIntent!);
          vectorScore = 0.78 * maxClusterSim + 0.22 * shortSim;
        } else {
          vectorScore = maxClusterSim;
        }

        // Hard negative suppression: penalize items close to abandoned titles
        for (final negVec in profile.negativeVectors) {
          final negSim = VectorMath.cosineSimilarity(cVec, negVec);
          if (negSim > 0.70) {
            negativeMatched = true;
            vectorScore -= 0.60;
            break;
          }
        }
      }
      isHardNegative[c.id] = negativeMatched;

      // 2. Rating & Quality
      double normRating = 0.6; // baseline 6.0/10
      if (c.rating != null && c.rating! > 0.0) {
        normRating = (c.rating! / 10.0).clamp(0.0, 1.0);
      }
      final qualityUpper = (c.quality ?? '').toUpperCase();
      double qualityBonus = 0.0;
      if (qualityUpper.contains('4K') || qualityUpper.contains('2160P')) {
        qualityBonus = 0.10;
      } else if (qualityUpper.contains('1080P')) {
        qualityBonus = 0.05;
      }
      final ratingScore = (normRating + qualityBonus).clamp(0.0, 1.0);

      // 3. Year Recency Score
      final year = VectorMath.parseYear(c.year, title: c.title);
      final yearsAgo = (currentYear - year).clamp(0, 30);
      final recencyScore = math.exp(-math.ln2 / 6.0 * yearsAgo);

      // 4. Franchise Continuation Bonus
      double franchiseBonus = 0.0;
      if (franchiseAnchors.isNotEmpty) {
        final root = extractFranchiseRoot(c.title);
        if (franchiseAnchors.contains(root)) {
          franchiseBonus = 1.0;
        }
      }

      // 5. Impression Fatigue Cool-Off
      final seenCount = (impressionCounts[c.id] ?? 0).clamp(0, 4);
      final fatiguePenalty = seenCount * 0.08;

      final compositeRelevance = ((weights.vector * vectorScore) +
              (weights.rating * ratingScore) +
              (weights.recency * recencyScore) +
              (weights.franchise * franchiseBonus) -
              fatiguePenalty)
          .clamp(-1.0, 2.0);

      staticScores[c.id] = compositeRelevance;

      // Serendipity pool: high rating, divergent from user's clusters, NOT hard negative
      if (profile.hasProfile &&
          !negativeMatched &&
          cVec != null &&
          maxClusterSim < 0.35 &&
          (c.rating ?? 0.0) >= 7.5) {
        serendipityQualityScores[c.id] =
            (0.70 * ratingScore + 0.30 * recencyScore - fatiguePenalty);
      }
    }

    // Greedy MMR with Token-Normalized Category Saturation Guard & Scored Serendipity
    final maxSimToSelected = <String, double>{};

    while (selected.length < count && remaining.isNotEmpty) {
      final isSerendipitySlot = selected.isNotEmpty && (selected.length % 6 == 0);

      // Detect dominant genre streak in the last 2 selected items via token overlap
      Set<String> saturatedGenres = const {};
      if (selected.length >= 2) {
        final g1 = candidateGenres[selected[selected.length - 1].id] ?? const {};
        final g2 = candidateGenres[selected[selected.length - 2].id] ?? const {};
        if (g1.isNotEmpty && g2.isNotEmpty) {
          final overlap = g1.intersection(g2);
          final unionLen = g1.union(g2).length;
          if (overlap.isNotEmpty &&
              (overlap.length / unionLen >= 0.5 ||
                  overlap.contains(g1.first))) {
            saturatedGenres = overlap;
          }
        }
      }

      MediaItem? bestCandidate;
      double bestMmrScore = -double.infinity;

      if (isSerendipitySlot && serendipityQualityScores.isNotEmpty) {
        double bestSerendipityScore = -double.infinity;
        for (final candidate in remaining) {
          final base = serendipityQualityScores[candidate.id];
          if (base == null || (isHardNegative[candidate.id] ?? false)) continue;
          final maxSim = maxSimToSelected[candidate.id] ?? 0.0;
          final score = base - 0.25 * maxSim;
          if (score > bestSerendipityScore) {
            bestSerendipityScore = score;
            bestCandidate = candidate;
          }
        }
      }

      if (bestCandidate == null) {
        for (final candidate in remaining) {
          final relevance = staticScores[candidate.id] ?? 0.5;
          final maxSimilarityToSelected = maxSimToSelected[candidate.id] ?? 0.0;

          var mmrScore = (diversityLambda * relevance) -
              ((1.0 - diversityLambda) * maxSimilarityToSelected);

          if (saturatedGenres.isNotEmpty) {
            final cGenres = candidateGenres[candidate.id] ?? const {};
            if (cGenres.any(saturatedGenres.contains)) {
              mmrScore -= 0.35;
            }
          }

          if (mmrScore > bestMmrScore) {
            bestMmrScore = mmrScore;
            bestCandidate = candidate;
          }
        }
      }

      if (bestCandidate != null) {
        selected.add(bestCandidate);
        remaining.remove(bestCandidate);
        final bestVec = itemVectors[bestCandidate.id];
        if (bestVec != null) {
          for (final c in remaining) {
            final cVec = itemVectors[c.id];
            if (cVec != null) {
              final sim = VectorMath.cosineSimilarity(cVec, bestVec);
              final prev = maxSimToSelected[c.id] ?? 0.0;
              if (sim > prev) {
                maxSimToSelected[c.id] = sim;
              }
            }
          }
        }
      } else {
        break;
      }
    }

    return selected;
  }

  /// Classic MMR ranking for backward compatibility.
  static List<MediaItem> rankWithMmr({
    required Uint8List userCentroid,
    required List<MediaItem> candidates,
    required Map<String, Uint8List> itemVectors,
    int count = 20,
    double diversityLambda = 0.70,
  }) {
    if (candidates.isEmpty) return const [];
    if (userCentroid.every((b) => b == 0)) {
      return candidates.take(count).toList();
    }

    final remaining = List<MediaItem>.from(candidates);
    final selected = <MediaItem>[];

    while (selected.length < count && remaining.isNotEmpty) {
      MediaItem? bestCandidate;
      double bestMmrScore = -double.infinity;

      for (final candidate in remaining) {
        final cVec = itemVectors[candidate.id];
        if (cVec == null) continue;

        final relevance = VectorMath.cosineSimilarity(userCentroid, cVec);

        double maxSimilarityToSelected = 0.0;
        for (final sel in selected) {
          final selVec = itemVectors[sel.id];
          if (selVec != null) {
            final sim = VectorMath.cosineSimilarity(cVec, selVec);
            if (sim > maxSimilarityToSelected) {
              maxSimilarityToSelected = sim;
            }
          }
        }

        final mmrScore = (diversityLambda * relevance) -
            ((1.0 - diversityLambda) * maxSimilarityToSelected);

        if (mmrScore > bestMmrScore) {
          bestMmrScore = mmrScore;
          bestCandidate = candidate;
        }
      }

      if (bestCandidate != null) {
        selected.add(bestCandidate);
        remaining.remove(bestCandidate);
      } else {
        break;
      }
    }

    return selected;
  }

  /// Item-to-item nearest neighbors for "Because You Watched {title}" shelf.
  static List<MediaItem> findRelatedItems({
    required String referenceItemId,
    required List<MediaItem> candidates,
    required Map<String, Uint8List> itemVectors,
    int count = 15,
  }) {
    final refVec = itemVectors[referenceItemId];
    if (refVec == null) return const [];

    final scored = <ScoredMediaItem>[];
    for (final item in candidates) {
      if (item.id == referenceItemId) continue;
      final vec = itemVectors[item.id];
      if (vec != null) {
        final sim = VectorMath.cosineSimilarity(refVec, vec);
        scored.add(ScoredMediaItem(item: item, score: sim));
      }
    }

    scored.sort((a, b) => b.score.compareTo(a.score));
    return scored.take(count).map((s) => s.item).toList();
  }
}
