import 'dart:math' as math;
import 'package:fensy/plugins/models/media_item.dart';

/// Normalization, canonical key computation, and deduplication engine for
/// cross-plugin media catalog items.
abstract final class MediaTitleNormalizer {
  static final _yearRegex = RegExp(r'\b(19\d\d|20\d\d)\b');

  // Noise tokens commonly found inside brackets/parentheses or appended to titles.
  static final _noiseTokenPattern = RegExp(
    r'\b(1080p|720p|480p|360p|2160p|4k|uhd|bluray|bdrip|brrip|web-?dl|webrip|hdrip|'
    r'hdtv|dvdrip|remux|x264|x265|hevc|h264|h265|10bit|aac|ddp?5\.1|atmos|esub|msub|'
    r'dual audio|multi audio|hindi|bengali|tamil|telugu|kannada|malayalam|english|'
    r'dubbed|subbed|cam|hdcam|predvd|rip|remastered|extended|directors cut)\b',
    caseSensitive: false,
  );

  static final _seasonTagRegex = RegExp(
    r'\b(season\s*\d+|s\d+(-s?\d+)?|all\s*seasons?|complete\s*series)\b',
    caseSensitive: false,
  );

  static final _partTagRegex = RegExp(
    r'\b(part\s*\d+|vol(ume)?\.?\s*\d+)\b',
    caseSensitive: false,
  );

  static final _nonAlphaNum = RegExp(r'[^a-z0-9]+');

  /// Normalizes Unicode diacritics into plain ASCII equivalents (e.g. Pokémon -> Pokemon).
  static String removeDiacritics(String str) {
    const withDia = 'ÀÁÂÃÄÅàáâãäåÒÓÔÕÖØòóôõöøÈÉÊËèéêëðÇçÐÌÍÎÏìíîïÙÚÛÜùúûüÑñŠšŸÿýŽž';
    const without = 'AAAAAAaaaaaaOOOOOOooooooEEEEeeeeeCcDIIIIiiiiUUUUuuuuNnSsYyyZz';
    var res = str;
    for (var i = 0; i < withDia.length; i++) {
      res = res.replaceAll(withDia[i], without[i]);
    }
    return res;
  }

  /// Extracts 4-digit release year from metadata or title.
  static int? extractYear(String? rawYear, String title) {
    if (rawYear != null && rawYear.trim().isNotEmpty) {
      final m = _yearRegex.firstMatch(rawYear);
      if (m != null) {
        return int.tryParse(m.group(1)!);
      }
    }
    final titleMatch = _yearRegex.firstMatch(title);
    if (titleMatch != null) {
      return int.tryParse(titleMatch.group(1)!);
    }
    return null;
  }

  /// Extracts season identifier (e.g. 's1', 's2') or empty if not present.
  static String extractSeasonTag(String title) {
    final m = _seasonTagRegex.firstMatch(title);
    if (m == null) return '';
    final raw = m.group(1)!.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    if (raw.startsWith('season')) {
      return 's${raw.substring(6)}';
    }
    return raw;
  }

  /// Extracts part or volume tag (e.g. 'part1', 'vol2') or empty if not present.
  static String extractPartTag(String title) {
    final m = _partTagRegex.firstMatch(title);
    if (m == null) return '';
    return m.group(1)!.toLowerCase().replaceAll(RegExp(r'\s+'), '');
  }

  /// Extracts bracketed candidate alternative titles, ignoring noise-only tags.
  static List<String> extractAliases(String rawTitle) {
    final aliases = <String>[];
    final bracketMatches = RegExp(r'\[(.*?)\]|\((.*?)\)').allMatches(rawTitle);
    for (final match in bracketMatches) {
      final inner = (match.group(1) ?? match.group(2) ?? '').trim();
      if (inner.isEmpty) continue;
      // If it contains only a year, skip
      if (_yearRegex.hasMatch(inner) && inner.length <= 6) continue;
      // If it contains only noise tokens, skip
      final stripped = inner.replaceAll(_noiseTokenPattern, '').trim();
      if (stripped.length >= 3 && !RegExp(r'^\d+$').hasMatch(stripped)) {
        aliases.add(cleanTitle(stripped));
      }
    }
    return aliases;
  }

  /// Strips noise tokens, bracketed scene labels, and punctuation to produce a
  /// clean normalized title.
  static String cleanTitle(String title) {
    var s = removeDiacritics(title).toLowerCase();

    // Selectively strip brackets only if they contain noise or year
    s = s.replaceAllMapped(RegExp(r'\[(.*?)\]|\((.*?)\)'), (match) {
      final inner = match.group(1) ?? match.group(2) ?? '';
      if (_noiseTokenPattern.hasMatch(inner) || _yearRegex.hasMatch(inner)) {
        return ' ';
      }
      return match.group(0)!; // keep bracket if it might be an actual title part
    });

    // Strip standalone noise words
    s = s.replaceAll(_noiseTokenPattern, ' ');
    // Strip season & part tags from the title string (tracked separately in key)
    s = s.replaceAll(_seasonTagRegex, ' ');
    s = s.replaceAll(_partTagRegex, ' ');
    s = s.replaceAll('&', ' and ');
    s = s.replaceAll(_nonAlphaNum, ' ');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  /// Computes canonical deduplication key for a MediaItem:
  /// format: `type:cleanTitle:seasonTag:partTag:year`
  static String computeKey(MediaItem item) {
    final clean = cleanTitle(item.title);
    final season = extractSeasonTag(item.title);
    final part = extractPartTag(item.title);
    final year = extractYear(item.year, item.title);
    final yearStr = year != null ? ':$year' : '';
    final seasonStr = season.isNotEmpty ? ':$season' : '';
    final partStr = part.isNotEmpty ? ':$part' : '';
    return '${item.type.name}:$clean$seasonStr$partStr$yearStr';
  }

  /// Evaluates whether two media items represent the same underlying content.
  static bool isMatch(MediaItem a, MediaItem b) {
    // 1. Never merge items from the same plugin
    if (a.pluginId != null && b.pluginId != null && a.pluginId == b.pluginId) {
      return false;
    }

    // 2. Type mismatch -> never merge
    if (a.type != b.type) return false;

    // 3. Exact Canonical ID match (IMDb or TMDb) -> 100% Match
    if (a.imdbId != null && b.imdbId != null && a.imdbId == b.imdbId) {
      return true;
    }
    if (a.tmdbId != null && b.tmdbId != null && a.tmdbId == b.tmdbId) {
      return true;
    }

    // 4. Season or Part tag conflict -> do not merge S1 with S2 or Vol 1 with Vol 2
    final sA = extractSeasonTag(a.title);
    final sB = extractSeasonTag(b.title);
    if (sA.isNotEmpty && sB.isNotEmpty && sA != sB) return false;

    final pA = extractPartTag(a.title);
    final pB = extractPartTag(b.title);
    if (pA.isNotEmpty && pB.isNotEmpty && pA != pB) return false;

    // 5. Year validation (allow ±1 year for theatrical vs streaming release dates)
    final yA = extractYear(a.year, a.title);
    final yB = extractYear(b.year, b.title);
    final yearsMatch = (yA == null || yB == null) || (yA - yB).abs() <= 1;
    if (!yearsMatch) return false;

    // 6. Direct clean title match
    final cleanA = cleanTitle(a.title);
    final cleanB = cleanTitle(b.title);
    if (cleanA.isNotEmpty && cleanA == cleanB) {
      return true;
    }

    // 7. Bracketed Alias match (e.g. "Tinker Bell and the Pirate Fairy [The Pirate Fairy]")
    final aliasesA = [cleanA, ...extractAliases(a.title)];
    final aliasesB = [cleanB, ...extractAliases(b.title)];
    for (final aliasA in aliasesA) {
      for (final aliasB in aliasesB) {
        if (aliasA.isNotEmpty && aliasA == aliasB) {
          return true;
        }
      }
    }

    // 8. Fuzzy token similarity >= 88%
    if (cleanA.length >= 5 && cleanB.length >= 5) {
      final sim = jaroWinklerSimilarity(cleanA, cleanB);
      if (sim >= 0.88) {
        return true;
      }
    }

    return false;
  }

  /// Calculates Jaro-Winkler string similarity between two strings (0.0 to 1.0).
  static double jaroWinklerSimilarity(String s1, String s2) {
    if (s1 == s2) return 1.0;
    if (s1.isEmpty || s2.isEmpty) return 0.0;

    final matchDistance = (math.max(s1.length, s2.length) / 2).floor() - 1;
    final s1Matches = List<bool>.filled(s1.length, false);
    final s2Matches = List<bool>.filled(s2.length, false);

    var matches = 0;
    for (var i = 0; i < s1.length; i++) {
      final start = math.max(0, i - matchDistance);
      final end = math.min(i + matchDistance + 1, s2.length);

      for (var j = start; j < end; j++) {
        if (!s2Matches[j] && s1[i] == s2[j]) {
          s1Matches[i] = true;
          s2Matches[j] = true;
          matches++;
          break;
        }
      }
    }

    if (matches == 0) return 0.0;

    var transpositions = 0.0;
    var k = 0;
    for (var i = 0; i < s1.length; i++) {
      if (!s1Matches[i]) continue;
      while (!s2Matches[k]) {
        k++;
      }
      if (s1[i] != s2[k]) {
        transpositions += 0.5;
      }
      k++;
    }

    final m = matches.toDouble();
    final jaro = ((m / s1.length) + (m / s2.length) + ((m - transpositions) / m)) / 3.0;

    // Winkler prefix bonus (up to 4 characters)
    var prefix = 0;
    final maxPrefix = math.min(4, math.min(s1.length, s2.length));
    for (var i = 0; i < maxPrefix; i++) {
      if (s1[i] == s2[i]) {
        prefix++;
      } else {
        break;
      }
    }

    return jaro + (prefix * 0.1 * (1.0 - jaro));
  }

  /// Merges two matching MediaItems, picking highest quality metadata and
  /// consolidating all alternate sources.
  static MediaItem merge(MediaItem primary, MediaItem secondary) {
    // Determine winner based on poster quality, rating, and synopsis completeness
    final primaryScore = (primary.rating ?? 0.0) +
        (primary.posterUrl?.startsWith('https') == true ? 2.0 : 0.0) +
        ((primary.synopsis?.length ?? 0) > 50 ? 1.0 : 0.0);

    final secondaryScore = (secondary.rating ?? 0.0) +
        (secondary.posterUrl?.startsWith('https') == true ? 2.0 : 0.0) +
        ((secondary.synopsis?.length ?? 0) > 50 ? 1.0 : 0.0);

    final base = primaryScore >= secondaryScore ? primary : secondary;
    final other = primaryScore >= secondaryScore ? secondary : primary;

    final mergedSources = <MediaSourceRef>[];
    // Collect existing alternate sources
    mergedSources.addAll(base.alternateSources);

    // Add base as a mirror if not present
    if (base.pluginId != null &&
        !mergedSources.any((s) => s.pluginId == base.pluginId && s.id == base.id)) {
      mergedSources.add(MediaSourceRef(
        pluginId: base.pluginId!,
        id: base.id,
        title: base.title,
        quality: base.quality,
        rating: base.rating,
        posterUrl: base.posterUrl,
      ));
    }

    // Add other as a mirror
    if (other.pluginId != null &&
        !mergedSources.any((s) => s.pluginId == other.pluginId && s.id == other.id)) {
      mergedSources.add(MediaSourceRef(
        pluginId: other.pluginId!,
        id: other.id,
        title: other.title,
        quality: other.quality,
        rating: other.rating,
        posterUrl: other.posterUrl,
      ));
    }
    mergedSources.addAll(other.alternateSources.where(
      (s) => !mergedSources.any((existing) => existing.pluginId == s.pluginId && existing.id == s.id),
    ));

    return base.copyWith(
      rating: math.max(base.rating ?? 0.0, other.rating ?? 0.0) > 0
          ? math.max(base.rating ?? 0.0, other.rating ?? 0.0)
          : null,
      posterUrl: (base.posterUrl != null && base.posterUrl!.isNotEmpty)
          ? base.posterUrl
          : other.posterUrl,
      bannerUrl: base.bannerUrl ?? other.bannerUrl,
      synopsis: ((base.synopsis?.length ?? 0) >= (other.synopsis?.length ?? 0))
          ? base.synopsis
          : other.synopsis,
      genres: (base.genres != null && base.genres!.isNotEmpty)
          ? base.genres
          : other.genres,
      imdbId: base.imdbId ?? other.imdbId,
      tmdbId: base.tmdbId ?? other.tmdbId,
      alternateSources: mergedSources,
    );
  }

  /// Deduplicates a list of media items across multiple plugins.
  static List<MediaItem> deduplicate(List<MediaItem> items) {
    if (items.length <= 1) return items;

    final result = <MediaItem>[];
    for (final item in items) {
      var merged = false;
      for (var i = 0; i < result.length; i++) {
        if (isMatch(result[i], item)) {
          result[i] = merge(result[i], item);
          merged = true;
          break;
        }
      }
      if (!merged) {
        // Ensure item itself is registered in alternateSources if pluginId is present
        final itemWithSelfRef = (item.pluginId != null && item.alternateSources.isEmpty)
            ? item.copyWith(
                alternateSources: [
                  MediaSourceRef(
                    pluginId: item.pluginId!,
                    id: item.id,
                    title: item.title,
                    quality: item.quality,
                    rating: item.rating,
                    posterUrl: item.posterUrl,
                  ),
                ],
              )
            : item;
        result.add(itemWithSelfRef);
      }
    }
    return result;
  }
}
