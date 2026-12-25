/// Normalizes noisy raw release quality/audio tags (e.g. `1080P, WEB-BL Hin+Chi`,
/// `2160p HDR10 WEB-DL Dual Audio`) into restrained, user-friendly metadata.
class MediaBadgeInfo {
  final String? resolution;
  final bool isHdr;
  final List<String> languages;
  final String? sourceFormat;

  const MediaBadgeInfo({
    this.resolution,
    this.isHdr = false,
    this.languages = const [],
    this.sourceFormat,
  });

  /// Poster artwork stays clean unless the release is genuinely 4K.
  String? get posterStamp => resolution == '4K' ? '4K' : null;

  /// Clean resolution + HDR pill for Hero Spotlights and Watch/About screens.
  String? get heroPill {
    if (resolution == '4K') return isHdr ? '4K HDR' : '4K';
    if (resolution == 'HD') return isHdr ? 'HD HDR' : 'HD';
    return isHdr ? 'HDR' : null;
  }

  /// Human-readable audio summary (e.g. `Hindi · Chinese`).
  String? get audioSummary => languages.isEmpty ? null : languages.join(' · ');

  /// Concise technical format line (e.g. `4K HDR · BluRay` or `HD · WEB-DL`).
  String? get formatSummary {
    final res = heroPill;
    if (res != null && sourceFormat != null) return '$res · $sourceFormat';
    return res ?? sourceFormat;
  }
}

abstract final class MediaBadgeFormatter {
  static final _re4k = RegExp(r'\b(2160p|4k|uhd)\b', caseSensitive: false);
  static final _reHd = RegExp(r'\b(1080p|fhd|720p|hd)\b', caseSensitive: false);
  static final _reHdr =
      RegExp(r'\b(hdr10\+?|hdr|dolby[\s._-]*vision|dv)\b', caseSensitive: false);
  static final _reDual = RegExp(r'\bdual[\s._-]*audio\b', caseSensitive: false);

  static const _langRules = <({String pattern, String label})>[
    (pattern: r'\b(hindi|hin)\b', label: 'Hindi'),
    (pattern: r'\b(english|eng)\b', label: 'English'),
    (pattern: r'\b(bangla|bengali|ben|ban)\b', label: 'Bangla'),
    (pattern: r'\b(chinese|chi|mandarin|cantonese)\b', label: 'Chinese'),
    (pattern: r'\b(japanese|jap|jpn)\b', label: 'Japanese'),
    (pattern: r'\b(korean|kor)\b', label: 'Korean'),
    (pattern: r'\b(tamil|tam)\b', label: 'Tamil'),
    (pattern: r'\b(telugu|tel)\b', label: 'Telugu'),
    (pattern: r'\b(malayalam|mal)\b', label: 'Malayalam'),
    (pattern: r'\b(spanish|spa|esp)\b', label: 'Spanish'),
    (pattern: r'\b(french|fre|fra)\b', label: 'French'),
    (pattern: r'\b(russian|rus)\b', label: 'Russian'),
    (pattern: r'\b(arabic|ara)\b', label: 'Arabic'),
  ];

  static MediaBadgeInfo parse(String? rawQuality, {String? title}) {
    final qualityText = rawQuality?.trim() ?? '';
    final titleText = title?.trim() ?? '';
    final combined = '$qualityText $titleText'.trim();
    if (combined.isEmpty) return const MediaBadgeInfo();

    // Parse resolution primarily from quality, falling back to title tags
    String? resolution;
    if (_re4k.hasMatch(qualityText) || _re4k.hasMatch(titleText)) {
      resolution = '4K';
    } else if (_reHd.hasMatch(qualityText) || _reHd.hasMatch(titleText)) {
      resolution = 'HD';
    }

    final isHdr = _reHdr.hasMatch(combined);

    // Parse source format for detail/about inspection only
    String? sourceFormat;
    if (RegExp(r'\bimax\b', caseSensitive: false).hasMatch(combined)) {
      sourceFormat = 'IMAX';
    } else if (RegExp(r'\b(blu[\s._-]*ray|bdrip|brrip|web-bl)\b',
            caseSensitive: false)
        .hasMatch(combined)) {
      sourceFormat = 'BluRay';
    } else if (RegExp(r'\b(web[\s._-]*dl|webrip)\b', caseSensitive: false)
        .hasMatch(combined)) {
      sourceFormat = 'WEB-DL';
    }

    // Parse human-readable language tokens (splitting '+' / '-' / '/' delimiters cleanly)
    final normalizedCombined = combined.replaceAll(RegExp(r'[+/|_-]+'), ' ');
    final langs = <String>[];
    final seen = <String>{};
    for (final rule in _langRules) {
      if (RegExp(rule.pattern, caseSensitive: false)
          .hasMatch(normalizedCombined)) {
        if (seen.add(rule.label)) {
          langs.add(rule.label);
        }
      }
    }
    if (langs.isEmpty && _reDual.hasMatch(normalizedCombined)) {
      langs.add('Dual Audio');
    }

    return MediaBadgeInfo(
      resolution: resolution,
      isHdr: isHdr,
      languages: List.unmodifiable(langs),
      sourceFormat: sourceFormat,
    );
  }
}
