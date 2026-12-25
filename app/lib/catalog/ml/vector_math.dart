import 'dart:math' as math;
import 'dart:typed_data';

abstract final class VectorMath {
  /// Ensures the byte buffer is 16-byte aligned for safe SIMD Float32x4 access.
  /// If unaligned (e.g. from an unaligned SQLite BLOB slice), returns an aligned copy.
  static Uint8List ensureAligned(Uint8List blob) {
    if (blob.offsetInBytes % 16 == 0) return blob;
    final aligned = Uint8List(blob.length);
    aligned.setRange(0, blob.length, blob);
    return aligned;
  }

  /// Extracts a 4-digit release year from unstructured year text or title.
  /// Handles formats like "2024", "2021-2023", "2019-", "2021-04-15", "Dune (2024)".
  /// Returns [fallbackYear] (default current year - 10) if no valid year is found.
  static int parseYear(String? rawYear, {String? title, int? fallbackYear}) {
    final defaultYear = fallbackYear ?? (DateTime.now().year - 10);
    if (rawYear != null && rawYear.trim().isNotEmpty) {
      final match = RegExp(r'\b(19\d\d|20\d\d)\b').firstMatch(rawYear);
      if (match != null) {
        final parsed = int.tryParse(match.group(1)!);
        if (parsed != null && parsed >= 1900 && parsed <= DateTime.now().year + 2) {
          return parsed;
        }
      }
    }
    if (title != null && title.trim().isNotEmpty) {
      final match = RegExp(r'\b(19\d\d|20\d\d)\b').firstMatch(title);
      if (match != null) {
        final parsed = int.tryParse(match.group(1)!);
        if (parsed != null && parsed >= 1900 && parsed <= DateTime.now().year + 2) {
          return parsed;
        }
      }
    }
    return defaultYear;
  }

  /// Computes Cosine Similarity between two 64-dimensional Float32 byte buffers (256 bytes each).
  /// Uses SIMD Float32x4 for hardware vector acceleration (4x instruction throughput).
  static double cosineSimilarity(Uint8List blobA, Uint8List blobB) {
    if (blobA.length != 256 || blobB.length != 256) return 0.0;

    final aBytes = ensureAligned(blobA);
    final bBytes = ensureAligned(blobB);

    final floatsA = Float32List.view(aBytes.buffer, aBytes.offsetInBytes, 64);
    final floatsB = Float32List.view(bBytes.buffer, bBytes.offsetInBytes, 64);

    final simdA = Float32x4List.view(floatsA.buffer, floatsA.offsetInBytes, 16);
    final simdB = Float32x4List.view(floatsB.buffer, floatsB.offsetInBytes, 16);

    Float32x4 dotProduct = Float32x4.zero();
    Float32x4 normA = Float32x4.zero();
    Float32x4 normB = Float32x4.zero();

    for (int i = 0; i < 16; i++) {
      final a = simdA[i];
      final b = simdB[i];
      dotProduct += a * b;
      normA += a * a;
      normB += b * b;
    }

    final dot = dotProduct.x + dotProduct.y + dotProduct.z + dotProduct.w;
    final sumNormA = normA.x + normA.y + normA.z + normA.w;
    final sumNormB = normB.x + normB.y + normB.z + normB.w;

    if (sumNormA <= 0.0 || sumNormB <= 0.0) return 0.0;
    return (dot / (math.sqrt(sumNormA) * math.sqrt(sumNormB))).clamp(-1.0, 1.0);
  }

  /// Computes average / centroid vector from multiple weighted vectors.
  static Uint8List computeCentroid(List<Uint8List> vectors, List<double> weights) {
    if (vectors.isEmpty || vectors.length != weights.length) {
      return Uint8List(256);
    }

    final sum = Float32List(64);
    double totalWeight = 0.0;

    for (int v = 0; v < vectors.length; v++) {
      final rawBlob = vectors[v];
      final w = weights[v];
      if (rawBlob.length != 256 || w == 0.0) continue;

      final blob = ensureAligned(rawBlob);
      final floats = Float32List.view(blob.buffer, blob.offsetInBytes, 64);
      for (int i = 0; i < 64; i++) {
        sum[i] += floats[i] * w;
      }
      totalWeight += w.abs();
    }

    if (totalWeight <= 0.0) return Uint8List(256);

    // Normalize result
    double sumSq = 0.0;
    for (int i = 0; i < 64; i++) {
      sumSq += sum[i] * sum[i];
    }
    final norm = math.sqrt(sumSq);
    if (norm > 0.0) {
      for (int i = 0; i < 64; i++) {
        sum[i] /= norm;
      }
    }

    return Uint8List.view(sum.buffer);
  }
}
