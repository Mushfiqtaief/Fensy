import 'package:dio/dio.dart';
import 'package:fensy/catalog/media_filter.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/network/proxied_client.dart';
import 'package:fensy/plugins/engine/bdix_rewriter.dart';
import 'package:fensy/plugins/engine/html_live_scraper.dart';
import 'package:fensy/plugins/engine/json_path_evaluator.dart';
import 'package:fensy/plugins/models/category_item.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:fensy/plugins/models/playable_source.dart';
import 'package:fensy/plugins/models/source_manifest.dart';
import 'package:yaml/yaml.dart';

abstract class ContentSource {
  SourceManifest get manifest;
  Future<List<CategoryItem>> getCategories();
  Future<List<MediaItem>> getCatalog({required String categoryId, int page = 1});
  Future<List<MediaItem>> search(String query);
  Future<PlayableSource> resolve(String mediaId);
  void close() {}
}

class YamlSourceEngine implements ContentSource {
  final Map<dynamic, dynamic> yaml;
  @override
  final SourceManifest manifest;
  final Dio dio;
  final Map<String, String> ipRewriteMap = {};
  late final HtmlLiveScraper? _htmlLiveScraper =
      manifest.type.trim().toLowerCase() == 'html-live'
          ? HtmlLiveScraper(
              yaml: yaml,
              manifest: manifest,
              fetchFn: _getWithFallbackHost,
            )
          : null;

  @override
  void close() => dio.close();

  YamlSourceEngine._({
    required this.yaml,
    required this.manifest,
    required this.dio,
  }) {
    final rawRewrite = yaml['ip_rewrite'];
    if (rawRewrite is Map) {
      for (final entry in rawRewrite.entries) {
        ipRewriteMap[entry.key.toString()] = entry.value.toString();
      }
    }
  }

  factory YamlSourceEngine.fromYamlString(String yamlContent, {Dio? customDio}) {
    final doc = loadYaml(yamlContent);
    if (doc is! Map) {
      throw const FormatException('Plugin YAML must be a key-value map.');
    }
    final manifest = SourceManifest.fromYaml(doc);
    final isHtmlLive = manifest.type.trim().toLowerCase() == 'html-live';
    final dio = customDio ??
        createProxiedDio(
          baseOptions: BaseOptions(
            baseUrl: manifest.baseUrl,
            headers: manifest.headers,
            connectTimeout: Duration(seconds: isHtmlLive ? 6 : 12),
            receiveTimeout: Duration(seconds: isHtmlLive ? 8 : 15),
          ),
        );

    return YamlSourceEngine._(
      yaml: doc,
      manifest: manifest,
      dio: dio,
    );
  }

  List<String> get _hosts => [
        manifest.baseUrl,
        if (manifest.fallbackUrl != null && manifest.fallbackUrl!.isNotEmpty)
          manifest.fallbackUrl!,
      ];

  Future<({Response<dynamic> response, String host})> _getWithFallbackHost(
    String endpoint, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
  }) async {
    final hosts = _hosts;
    DioException? lastError;
    for (var i = 0; i < hosts.length; i++) {
      final host = hosts[i];
      final effectiveHeaders = headers == null
          ? null
          : {
              for (final e in headers.entries)
                e.key: e.value.replaceAll('{base_url}', host),
            };
      try {
        final res = await dio.get<Object>(
          '$host$endpoint',
          queryParameters: queryParameters,
          options: Options(
            headers: effectiveHeaders,
            extra: {'skip_retry': i < hosts.length - 1},
          ),
        );
        return (response: res, host: host);
      } on DioException catch (e) {
        lastError = e;
        if (i == hosts.length - 1) rethrow;
        AppLogger.warn(
          'YamlEngine',
          'Primary URL $host failed ($e). Retrying with fallback: ${hosts[i + 1]}',
        );
      }
    }
    throw lastError!;
  }

  Future<Response<dynamic>> _getWithFallback(
    String endpoint, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
  }) async {
    final res = await _getWithFallbackHost(
      endpoint,
      queryParameters: queryParameters,
      headers: headers,
    );
    return res.response;
  }

  static Map? _asMap(dynamic val) => val is Map ? val : null;

  @override
  Future<List<CategoryItem>> getCategories() async {
    final live = _htmlLiveScraper;
    if (live != null) return live.getCategories();
    final section = yaml['categories'];
    if (section is! Map) return [];

    final endpoint = section['endpoint']?.toString() ?? '/api/categories';
    final selector = section['selector']?.toString() ?? '\$';
    final rawParams = _asMap(section['params']);
    final mapping = _asMap(section['mapping']);

    Map<String, dynamic>? queryParams;
    if (rawParams != null && rawParams.isNotEmpty) {
      queryParams = {
        for (final entry in rawParams.entries)
          entry.key.toString(): entry.value.toString(),
      };
    }

    final res = await _getWithFallback(endpoint, queryParameters: queryParams);
    final rawList = JsonPathEvaluator.extract(res.data, selector);
    if (rawList is! List) return [];

    final categories = <CategoryItem>[];
    for (final raw in rawList) {
      if (raw is Map) {
        final idPath = mapping?['id']?.toString() ?? '\$.id';
        final namePath = mapping?['name']?.toString() ?? '\$.name';
        final childrenPath = mapping?['children']?.toString() ?? '\$.subCategory';

        final id = JsonPathEvaluator.extract(raw, idPath)?.toString() ?? '';
        final name = JsonPathEvaluator.extract(raw, namePath)?.toString() ?? '';

        if (isNonVideoCategory(name)) {
          continue;
        }

        final rawChildren = JsonPathEvaluator.extract(raw, childrenPath);

        final children = <CategoryItem>[];
        if (rawChildren is List) {
          for (final c in rawChildren) {
            if (c is Map) {
              final cid = JsonPathEvaluator.extract(c, idPath)?.toString() ?? '';
              final cname = JsonPathEvaluator.extract(c, namePath)?.toString() ?? '';
              if (cid.isNotEmpty && cname.isNotEmpty && !isNonVideoCategory(cname)) {
                children.add(CategoryItem(id: cid, name: cname, parentId: id));
              }
            }
          }
        }

        if (id.isNotEmpty && name.isNotEmpty) {
          categories.add(CategoryItem(id: id, name: name, children: children));
        }
      }
    }
    return categories;
  }

  static bool isNonVideoCategory(String name) =>
      MediaFilter.isNonVideoCategory(name);

  static bool isNonVideoMedia(String title, [String? synopsis]) =>
      MediaFilter.isNonVideoMedia(title, synopsis);

  @override
  Future<List<MediaItem>> getCatalog({
    required String categoryId,
    int page = 1,
  }) async {
    final live = _htmlLiveScraper;
    if (live != null) return live.getCatalog(categoryId: categoryId, page: page);
    final section = yaml['catalog'];
    if (section is! Map) return [];

    final endpoint = section['endpoint']?.toString() ?? '/api/posts';
    final selector = section['selector']?.toString() ?? '\$.posts';
    final rawParams = _asMap(section['params']);
    final mapping = _asMap(section['mapping']);

    final queryParams = <String, dynamic>{};
    if (rawParams != null) {
      for (final entry in rawParams.entries) {
        final val = entry.value.toString()
            .replaceAll('{category_id}', categoryId)
            .replaceAll('{page}', page.toString());
        queryParams[entry.key.toString()] = val;
      }
    }

    final res = await _getWithFallback(endpoint, queryParameters: queryParams);
    final rawList = JsonPathEvaluator.extract(res.data, selector);
    if (rawList is! List) return [];

    return _parseMediaList(rawList, mapping);
  }

  @override
  Future<List<MediaItem>> search(String query) async {
    final live = _htmlLiveScraper;
    if (live != null) return live.search(query);
    final section = yaml['search'];
    if (section is! Map) return [];

    final endpoint = section['endpoint']?.toString() ?? '/api/posts';
    final selector = section['selector']?.toString() ?? '\$.posts';
    final rawParams = _asMap(section['params']);
    final mapping = _asMap(section['mapping']);

    final queryParams = <String, dynamic>{};
    if (rawParams != null) {
      for (final entry in rawParams.entries) {
        final val = entry.value.toString().replaceAll('{query}', query);
        queryParams[entry.key.toString()] = val;
      }
    }

    final res = await _getWithFallback(endpoint, queryParameters: queryParams);
    final rawList = JsonPathEvaluator.extract(res.data, selector);
    if (rawList is! List) return [];

    return _parseMediaList(rawList, mapping);
  }

  static String _cleanPath(String path) {
    final trimmed = path.trim();
    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      return trimmed.substring(1, trimmed.length - 1).trim();
    }
    return trimmed;
  }

  List<MediaItem> _parseMediaList(List rawList, Map? mapping) {
    final items = <MediaItem>[];
    for (final raw in rawList) {
      if (raw is Map) {
        final idPath = _cleanPath(mapping?['id']?.toString() ?? '\$.id');
        final titlePath = _cleanPath(mapping?['title']?.toString() ?? '\$.title');
        final typePath = _cleanPath(mapping?['type']?.toString() ?? '\$.type');
        final posterTpl = mapping?['poster']?.toString() ?? '';
        final yearPath = _cleanPath(mapping?['year']?.toString() ?? '\$.year');
        final qualityPath = _cleanPath(mapping?['quality']?.toString() ?? '\$.quality');
        final durationPath = _cleanPath(mapping?['duration']?.toString() ?? '\$.watchTime');
        final synopsisPath = _cleanPath(mapping?['synopsis']?.toString() ?? '\$.metaData');

        final id = JsonPathEvaluator.extract(raw, idPath)?.toString() ?? '';
        final title = JsonPathEvaluator.extract(raw, titlePath)?.toString() ?? '';
        final rawType = JsonPathEvaluator.extract(raw, typePath)?.toString();
        final year = JsonPathEvaluator.extract(raw, yearPath)?.toString();
        final quality = JsonPathEvaluator.extract(raw, qualityPath)?.toString();
        final duration = JsonPathEvaluator.extract(raw, durationPath)?.toString();
        final synopsis = JsonPathEvaluator.extract(raw, synopsisPath)?.toString();

        String? poster;
        if (posterTpl.isNotEmpty) {
          poster = JsonPathEvaluator.evaluateTemplate(
            posterTpl,
            raw,
            variables: {
              'base_url': manifest.baseUrl,
              'fallback_url': manifest.fallbackUrl ?? manifest.baseUrl,
            },
          );
        }

        if (id.isNotEmpty &&
            title.isNotEmpty &&
            !isNonVideoMedia(title, synopsis) &&
            !_hasNonVideoCategory(raw)) {
          items.add(
            MediaItem(
              id: id,
              title: title,
              type: MediaItem.parseType(rawType, title: title, synopsis: synopsis),
              posterUrl: poster,
              year: year,
              quality: quality,
              duration: duration,
              synopsis: synopsis,
              pluginId: manifest.id,
            ),
          );
        }
      }
    }
    return items;
  }

  /// Rejects posts whose raw `categories` list names a non-video category.
  static bool _hasNonVideoCategory(Map raw) {
    final rawCats = JsonPathEvaluator.extract(raw, '\$.categories');
    if (rawCats is! List) return false;
    for (final cat in rawCats) {
      if (cat is! Map) continue;
      final name = cat['name'];
      if (name != null && isNonVideoCategory(name.toString())) return true;
    }
    return false;
  }

  @override
  Future<PlayableSource> resolve(String mediaId) async {
    final live = _htmlLiveScraper;
    if (live != null) return live.resolve(mediaId);
    final section = yaml['resolve'];
    if (section is! Map) {
      throw const FormatException('Missing resolve section in plugin YAML.');
    }

    final rawEndpoint = section['endpoint']?.toString() ?? '/api/posts/{id}';
    final endpoint = rawEndpoint.replaceAll('{id}', Uri.encodeComponent(mediaId));

    final res = await _getWithFallback(endpoint);
    final data = res.data;

    final movieSection = _asMap(section['movie']);
    final seriesSection = _asMap(section['series']);

    final title = JsonPathEvaluator.extract(data, '\$.title')?.toString() ?? 'Media';
    final rawType = JsonPathEvaluator.extract(data, '\$.type')?.toString();
    final mediaType = MediaItem.parseType(rawType, title: title);

    if (mediaType == MediaType.series && seriesSection != null) {
      final seasonsPath = seriesSection['seasons']?.toString() ?? '\$.content';
      final seasonNameKey = seriesSection['season_name']?.toString() ?? '\$.seasonName';
      final episodesKey = seriesSection['episodes']?.toString() ?? '\$.episodes';
      final epTitleKey = seriesSection['episode_title']?.toString() ?? '\$.title';
      final epLinkKey = seriesSection['episode_link']?.toString() ?? '\$.link';

      final rawSeasons = JsonPathEvaluator.extract(data, seasonsPath);
      final seasons = <PlayableSeason>[];

      if (rawSeasons is List) {
        var sNum = 0;
        for (final rawS in rawSeasons) {
          if (rawS is Map) {
            sNum++;
            final sName = JsonPathEvaluator.extract(rawS, seasonNameKey)?.toString() ?? 'Season $sNum';
            final rawEps = JsonPathEvaluator.extract(rawS, episodesKey);
            final episodes = <PlayableEpisode>[];

            if (rawEps is List) {
              var epNum = 0;
              for (final rawEp in rawEps) {
                if (rawEp is Map) {
                  epNum++;
                  final epTitle = JsonPathEvaluator.extract(rawEp, epTitleKey)?.toString() ?? 'Episode $epNum';
                  var epLink = JsonPathEvaluator.extract(rawEp, epLinkKey)?.toString() ?? '';
                  if (epLink.isNotEmpty) {
                    epLink = BdixRewriter.rewriteUrl(epLink, ipRewriteMap);
                    episodes.add(
                      PlayableEpisode(
                        title: epTitle,
                        link: epLink,
                        seasonNum: sNum,
                        episodeNum: epNum,
                      ),
                    );
                  }
                }
              }
            }
            seasons.add(PlayableSeason(seasonName: sName, episodes: episodes));
          }
        }
      }

      return PlayableSource(
        title: title,
        isMovie: false,
        seasons: seasons,
        headers: manifest.headers,
      );
    } else {
      final linkPath = movieSection?['link']?.toString() ?? '\$.content';
      var directUrl = JsonPathEvaluator.extract(data, linkPath)?.toString() ?? '';
      if (directUrl.isNotEmpty) {
        directUrl = BdixRewriter.rewriteUrl(directUrl, ipRewriteMap);
      }

      return PlayableSource(
        title: title,
        isMovie: true,
        directUrl: directUrl,
        headers: manifest.headers,
      );
    }
  }
}
