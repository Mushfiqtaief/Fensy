import 'package:fensy/catalog/media_filter.dart';

enum MediaType {
  movie,
  series,
  live,
  other,
}

class MediaSourceRef {
  final String pluginId;
  final String id;
  final String title;
  final String? quality;
  final double? rating;
  final String? posterUrl;
  final String? streamUrl;
  final String? audioLanguage;

  const MediaSourceRef({
    required this.pluginId,
    required this.id,
    required this.title,
    this.quality,
    this.rating,
    this.posterUrl,
    this.streamUrl,
    this.audioLanguage,
  });

  Map<String, dynamic> toJson() {
    return {
      'pluginId': pluginId,
      'id': id,
      'title': title,
      if (quality != null) 'quality': quality,
      if (rating != null) 'rating': rating,
      if (posterUrl != null) 'posterUrl': posterUrl,
      if (streamUrl != null) 'streamUrl': streamUrl,
      if (audioLanguage != null) 'audioLanguage': audioLanguage,
    };
  }

  factory MediaSourceRef.fromJson(Map<String, dynamic> json) {
    return MediaSourceRef(
      pluginId: json['pluginId']?.toString() ?? '',
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      quality: json['quality']?.toString(),
      rating: (json['rating'] as num?)?.toDouble(),
      posterUrl: json['posterUrl']?.toString(),
      streamUrl: json['streamUrl']?.toString(),
      audioLanguage: json['audioLanguage']?.toString(),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MediaSourceRef &&
          other.pluginId == pluginId &&
          other.id == id;

  @override
  int get hashCode => Object.hash(pluginId, id);
}

class MediaItem {
  final String id;
  final String title;
  final MediaType type;
  final String? posterUrl;
  final String? bannerUrl;
  final String? year;
  final String? quality;
  final String? duration;
  final String? synopsis;
  final double? rating;
  final String? genres;
  final String? pluginId;
  final String? imdbId;
  final int? tmdbId;
  final List<String> directors;
  final List<String> cast;
  final List<MediaSourceRef> alternateSources;

  const MediaItem({
    required this.id,
    required this.title,
    required this.type,
    this.posterUrl,
    this.bannerUrl,
    this.year,
    this.quality,
    this.duration,
    this.synopsis,
    this.rating,
    this.genres,
    this.pluginId,
    this.imdbId,
    this.tmdbId,
    this.directors = const [],
    this.cast = const [],
    this.alternateSources = const [],
  });

  MediaItem copyWith({
    String? id,
    String? title,
    MediaType? type,
    String? posterUrl,
    String? bannerUrl,
    String? year,
    String? quality,
    String? duration,
    String? synopsis,
    double? rating,
    String? genres,
    String? pluginId,
    String? imdbId,
    int? tmdbId,
    List<String>? directors,
    List<String>? cast,
    List<MediaSourceRef>? alternateSources,
  }) {
    return MediaItem(
      id: id ?? this.id,
      title: title ?? this.title,
      type: type ?? this.type,
      posterUrl: posterUrl ?? this.posterUrl,
      bannerUrl: bannerUrl ?? this.bannerUrl,
      year: year ?? this.year,
      quality: quality ?? this.quality,
      duration: duration ?? this.duration,
      synopsis: synopsis ?? this.synopsis,
      rating: rating ?? this.rating,
      genres: genres ?? this.genres,
      pluginId: pluginId ?? this.pluginId,
      imdbId: imdbId ?? this.imdbId,
      tmdbId: tmdbId ?? this.tmdbId,
      directors: directors ?? this.directors,
      cast: cast ?? this.cast,
      alternateSources: alternateSources ?? this.alternateSources,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'title': title,
      'type': type.name,
      'posterUrl': posterUrl,
      'bannerUrl': bannerUrl,
      'year': year,
      'quality': quality,
      'duration': duration,
      'synopsis': synopsis,
      'rating': rating,
      'genres': genres,
      'pluginId': pluginId,
      if (imdbId != null) 'imdbId': imdbId,
      if (tmdbId != null) 'tmdbId': tmdbId,
      if (directors.isNotEmpty) 'directors': directors,
      if (cast.isNotEmpty) 'cast': cast,
      if (alternateSources.isNotEmpty)
        'alternateSources': alternateSources.map((s) => s.toJson()).toList(),
    };
  }

  factory MediaItem.fromJson(Map<String, dynamic> json) {
    return MediaItem(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      type: parseType(json['type']?.toString()),
      posterUrl: json['posterUrl']?.toString(),
      bannerUrl: json['bannerUrl']?.toString(),
      year: json['year']?.toString(),
      quality: json['quality']?.toString(),
      duration: json['duration']?.toString(),
      synopsis: json['synopsis']?.toString(),
      rating: (json['rating'] as num?)?.toDouble(),
      genres: json['genres']?.toString(),
      pluginId: json['pluginId']?.toString(),
      imdbId: json['imdbId']?.toString(),
      tmdbId: (json['tmdbId'] as num?)?.toInt(),
      directors: (json['directors'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .where((s) => s.isNotEmpty)
              .toList() ??
          const [],
      cast: (json['cast'] as List<dynamic>?)
              ?.map((e) => e.toString())
              .where((s) => s.isNotEmpty)
              .toList() ??
          const [],
      alternateSources: (json['alternateSources'] as List<dynamic>?)
              ?.map((e) => MediaSourceRef.fromJson(e as Map<String, dynamic>))
              .toList() ??
          const [],
    );
  }

  static MediaType parseType(String? raw, {String? title, String? synopsis}) {
    if (raw == null) return MediaType.other;
    final lower = raw.trim().toLowerCase();
    if (lower.contains('singlevideo') || lower.contains('movie')) {
      return title != null && MediaFilter.isNonVideoMedia(title, synopsis)
          ? MediaType.other
          : MediaType.movie;
    }
    if (lower.contains('series') || lower.contains('tv')) {
      return title != null && MediaFilter.isNonVideoMedia(title, synopsis)
          ? MediaType.other
          : MediaType.series;
    }
    if (lower.contains('live') || lower.contains('iptv')) {
      return title != null && MediaFilter.isNonVideoMedia(title, synopsis)
          ? MediaType.other
          : MediaType.live;
    }
    return MediaType.other;
  }
}
