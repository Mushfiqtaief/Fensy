class PlayableEpisode {
  final String title;
  final String link;
  final int? seasonNum;
  final int? episodeNum;

  const PlayableEpisode({
    required this.title,
    required this.link,
    this.seasonNum,
    this.episodeNum,
  });
}

class PlayableSeason {
  final String seasonName;
  final List<PlayableEpisode> episodes;

  const PlayableSeason({
    required this.seasonName,
    required this.episodes,
  });
}

class PlayableSource {
  final String title;
  final bool isMovie;
  final String? directUrl;
  final List<PlayableSeason> seasons;
  final Map<String, String> headers;

  const PlayableSource({
    required this.title,
    required this.isMovie,
    this.directUrl,
    this.seasons = const [],
    this.headers = const {},
  });
}
