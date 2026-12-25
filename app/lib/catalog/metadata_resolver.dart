import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:fensy/catalog/media_dedupe.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/auth/auth_config.dart';
import 'package:fensy/plugins/models/media_item.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Direct metadata from IMDb via Cinemeta public API.
class ImdbMetadata {
  final String imdbId;
  final String? title;
  final String? year;
  final double? rating;
  final List<String> genres;
  final List<String> directors;
  final List<String> cast;
  final String? synopsis;

  const ImdbMetadata({
    required this.imdbId,
    this.title,
    this.year,
    this.rating,
    this.genres = const [],
    this.directors = const [],
    this.cast = const [],
    this.synopsis,
  });

  Map<String, dynamic> toJson() => {
        'imdbId': imdbId,
        'title': title,
        'year': year,
        'rating': rating,
        'genres': genres,
        'directors': directors,
        'cast': cast,
        'synopsis': synopsis,
      };

  factory ImdbMetadata.fromJson(Map<String, dynamic> json) => ImdbMetadata(
        imdbId: json['imdbId']?.toString() ?? '',
        title: json['title']?.toString(),
        year: json['year']?.toString(),
        rating: (json['rating'] as num?)?.toDouble(),
        genres: (json['genres'] as List?)?.map((e) => e.toString()).toList() ??
            const [],
        directors: (json['directors'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        cast:
            (json['cast'] as List?)?.map((e) => e.toString()).toList() ?? const [],
        synopsis: json['synopsis']?.toString(),
      );
}

/// Lightweight, free public metadata resolver connecting to Cinemeta (Stremio's API)
/// to fetch universal IMDb IDs (e.g. 'tt6468322') and direct IMDb metadata.
class MetadataResolver {
  MetadataResolver._();
  static final instance = MetadataResolver._();

  static const _cachePrefix = 'fensy_imdb_meta_';
  static const _detailsCachePrefix = 'fensy_imdb_detail_';
  final Map<String, String> _memoryCache = {};
  final Map<String, ImdbMetadata> _detailsCache = {};

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 4),
      receiveTimeout: const Duration(seconds: 4),
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Fensy/${AuthConfig.appVersion}',
        'Accept': 'application/json',
      },
    ),
  );

  /// Resolves an IMDb ID (e.g. 'tt1375666') for a given media title.
  Future<String?> resolveImdbId(
    String title, {
    MediaType type = MediaType.movie,
    int? year,
  }) async {
    final clean = MediaTitleNormalizer.cleanTitle(title);
    if (clean.isEmpty) return null;

    final typeStr = type == MediaType.series ? 'series' : 'movie';
    final cacheKey = '$typeStr:$clean${year != null ? ':$year' : ''}';

    // 1. Check in-memory cache
    if (_memoryCache.containsKey(cacheKey)) {
      return _memoryCache[cacheKey];
    }

    // 2. Check SharedPreferences cache
    try {
      final prefs = await SharedPreferences.getInstance();
      final cached = prefs.getString('$_cachePrefix$cacheKey');
      if (cached != null && cached.isNotEmpty) {
        _memoryCache[cacheKey] = cached;
        return cached;
      }
    } catch (_) {}

    // 3. Query Cinemeta free public catalog endpoint
    try {
      final encodedQuery = Uri.encodeComponent(clean);
      final url =
          'https://v3-cinemeta.strem.io/catalog/$typeStr/top/search=$encodedQuery.json';
      final res = await _dio.get(url);

      if (res.statusCode == 200 && res.data is Map) {
        final metas = res.data['metas'];
        if (metas is List && metas.isNotEmpty) {
          for (final m in metas) {
            if (m is Map) {
              final id = m['id']?.toString();
              final metaYear = int.tryParse(m['year']?.toString() ?? '');

              // If year specified, ensure tolerance within 1 year
              if (year != null && metaYear != null) {
                if ((year - metaYear).abs() > 1) continue;
              }

              if (id != null && id.startsWith('tt')) {
                _memoryCache[cacheKey] = id;
                _saveToPrefs('$_cachePrefix$cacheKey', id);
                return id;
              }
            }
          }
          final first = metas.first;
          if (first is Map && first['id'] != null) {
            final id = first['id'].toString();
            if (id.startsWith('tt')) {
              _memoryCache[cacheKey] = id;
              _saveToPrefs('$_cachePrefix$cacheKey', id);
              return id;
            }
          }
        }
      }
    } catch (e) {
      AppLogger.warn(
          'MetadataResolver', 'Cinemeta lookup failed for "$clean": $e');
    }

    return null;
  }

  /// Resolves direct IMDb metadata (rating, cast, genres, synopsis) via Cinemeta.
  Future<ImdbMetadata?> resolveMetadata(
    String title, {
    MediaType type = MediaType.movie,
    int? year,
    String? knownImdbId,
  }) async {
    final imdbId = knownImdbId ?? await resolveImdbId(title, type: type, year: year);
    if (imdbId == null || !imdbId.startsWith('tt')) return null;

    // 1. Memory cache
    if (_detailsCache.containsKey(imdbId)) {
      return _detailsCache[imdbId];
    }

    // 2. Disk cache
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedJson = prefs.getString('$_detailsCachePrefix$imdbId');
      if (cachedJson != null && cachedJson.isNotEmpty) {
        final meta = ImdbMetadata.fromJson(jsonDecode(cachedJson) as Map<String, dynamic>);
        _detailsCache[imdbId] = meta;
        return meta;
      }
    } catch (_) {}

    // 3. Network fetch
    final typeStr = type == MediaType.series ? 'series' : 'movie';
    try {
      final url = 'https://v3-cinemeta.strem.io/meta/$typeStr/$imdbId.json';
      final res = await _dio.get(url);
      if (res.statusCode == 200 && res.data is Map && res.data['meta'] is Map) {
        final m = res.data['meta'] as Map;
        final ratingVal = m['imdbRating'];
        final rating = ratingVal is num
            ? ratingVal.toDouble()
            : double.tryParse(ratingVal?.toString() ?? '');

        final genres = (m['genres'] as List?)
                ?.map((e) => e.toString())
                .where((e) => e.isNotEmpty)
                .toList() ??
            const <String>[];

        final directors = (m['director'] as List?)
                ?.map((e) => e.toString())
                .where((e) => e.isNotEmpty)
                .toList() ??
            const <String>[];

        final cast = (m['cast'] as List?)
                ?.map((e) => e.toString())
                .where((e) => e.isNotEmpty)
                .toList() ??
            const <String>[];

        final meta = ImdbMetadata(
          imdbId: imdbId,
          title: m['name']?.toString(),
          year: m['year']?.toString(),
          rating: rating,
          genres: genres,
          directors: directors,
          cast: cast,
          synopsis: m['description']?.toString(),
        );

        _detailsCache[imdbId] = meta;
        _saveToPrefs('$_detailsCachePrefix$imdbId', jsonEncode(meta.toJson()));
        return meta;
      }
    } catch (e) {
      AppLogger.warn(
          'MetadataResolver', 'Cinemeta detail lookup failed for $imdbId: $e');
    }

    return null;
  }

  void _saveToPrefs(String key, String value) {
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString(key, value);
    }).catchError((_) {});
  }
}
