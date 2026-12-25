import 'package:fensy/ui/icons/icons.dart';
import 'package:fensy/views/downloads/downloads_view.dart';
import 'package:fensy/views/library/library_view.dart';
import 'package:fensy/views/library/watchlist_view.dart';
import 'package:fensy/views/settings/settings_view.dart';
import 'package:flutter/material.dart';

class LibraryPage extends StatelessWidget {
  const LibraryPage({super.key});

  @override
  Widget build(BuildContext context) => const LibraryView();
}

class DownloadsPage extends StatelessWidget {
  const DownloadsPage({super.key});

  @override
  Widget build(BuildContext context) => const DownloadsView();
}

class FavouritesPage extends StatelessWidget {
  const FavouritesPage({super.key});

  @override
  Widget build(BuildContext context) => const WatchlistView();
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) => const SettingsView();
}

abstract final class NavGlyphs {
  static const home = AppGlyphs.dashboard;
  static const downloads = AppGlyphs.cloudDownload;
  static const favourites = AppGlyphs.heart;
  static const settings = AppGlyphs.tools;
}
