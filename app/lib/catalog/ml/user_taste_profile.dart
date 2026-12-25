import 'dart:math' as math;
import 'dart:typed_data';
import 'package:fensy/catalog/ml/vector_math.dart';
import 'package:fensy/providers/history_providers.dart';

class DualClusterProfile {
  final Uint8List primary;
  final Uint8List secondary;
  final List<Uint8List> clusters;
  final Uint8List? shortTermIntent;
  final List<Uint8List> negativeVectors;
  final bool hasProfile;

  DualClusterProfile({
    required this.primary,
    required this.secondary,
    List<Uint8List>? clusters,
    this.shortTermIntent,
    this.negativeVectors = const [],
    this.hasProfile = true,
  }) : clusters = clusters ?? List<Uint8List>.unmodifiable([primary, secondary]);

  factory DualClusterProfile.empty() {
    final zero = Uint8List(256);
    return DualClusterProfile(
      primary: zero,
      secondary: zero,
      clusters: [zero],
      shortTermIntent: null,
      negativeVectors: const [],
      hasProfile: false,
    );
  }
}

class UserTasteProfile {
  static const double halfLifeDays = 14.0;
  static final double decayLambda = math.ln2 / halfLifeDays;
  static const double shortTermHalfLifeHours = 12.0;
  static final double shortTermDecayLambda = math.ln2 / shortTermHalfLifeHours;

  static Uint8List _applyNegativeRepulsion(
    Uint8List centroid,
    Uint8List? negMean, {
    double strength = 0.35,
  }) {
    if (negMean == null || negMean.length != 256 || centroid.length != 256) {
      return centroid;
    }
    final cBytes = VectorMath.ensureAligned(centroid);
    final nBytes = VectorMath.ensureAligned(negMean);
    final cFloats = Float32List.view(cBytes.buffer, cBytes.offsetInBytes, 64);
    final nFloats = Float32List.view(nBytes.buffer, nBytes.offsetInBytes, 64);

    final out = Float32List(64);
    double sumSq = 0.0;
    for (int i = 0; i < 64; i++) {
      final v = cFloats[i] - strength * nFloats[i];
      out[i] = v;
      sumSq += v * v;
    }
    final norm = math.sqrt(sumSq);
    if (norm > 0.0) {
      for (int i = 0; i < 64; i++) {
        out[i] /= norm;
      }
    }
    return Uint8List.view(out.buffer);
  }

  /// Builds an adaptive multi-cluster taste profile (DP-Means up to K=4) over
  /// pure positive signals plus short-term session intent and Rocchio negative repulsion.
  static DualClusterProfile buildDualCentroids({
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    required Map<String, Uint8List> itemVectors,
  }) {
    final posVectors = <Uint8List>[];
    final posWeights = <double>[];
    final negVectors = <Uint8List>[];
    final shortTermVectors = <Uint8List>[];
    final shortTermWeights = <double>[];
    final now = DateTime.now();

    // 1. Process watch history interactions, separating positives from negatives.
    final sortedHistory = List<WatchHistoryItem>.of(history)
      ..sort((a, b) => b.lastWatchedAt.compareTo(a.lastWatchedAt));

    for (final h in sortedHistory) {
      final lookupId = h.mediaId.isNotEmpty ? h.mediaId : h.id;
      final vec = itemVectors[lookupId] ?? itemVectors[h.id];
      if (vec == null) continue;

      final hoursAgo =
          math.max(0.0, now.difference(h.lastWatchedAt).inMinutes / 60.0);
      final daysAgo = hoursAgo / 24.0;
      final timeDecay = math.exp(-decayLambda * daysAgo.clamp(0.0, 90.0));

      if (h.isCompleted || h.progress >= 0.85) {
        posVectors.add(vec);
        posWeights.add(1.5 * timeDecay);
      } else if (h.progress < 0.05 && h.positionMs > 60000) {
        // Hard negative: abandoned early. Keep strictly out of positive clusters.
        negVectors.add(vec);
        continue;
      } else if (h.progress >= 0.25) {
        posVectors.add(vec);
        posWeights.add((0.8 + (h.progress * 0.5)) * timeDecay);
      } else {
        posVectors.add(vec);
        posWeights.add(0.4 * timeDecay);
      }

      if (shortTermVectors.length < 3 && (h.isCompleted || h.progress >= 0.25)) {
        final stDecay =
            math.exp(-shortTermDecayLambda * hoursAgo.clamp(0.0, 72.0));
        shortTermVectors.add(vec);
        shortTermWeights.add(stDecay);
      }
    }

    // 2. Process bookmarked favorites (positive explicit interest intent)
    for (final favId in favoriteIds) {
      final vec = itemVectors[favId];
      if (vec == null) continue;
      posVectors.add(vec);
      posWeights.add(1.2);
    }

    if (posVectors.isEmpty) {
      return DualClusterProfile(
        primary: Uint8List(256),
        secondary: Uint8List(256),
        clusters: [Uint8List(256)],
        shortTermIntent: null,
        negativeVectors: negVectors,
        hasProfile: false,
      );
    }

    final Uint8List? shortTermIntent = shortTermVectors.isNotEmpty
        ? VectorMath.computeCentroid(shortTermVectors, shortTermWeights)
        : null;

    Uint8List? negMean;
    if (negVectors.isNotEmpty) {
      negMean = VectorMath.computeCentroid(
        negVectors,
        List<double>.filled(negVectors.length, 1.0),
      );
    }

    if (posVectors.length == 1) {
      var singleCentroid = VectorMath.computeCentroid(posVectors, posWeights);
      singleCentroid = _applyNegativeRepulsion(singleCentroid, negMean);
      return DualClusterProfile(
        primary: singleCentroid,
        secondary: singleCentroid,
        clusters: [singleCentroid],
        shortTermIntent: shortTermIntent,
        negativeVectors: negVectors,
        hasProfile: true,
      );
    }

    // 3. Seed adaptive clusters (DP-Means up to K=4 over pure positive vectors)
    final seedLimit = math.min(30, posVectors.length);
    int seedA = 0;
    int seedB = 1;
    double minSim = 1.0;

    for (int i = 0; i < seedLimit; i++) {
      for (int j = i + 1; j < seedLimit; j++) {
        final sim = VectorMath.cosineSimilarity(posVectors[i], posVectors[j]);
        if (sim < minSim) {
          minSim = sim;
          seedA = i;
          seedB = j;
        }
      }
    }

    // If all positive vectors are nearly identical (sim > 0.85), single cluster suffices
    if (minSim > 0.85) {
      var singleCentroid = VectorMath.computeCentroid(posVectors, posWeights);
      singleCentroid = _applyNegativeRepulsion(singleCentroid, negMean);
      return DualClusterProfile(
        primary: singleCentroid,
        secondary: singleCentroid,
        clusters: [singleCentroid],
        shortTermIntent: shortTermIntent,
        negativeVectors: negVectors,
        hasProfile: true,
      );
    }

    final centroids = <Uint8List>[posVectors[seedA], posVectors[seedB]];

    // Expand up to K=4 clusters for users with 3-4 distinct taste verticals (sim < 0.45)
    for (int extra = 0; extra < 2; extra++) {
      int bestNewIdx = -1;
      double lowestMaxSim = 0.45;
      for (int i = 0; i < seedLimit; i++) {
        double maxSimToExisting = -1.0;
        for (final c in centroids) {
          final sim = VectorMath.cosineSimilarity(posVectors[i], c);
          if (sim > maxSimToExisting) maxSimToExisting = sim;
        }
        if (maxSimToExisting < lowestMaxSim) {
          lowestMaxSim = maxSimToExisting;
          bestNewIdx = i;
        }
      }
      if (bestNewIdx != -1) {
        centroids.add(posVectors[bestNewIdx]);
      } else {
        break;
      }
    }

    // 4. Run 5 K-Means refinement iterations strictly on pure positive vectors
    final k = centroids.length;
    for (int iter = 0; iter < 5; iter++) {
      final bucketsVec = List.generate(k, (_) => <Uint8List>[]);
      final bucketsWeight = List.generate(k, (_) => <double>[]);

      for (int i = 0; i < posVectors.length; i++) {
        final vec = posVectors[i];
        final w = posWeights[i];
        int bestCluster = 0;
        double bestSim = -2.0;
        for (int cIdx = 0; cIdx < k; cIdx++) {
          final sim = VectorMath.cosineSimilarity(vec, centroids[cIdx]);
          if (sim > bestSim) {
            bestSim = sim;
            bestCluster = cIdx;
          }
        }
        bucketsVec[bestCluster].add(vec);
        bucketsWeight[bestCluster].add(w);
      }

      for (int cIdx = 0; cIdx < k; cIdx++) {
        if (bucketsVec[cIdx].isNotEmpty) {
          centroids[cIdx] =
              VectorMath.computeCentroid(bucketsVec[cIdx], bucketsWeight[cIdx]);
        }
      }
    }

    // Rank clusters by total assigned engagement weight
    final clusterTotals = List<double>.filled(k, 0.0);
    for (int i = 0; i < posVectors.length; i++) {
      final vec = posVectors[i];
      final w = posWeights[i];
      int bestCluster = 0;
      double bestSim = -2.0;
      for (int cIdx = 0; cIdx < k; cIdx++) {
        final sim = VectorMath.cosineSimilarity(vec, centroids[cIdx]);
        if (sim > bestSim) {
          bestSim = sim;
          bestCluster = cIdx;
        }
      }
      clusterTotals[bestCluster] += w;
    }

    final rankedIndices = List<int>.generate(k, (i) => i)
      ..sort((a, b) => clusterTotals[b].compareTo(clusterTotals[a]));

    final repelledClusters = <Uint8List>[
      for (final idx in rankedIndices)
        _applyNegativeRepulsion(centroids[idx], negMean),
    ];

    return DualClusterProfile(
      primary: repelledClusters[0],
      secondary:
          repelledClusters.length > 1 ? repelledClusters[1] : repelledClusters[0],
      clusters: repelledClusters,
      shortTermIntent: shortTermIntent,
      negativeVectors: negVectors,
      hasProfile: true,
    );
  }

  /// Backward-compatible single centroid calculation.
  static Uint8List buildUserCentroid({
    required List<WatchHistoryItem> history,
    required List<String> favoriteIds,
    required Map<String, Uint8List> itemVectors,
  }) {
    final profile = buildDualCentroids(
      history: history,
      favoriteIds: favoriteIds,
      itemVectors: itemVectors,
    );
    return profile.primary;
  }
}
