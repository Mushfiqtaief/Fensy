/// Single source of truth for separating playable video from non-video
/// catalog noise (software, games, APKs, books, tutorials, drivers).
///
/// The upstream catalog tags every post as `singleVideo`, so a title like
/// "Circle Network Apk" arrives looking exactly like a movie. These rules are
/// applied on catalog fetch, on offline index queries, and at render time.
abstract final class MediaFilter {
  /// Root/sub category ids that never contain playable video.
  static const Set<String> blockedCategoryIds = {'11', '12', '13', '14', '36'};

  /// SQL fragment for `media_items` aliased as `m`.
  static const String sqlGuard =
      "m.category_id NOT IN ('11','12','13','14','36') "
      "AND (m.sub_category_id IS NULL OR m.sub_category_id NOT IN ('11','12','13','14','36'))";

  static final List<String> _categoryKeywords = [
    'software',
    'softwares',
    'pc software',
    'windows software',
    'game',
    'games',
    'pc game',
    'pc games',
    'console games',
    'linux games',
    'game mods',
    'application',
    'applications',
    'app',
    'apps',
    'apk',
    'android apps',
    'android games',
    'mobile apps',
    'iphone apps',
    'operating system',
    'operating systems',
    'windows os',
    'utility',
    'utilities',
    'tools',
    'toolkit',
    'driver',
    'drivers',
    'crack',
    'iso',
    'antivirus',
    'tutorial',
    'tutorials',
    'ebook',
    'ebooks',
    'audiobook',
    'audiobooks',
    'magazine',
    'magazines',
    'comic',
    'comics',
    'book',
    'books',
    'pdf',
    'pdf books',
    'firmware',
  ];

  static final List<RegExp> _categoryPatterns = _compile(_categoryKeywords);

  static final List<String> _titleKeywords = [
    'apk',
    'apks',
    'pc software',
    'software',
    'portable',
    'repack',
    'repacks',
    'multiboot',
    'keymaker',
    'keygen',
    'crack',
    'cracked',
    'activator',
    'driver',
    'drivers',
    'setup',
    'installer',
    'toolkit',
    'pc game',
    'pc games',
    'android app',
    'android apps',
    'android game',
    'android games',
    'windows os',
    'windows 7',
    'windows 8',
    'windows 10',
    'windows 11',
    'macos',
    'pcmover',
    'pctrans',
    'after effects',
    'premiere pro',
    'photoshop',
    'illustrator',
    'modelsim',
    'matlab',
    'autocad',
    'easeus',
    'medi cat',
    'probook',
    'notebook pc',
    'iso',
  ];

  static final List<RegExp> _titlePatterns = _compile(_titleKeywords);

  static const List<String> blockedExtensions = [
    '.exe',
    '.zip',
    '.rar',
    '.7z',
    '.iso',
    '.apk',
    '.dmg',
    '.msi',
    '.pkg',
    '.bin',
    '.cue',
    '.torrent',
    '.pdf',
    '.epub',
    '.mobi',
    '.cbr',
    '.cbz',
    '.tar',
    '.gz',
  ];

  static List<RegExp> _compile(List<String> keywords) => [
        for (final kw in keywords)
          RegExp(r'\b' + RegExp.escape(kw) + r'\b', caseSensitive: false),
      ];

  static bool isBlockedCategoryId(String? id) {
    if (id == null) return false;
    return blockedCategoryIds.contains(id.trim());
  }

  static bool _matchesAny(String text, List<RegExp> patterns) {
    if (text.isEmpty) return false;
    for (final p in patterns) {
      if (p.hasMatch(text)) return true;
    }
    return false;
  }

  /// True when a category name denotes non-video content.
  static bool isNonVideoCategory(String name) {
    final lower = name.toLowerCase().trim();
    if (lower.isEmpty) return false;
    // Exact phrase keywords; word boundaries keep 'Happiness' a valid title.
    for (final pattern in _categoryPatterns) {
      if (pattern.hasMatch(lower)) return true;
    }
    return false;
  }

  /// True when a title (or synopsis) denotes non-video content.
  static bool isNonVideoMedia(String title, [String? synopsis]) {
    final lowerTitle = title.toLowerCase();
    final lowerSynopsis = synopsis?.toLowerCase() ?? '';

    for (final ext in blockedExtensions) {
      if (lowerTitle.endsWith(ext) ||
          lowerTitle.contains('$ext ') ||
          lowerTitle.contains('$ext]') ||
          lowerTitle.contains('$ext)') ||
          lowerSynopsis.endsWith(ext) ||
          lowerSynopsis.contains('$ext ')) {
        return true;
      }
    }

    if (_matchesAny(lowerTitle, _titlePatterns)) return true;

    // "(PC)" style platform markers used by software posts.
    if (RegExp(r'\(pc\)', caseSensitive: false).hasMatch(lowerTitle)) return true;
    if (RegExp(r'\bpc\b', caseSensitive: false).hasMatch(lowerTitle) &&
        _matchesAny(lowerTitle, _titlePatterns)) {
      return true;
    }

    return false;
  }

  /// Combined decision used by parsers and index queries.
  static bool isPlayable({
    required String? title,
    String? synopsis,
    String? categoryId,
    String? subCategoryId,
    String? categoryName,
    String? subCategoryName,
  }) {
    if (isBlockedCategoryId(categoryId) || isBlockedCategoryId(subCategoryId)) {
      return false;
    }
    if (categoryName != null && isNonVideoCategory(categoryName)) return false;
    if (subCategoryName != null && isNonVideoCategory(subCategoryName)) {
      return false;
    }
    if (title == null || title.trim().isEmpty) return false;
    return !isNonVideoMedia(title, synopsis);
  }
}
