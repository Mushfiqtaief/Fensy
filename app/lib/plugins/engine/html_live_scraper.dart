import 'package:dio/dio.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/models/playable_source.dart';
import 'package:fensy/plugins/models/source_manifest.dart';

typedef HtmlFetchFn = Future<({Response<dynamic> response, String host})>
    Function(
  String endpoint, {
  Map<String, dynamic>? queryParameters,
  Map<String, String>? headers,
});

class _ParsedHtmlChannel {
  const _ParsedHtmlChannel({
    required this.item,
    required this.categorySlugs,
  });

  final MediaItem item;
  final Set<String> categorySlugs;
}

/// Declarative HTML + live stream scraper/resolver for `type: html-live` plugins.
/// All endpoints, regex selectors, and header rules come from the plugin YAML.
class HtmlLiveScraper {
  HtmlLiveScraper({
    required this.yaml,
    required this.manifest,
    required this.fetchFn,
  });

  final Map<dynamic, dynamic> yaml;
  final SourceManifest manifest;
  final HtmlFetchFn fetchFn;

  static const Duration _cacheTtl = Duration(minutes: 5);
  DateTime? _cachedAt;
  List<CategoryItem> _cachedCategories = const [];
  List<_ParsedHtmlChannel> _cachedChannels = const [];

  static Map<dynamic, dynamic>? _asMap(dynamic v) => v is Map ? v : null;

  static String _stripTags(String raw) {
    return raw
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&nbsp;', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  /// Converts channel slugs like `STAR-SPORTS-1` into readable titles while
  /// preserving short acronyms (`PTV`, `SSC1`, `HBO`, `1LIVE`).
  static String formatChannelTitle(String rawId) {
    final cleaned = rawId.trim();
    if (cleaned.isEmpty) return 'Live Channel';
    final parts = cleaned.split(RegExp(r'[-_]+'));
    return parts.where((p) => p.isNotEmpty).map((part) {
      if (part.length <= 3 || RegExp(r'^\d').hasMatch(part)) {
        return part.toUpperCase();
      }
      if (part.toUpperCase() == part && part.length <= 4) {
        return part;
      }
      return '${part[0].toUpperCase()}${part.substring(1).toLowerCase()}';
    }).join(' ');
  }

  static String _resolveRelativeUrl(String baseHost, String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    try {
      return Uri.parse(
        baseHost.endsWith('/') ? baseHost : '$baseHost/',
      ).resolve(trimmed).toString();
    } catch (_) {
      final cleanBase = baseHost.endsWith('/')
          ? baseHost.substring(0, baseHost.length - 1)
          : baseHost;
      final cleanPath = trimmed.startsWith('/') ? trimmed.substring(1) : trimmed;
      return '$cleanBase/$cleanPath';
    }
  }

  Future<void> _ensurePortalParsed({bool force = false}) async {
    final now = DateTime.now();
    if (!force &&
        _cachedAt != null &&
        now.difference(_cachedAt!) < _cacheTtl &&
        _cachedChannels.isNotEmpty) {
      return;
    }

    final catSection = _asMap(yaml['categories']);
    final catalogSection = _asMap(yaml['catalog']);
    final endpoint = catalogSection?['endpoint']?.toString() ??
        catSection?['endpoint']?.toString() ??
        '/';

    final res = await fetchFn(endpoint);
    final htmlText = res.response.data?.toString() ?? '';
    final activeHost = res.host;

    // 1. Parse categories
    final categories = <CategoryItem>[
      const CategoryItem(id: 'all', name: 'All Channels'),
    ];
    final seenCatIds = <String>{'all'};
    final catPattern = catSection?['pattern']?.toString() ?? '';
    if (catPattern.isNotEmpty && htmlText.isNotEmpty) {
      final idGroup = int.tryParse(catSection?['group_id']?.toString() ?? '1') ?? 1;
      final nameGroup =
          int.tryParse(catSection?['group_name']?.toString() ?? '2') ?? 2;
      final catRegex = RegExp(catPattern, caseSensitive: false, dotAll: true);
      for (final m in catRegex.allMatches(htmlText)) {
        if (m.groupCount < idGroup || m.groupCount < nameGroup) continue;
        final rawId = (m.group(idGroup) ?? '').trim().replaceAll('.', '');
        final rawName = _stripTags(m.group(nameGroup) ?? '');
        if (rawId.isEmpty || rawId == '*' || rawName.isEmpty) continue;
        final key = rawId.toLowerCase();
        if (seenCatIds.add(key)) {
          categories.add(CategoryItem(id: key, name: rawName));
        }
      }
    }

    // 2. Parse channel cards
    final channels = <_ParsedHtmlChannel>[];
    final seenIds = <String>{};
    final itemPattern = catalogSection?['item_pattern']?.toString() ?? '';
    if (itemPattern.isNotEmpty && htmlText.isNotEmpty) {
      final catGroup =
          int.tryParse(catalogSection?['group_category']?.toString() ?? '1') ??
              1;
      final idGroup =
          int.tryParse(catalogSection?['group_id']?.toString() ?? '2') ?? 2;
      final posterGroup =
          int.tryParse(catalogSection?['group_poster']?.toString() ?? '3') ?? 3;
      final posterTpl =
          catalogSection?['poster_template']?.toString() ?? '{base_url}/{poster}';

      final itemRegex = RegExp(itemPattern, caseSensitive: false, dotAll: true);
      for (final m in itemRegex.allMatches(htmlText)) {
        final maxGroup =
            [catGroup, idGroup, posterGroup].reduce((a, b) => a > b ? a : b);
        if (m.groupCount < maxGroup) continue;

        final rawCats = (m.group(catGroup) ?? '').trim().toLowerCase();
        final id = (m.group(idGroup) ?? '').trim();
        final rawPoster = (m.group(posterGroup) ?? '').trim();
        if (id.isEmpty || !seenIds.add(id)) continue;

        final slugs = rawCats
            .split(RegExp(r'\s+'))
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toSet();

        final poster = rawPoster.isEmpty
            ? null
            : _resolveRelativeUrl(
                activeHost,
                posterTpl
                    .replaceAll('{base_url}', activeHost)
                    .replaceAll('{poster}', rawPoster),
              );

        channels.add(
          _ParsedHtmlChannel(
            categorySlugs: slugs,
            item: MediaItem(
              id: id,
              title: formatChannelTitle(id),
              type: MediaType.live,
              posterUrl: poster,
              quality: 'LIVE',
              genres: slugs.isEmpty ? 'Live TV' : slugs.join(', '),
              pluginId: manifest.id,
            ),
          ),
        );
      }
    }

    _cachedCategories = categories;
    _cachedChannels = channels;
    _cachedAt = now;
    AppLogger.info(
      'HtmlLiveScraper',
      'Parsed ${categories.length} categories & ${channels.length} channels from ${manifest.id} ($activeHost)',
    );
  }

  Future<List<CategoryItem>> getCategories() async {
    await _ensurePortalParsed();
    return _cachedCategories;
  }

  Future<List<MediaItem>> getCatalog({
    required String categoryId,
    int page = 1,
  }) async {
    await _ensurePortalParsed();
    // All matching HTML channels are returned on page 1; page > 1 yields empty
    // so infinite-scroll stops cleanly after loading all channels.
    if (page > 1) return const [];
    final key = categoryId.trim().toLowerCase();
    if (key.isEmpty || key == 'all' || key == '*' || key == 'feed_for_you') {
      return _cachedChannels.map((c) => c.item).toList();
    }
    return _cachedChannels
        .where((c) => c.categorySlugs.contains(key))
        .map((c) => c.item)
        .toList();
  }

  Future<List<MediaItem>> search(String query) async {
    await _ensurePortalParsed();
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return const [];
    return _cachedChannels
        .where(
          (c) =>
              c.item.title.toLowerCase().contains(q) ||
              c.item.id.toLowerCase().contains(q) ||
              c.categorySlugs.any((s) => s.contains(q)),
        )
        .map((c) => c.item)
        .toList();
  }

  Future<PlayableSource> resolve(String mediaId) async {
    final section = _asMap(yaml['resolve']);
    if (section == null) {
      throw const FormatException('Missing resolve section in html-live YAML.');
    }

    final rawEndpoint = section['endpoint']?.toString() ?? '/play.php?stream={id}';
    final endpoint =
        rawEndpoint.replaceAll('{id}', Uri.encodeComponent(mediaId));
    final refererTpl = section['referer']?.toString() ?? '{base_url}/';

    final res = await fetchFn(
      endpoint,
      headers: {
        'Referer': refererTpl.replaceAll(
          '{base_url}',
          manifest.baseUrl.isNotEmpty
              ? manifest.baseUrl
              : (manifest.fallbackUrl ?? ''),
        ),
      },
    );

    final body = res.response.data?.toString() ?? '';
    final activeHost = res.host;

    final extractPattern = section['extract_regex']?.toString() ?? '';
    if (extractPattern.isEmpty) {
      throw const FormatException('html-live resolve requires extract_regex.');
    }
    final extractGroup =
        int.tryParse(section['extract_group']?.toString() ?? '1') ?? 1;
    final match = RegExp(extractPattern, caseSensitive: false, dotAll: true)
        .firstMatch(body);
    final extractedRaw = (match != null && match.groupCount >= extractGroup)
        ? (match.group(extractGroup) ?? '').trim()
        : '';

    if (extractedRaw.isEmpty) {
      throw StateError('Live stream URL could not be extracted for "$mediaId".');
    }

    final extractedUrl = _resolveRelativeUrl(activeHost, extractedRaw);
    final replaceFrom = section['replace_from']?.toString() ?? '';
    final replaceTo = section['replace_to']?.toString() ?? '';
    final streamUrl = replaceFrom.isNotEmpty
        ? extractedUrl.replaceAll(replaceFrom, replaceTo)
        : extractedUrl;

    final refererMode = section['stream_referer_mode']?.toString() ?? '';
    final streamHeaders = <String, String>{
      for (final entry in manifest.headers.entries)
        if (entry.key.toLowerCase() != 'connection') entry.key: entry.value,
      if (refererMode == 'extracted_url') 'Referer': extractedUrl,
    };

    return PlayableSource(
      title: formatChannelTitle(mediaId),
      isMovie: false,
      directUrl: streamUrl,
      headers: streamHeaders,
    );
  }
}
