import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

class FeedScoringWeights {
  final double vector;
  final double rating;
  final double recency;
  final double franchise;

  const FeedScoringWeights({
    this.vector = 0.50,
    this.rating = 0.20,
    this.recency = 0.15,
    this.franchise = 0.15,
  });

  FeedScoringWeights copyWith({
    double? vector,
    double? rating,
    double? recency,
    double? franchise,
  }) {
    return FeedScoringWeights(
      vector: vector ?? this.vector,
      rating: rating ?? this.rating,
      recency: recency ?? this.recency,
      franchise: franchise ?? this.franchise,
    );
  }

  /// Clamps each factor within safe operating bounds and normalizes to sum 1.0.
  FeedScoringWeights normalized() {
    final v = vector.clamp(0.32, 0.65);
    final r = rating.clamp(0.10, 0.32);
    final rec = recency.clamp(0.05, 0.28);
    final f = franchise.clamp(0.05, 0.25);
    final total = v + r + rec + f;
    if (total <= 0) return const FeedScoringWeights();
    return FeedScoringWeights(
      vector: v / total,
      rating: r / total,
      recency: rec / total,
      franchise: f / total,
    );
  }

  Map<String, dynamic> toJson() => {
        'vector': vector,
        'rating': rating,
        'recency': recency,
        'franchise': franchise,
      };

  factory FeedScoringWeights.fromJson(Map<String, dynamic> json) {
    return FeedScoringWeights(
      vector: (json['vector'] as num?)?.toDouble() ?? 0.50,
      rating: (json['rating'] as num?)?.toDouble() ?? 0.20,
      recency: (json['recency'] as num?)?.toDouble() ?? 0.15,
      franchise: (json['franchise'] as num?)?.toDouble() ?? 0.15,
    ).normalized();
  }
}

/// On-device contextual weight adapter using bounded gradient updates from
/// user clicks/completions/abandons so each user's ranking emphasis adapts privately.
class FeedBanditWeights {
  FeedBanditWeights._();

  static final FeedBanditWeights instance = FeedBanditWeights._();
  static const _prefsKey = 'fensy_feed_bandit_weights_v1';

  FeedScoringWeights _weights = const FeedScoringWeights();
  bool _loaded = false;

  FeedScoringWeights get weights => _weights;

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          _weights = FeedScoringWeights.fromJson(decoded);
        }
      }
    } catch (_) {}
  }

  /// Updates feature weights given feature activations in [0..1] and reward in [-1..1].
  Future<void> recordInteraction({
    required double vectorFeat,
    required double ratingFeat,
    required double recencyFeat,
    required double franchiseFeat,
    required double reward,
    double learningRate = 0.04,
  }) async {
    final step = learningRate * reward.clamp(-1.0, 1.0);
    _weights = FeedScoringWeights(
      vector: _weights.vector + step * (vectorFeat - 0.5),
      rating: _weights.rating + step * (ratingFeat - 0.5),
      recency: _weights.recency + step * (recencyFeat - 0.5),
      franchise: _weights.franchise + step * (franchiseFeat - 0.2),
    ).normalized();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, jsonEncode(_weights.toJson()));
    } catch (_) {}
  }

  /// Resets weights in memory (primarily for deterministic tests).
  void resetForTest([FeedScoringWeights initial = const FeedScoringWeights()]) {
    _weights = initial.normalized();
    _loaded = true;
  }
}

class _ImpressionEntry {
  int count;
  int lastSeenMs;

  _ImpressionEntry(this.count, this.lastSeenMs);

  Map<String, dynamic> toJson() => {'c': count, 't': lastSeenMs};
}

/// Tracks recently displayed feed items so repeated unclicked impressions
/// softly cool off and keep the Home feed fresh across visits.
class FeedImpressionTracker {
  FeedImpressionTracker._();

  static final FeedImpressionTracker instance = FeedImpressionTracker._();
  static const _prefsKey = 'fensy_feed_impressions_v1';
  static const int _windowMs = 48 * 60 * 60 * 1000;
  static const int _maxTracked = 250;

  final Map<String, _ImpressionEntry> _entries = {};
  bool _loaded = false;

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final cutoff = DateTime.now().millisecondsSinceEpoch - _windowMs;
      decoded.forEach((key, val) {
        if (val is Map) {
          final c = (val['c'] as num?)?.toInt() ?? 0;
          final t = (val['t'] as num?)?.toInt() ?? 0;
          if (c > 0 && t >= cutoff) {
            _entries[key.toString()] = _ImpressionEntry(c, t);
          }
        }
      });
    } catch (_) {}
  }

  Map<String, int> getCounts({int? nowMs}) {
    final cutoff = (nowMs ?? DateTime.now().millisecondsSinceEpoch) - _windowMs;
    _entries.removeWhere((_, e) => e.lastSeenMs < cutoff);
    return {
      for (final e in _entries.entries) e.key: e.value.count,
    };
  }

  Future<void> recordImpressions(Iterable<String> mediaIds, {int? nowMs}) async {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final cutoff = ts - _windowMs;
    _entries.removeWhere((_, e) => e.lastSeenMs < cutoff);

    for (final rawId in mediaIds) {
      final id = rawId.trim();
      if (id.isEmpty) continue;
      final prev = _entries[id];
      if (prev != null) {
        prev.count = (prev.count + 1).clamp(1, 6);
        prev.lastSeenMs = ts;
      } else {
        _entries[id] = _ImpressionEntry(1, ts);
      }
    }

    if (_entries.length > _maxTracked) {
      final sortedKeys = _entries.entries.toList()
        ..sort((a, b) => a.value.lastSeenMs.compareTo(b.value.lastSeenMs));
      final toRemove = _entries.length - _maxTracked;
      for (var i = 0; i < toRemove; i++) {
        _entries.remove(sortedKeys[i].key);
      }
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode({
          for (final e in _entries.entries) e.key: e.value.toJson(),
        }),
      );
    } catch (_) {}
  }

  Future<void> clearForItem(String mediaId) async {
    if (_entries.remove(mediaId) == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode({
          for (final e in _entries.entries) e.key: e.value.toJson(),
        }),
      );
    } catch (_) {}
  }

  void clearForTest() {
    _entries.clear();
    _loaded = true;
  }
}
