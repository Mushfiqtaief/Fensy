import 'dart:async';
import 'package:fensy/ui/color.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const defaultPrimaryColorInt = 0xFF007AFF;
const defaultPrimaryColor = Color(defaultPrimaryColorInt);
const defaultPrimaryColors = [
  0xFF007AFF, // Blue
  0xFFCB30E0, // Purple
  0xFFFF2D55, // Pink
  0xFFFF383C, // Red
  0xFFFF8D28, // Orange
  0xFFFFCC00, // Yellow
  0xFF34C759, // Green
  0xFF8E8E93, // Gray
];

class ThemeSettingsState {
  const ThemeSettingsState({
    this.primaryColor = defaultPrimaryColor,
    this.primaryColors = defaultPrimaryColors,
    this.themeMode = ThemeMode.dark,
    this.colorStyle = ColorStyle.vivid,
    this.pureBlack = false,
  });

  final Color primaryColor;
  final List<int> primaryColors;
  final ThemeMode themeMode;
  final ColorStyle colorStyle;
  final bool pureBlack;

  ThemeSettingsState copyWith({
    Color? primaryColor,
    List<int>? primaryColors,
    ThemeMode? themeMode,
    ColorStyle? colorStyle,
    bool? pureBlack,
  }) {
    return ThemeSettingsState(
      primaryColor: primaryColor ?? this.primaryColor,
      primaryColors: primaryColors ?? this.primaryColors,
      themeMode: themeMode ?? this.themeMode,
      colorStyle: colorStyle ?? this.colorStyle,
      pureBlack: pureBlack ?? this.pureBlack,
    );
  }
}

class ThemeSettingsNotifier extends StateNotifier<ThemeSettingsState> {
  ThemeSettingsNotifier() : super(const ThemeSettingsState()) {
    _initFuture = _loadFromPrefs();
  }

  Future<void>? _initFuture;
  bool _hasUpdated = false;

  static const _keyPrimaryColor = 'theme_primary_color';
  static const _keyPrimaryColors = 'theme_primary_colors';
  static const _keyThemeMode = 'theme_mode';
  static const _keyColorStyle = 'theme_color_style';
  static const _keyPureBlack = 'theme_pure_black';

  Future<void> _loadFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_hasUpdated) return;

      final colorInt = prefs.getInt(_keyPrimaryColor);
      final colorListStr = prefs.getStringList(_keyPrimaryColors);
      final modeStr = prefs.getString(_keyThemeMode);
      final styleStr = prefs.getString(_keyColorStyle);
      final pureBlack = prefs.getBool(_keyPureBlack) ?? false;

      final primaryColor =
          colorInt != null ? Color(colorInt) : defaultPrimaryColor;
      final primaryColors = colorListStr != null
          ? colorListStr
              .map((e) => int.tryParse(e) ?? defaultPrimaryColorInt)
              .toList()
          : defaultPrimaryColors;
      final themeMode = switch (modeStr) {
        'light' => ThemeMode.light,
        'system' => ThemeMode.system,
        _ => ThemeMode.dark,
      };
      final colorStyle = ColorStyle.values.firstWhere(
        (s) => s.name == styleStr,
        orElse: () => ColorStyle.vivid,
      );

      if (!_hasUpdated) {
        state = ThemeSettingsState(
          primaryColor: primaryColor,
          primaryColors: primaryColors,
          themeMode: themeMode,
          colorStyle: colorStyle,
          pureBlack: pureBlack,
        );
      }
    } catch (_) {}
  }

  Future<void> update(ThemeSettingsState Function(ThemeSettingsState) fn) async {
    _hasUpdated = true;
    if (_initFuture != null) {
      await _initFuture;
    }
    state = fn(state);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_keyPrimaryColor, state.primaryColor.toARGB32());
      await prefs.setStringList(
        _keyPrimaryColors,
        state.primaryColors.map((e) => e.toString()).toList(),
      );
      await prefs.setString(_keyThemeMode, state.themeMode.name);
      await prefs.setString(_keyColorStyle, state.colorStyle.name);
      await prefs.setBool(_keyPureBlack, state.pureBlack);
    } catch (_) {}
  }

  Future<void> setPrimaryColor(Color color) =>
      update((s) => s.copyWith(primaryColor: color));
  Future<void> setThemeMode(ThemeMode mode) =>
      update((s) => s.copyWith(themeMode: mode));
  Future<void> setColorStyle(ColorStyle style) =>
      update((s) => s.copyWith(colorStyle: style));
  Future<void> setPureBlack(bool pureBlack) =>
      update((s) => s.copyWith(pureBlack: pureBlack));
}

final themeSettingsProvider =
    StateNotifierProvider<ThemeSettingsNotifier, ThemeSettingsState>((ref) {
  return ThemeSettingsNotifier();
});

final seedColorProvider = Provider<Color>((ref) {
  return ref.watch(themeSettingsProvider.select((s) => s.primaryColor));
});

final pureBlackProvider = Provider<bool>((ref) {
  return ref.watch(themeSettingsProvider.select((s) => s.pureBlack));
});

final themeModeProvider = Provider<ThemeMode>((ref) {
  return ref.watch(themeSettingsProvider.select((s) => s.themeMode));
});

final colorStyleProvider = Provider<ColorStyle>((ref) {
  return ref.watch(themeSettingsProvider.select((s) => s.colorStyle));
});

final genColorSchemeProvider =
    Provider.family<ColorScheme, Brightness>((ref, brightness) {
  final settings = ref.watch(themeSettingsProvider);
  return seededColorScheme(
    seedColor: settings.primaryColor,
    brightness: brightness,
    style: settings.colorStyle,
  ).toPureBlack(settings.pureBlack);
});

ColorScheme generateCustomScheme({
  required Brightness brightness,
  required Color seedColor,
  required ColorStyle style,
  required bool pureBlack,
}) {
  return seededColorScheme(
    seedColor: seedColor,
    brightness: brightness,
    style: style,
  ).toPureBlack(pureBlack);
}
