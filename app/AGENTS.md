# AGENTS.md — Fensy Flutter Client

Guidance for AI coding agents working inside `app/`.

## Architecture

- **State Management**: `flutter_riverpod: ^2.6.1`
- **Networking**: `dio: ^5.8.0+1` with `IOHttpClientAdapter` targeting `127.0.0.1:7890`.
- **Playback**: `media_kit: ^1.1.11` + `media_kit_video: ^1.2.5` with `--http-proxy=http://127.0.0.1:7890`.
- **UI Design System**: Ported from SiX (`lib/ui/`):
  - `shape.dart`: `AppShape.md`, `AppCorner.alert`, `AppRadius.full`, pill buttons.
  - `surface.dart`: `SurfaceLevel.page`, `card`, `block`, `inset`.
  - `color.dart`: `seededColorScheme`, `ColorStyle.vivid`, `toPureBlack()`.
  - `typography.dart`: `AppTextStyle.display` through `caption2`.
  - `icons/`: `AppGlyphs`, `GlyphPainter`.
  - `shaders/liquid_glass.frag`: Runtime liquid glass shader.

## Directory Structure

```
lib/
├── application.dart              # Root MaterialApp, M3 theming & font configuration
├── main.dart                     # Bootstrap: MediaKit, proxy overrides, mihomo startup
├── common/
│   └── app_logger.dart           # Unified ring-buffer logging system (AppLogger)
├── core/
│   ├── desktop/
│   │   └── binary_extractor.dart # Runtime unpacker for assets/bin/mihomo.exe
│   ├── network/
│   │   └── proxied_client.dart   # ProxiedHttpOverrides & createProxiedDio()
│   ├── mihomo_controller.dart    # Process supervisor, REST /version poller, restart()
│   └── profile_generator.dart    # Clash YAML generator with SharedPreferences persistence
├── player/
│   ├── player_factory.dart       # media_kit factory with proxy & hwdec options
│   ├── playback_state.dart       # Riverpod notifier for playback state & scrubbing
│   └── ui/
│       └── player_controls.dart  # HUD overlay with superellipse controls & auto-fade
├── plugins/
│   ├── engine/
│   │   ├── bdix_rewriter.dart    # Domain-to-BDIX direct IP rewriter
│   │   ├── json_path_evaluator.dart # JSONPath dot-notation extractor & template interpolator
│   │   └── yaml_source_engine.dart  # Runtime runner for declarative YAML plugins
│   ├── models/
│   │   ├── category_item.dart
│   │   ├── media_item.dart
│   │   ├── playable_source.dart
│   │   └── source_manifest.dart
│   └── plugin_manager.dart       # Registry for bundled & user-imported YAML plugins
├── ui/                           # 88 design tokens & components ported from SiX
├── views/
│   ├── details/
│   │   └── media_details_sheet.dart # Draggable sheet with synopsis & episode selector
│   ├── home/
│   │   └── home_shell.dart          # Responsive shell (Desktop rail / Mobile floating dock)
│   ├── library/
│   │   └── library_view.dart        # Category tabs & media card grid
│   ├── logs/
│   │   └── logs_view.dart           # Real-time system log viewer & clipboard export
│   ├── player/
│   │   └── player_view.dart         # Video player texture view
│   ├── plugins/
│   │   └── plugin_manager_view.dart # Source manager & YAML import dialog
│   ├── search/
│   │   └── search_view.dart         # Debounced live search
│   └── settings/
│       ├── proxy_config_editor.dart # Full Clash YAML editor with live apply
│       └── settings_view.dart       # Accent color palette, OLED pure black, Mihomo status
└── widgets/
    └── media_card.dart              # Superellipse 2:3 aspect ratio poster card
```

## Testing Protocol

Always run all test suites before reporting completion:

```bash
flutter analyze
flutter test
```
