import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum AppContentMode {
  movie('MOVIE', 'Movies & Series', 'MOVIE'),
  liveTv('LIVETV', 'Live TV', 'LIVETV');

  const AppContentMode(this.wireValue, this.label, this.shortLabel);

  final String wireValue;
  final String label;
  final String shortLabel;

  static AppContentMode fromWire(String? raw) {
    final norm = (raw ?? '').trim().toUpperCase().replaceAll('_', '');
    if (norm == 'LIVETV' || norm == 'LIVE') {
      return AppContentMode.liveTv;
    }
    return AppContentMode.movie;
  }
}

extension AppContentModeX on AppContentMode {
  static AppContentMode fromWire(String? raw) =>
      AppContentMode.fromWire(raw);
}

class AppModeNotifier extends StateNotifier<AppContentMode> {
  AppModeNotifier() : super(AppContentMode.movie);

  static const String prefKey = 'fensy_app_content_mode';
  bool _loaded = false;

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(prefKey);
      final parsed = AppContentModeX.fromWire(saved);
      if (mounted && state != parsed) {
        state = parsed;
      }
    } catch (_) {}
  }

  Future<void> setMode(AppContentMode mode) async {
    _loaded = true;
    if (state != mode) {
      state = mode;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefKey, mode.wireValue);
    } catch (_) {}
  }
}

final appModeProvider =
    StateNotifierProvider<AppModeNotifier, AppContentMode>((ref) {
  return AppModeNotifier();
});
