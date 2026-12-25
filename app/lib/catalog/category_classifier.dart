import 'package:fensy/plugins/models/category_item.dart';

/// Top-level universal, content-based categories generated automatically
/// across all installed plugins without relying on any plugin's raw taxonomy.
enum UniversalCategory {
  forYou('feed_for_you', 'Feed', 'sparkles'),
  trending('cat_trending', 'Top Rated', 'fire'),
  newReleases('cat_recent', 'New Releases', 'clock'),
  movies('cat_movies', 'Movies', 'film'),
  tvShows('cat_series', 'TV Shows', 'tv'),
  anime('cat_anime', 'Anime & Animation', 'sparkles'),
  action('cat_action', 'Action & Sci-Fi', 'bolt'),
  drama('cat_drama', 'Drama & Romance', 'heart'),
  thriller('cat_thriller', 'Crime & Thriller', 'eye'),
  comedy('cat_comedy', 'Comedy', 'face_smile'),
  horror('cat_horror', 'Horror', 'moon'),
  indian('cat_indian', 'Bollywood & Indian', 'globe');

  final String id;
  final String label;
  final String iconName;

  const UniversalCategory(this.id, this.label, this.iconName);

  static UniversalCategory? fromId(String id) {
    for (final cat in values) {
      if (cat.id == id) return cat;
    }
    return null;
  }

  static List<CategoryItem> get categoryItems => values
      .map((c) => CategoryItem(
            id: c.id,
            name: c.label,
          ))
      .toList();
}
