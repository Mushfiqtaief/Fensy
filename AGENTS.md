# AGENTS.md — Fensy Monorepo

This file is the entry point for AI coding agents working in the Fensy repository.

## Start Here

Fensy is a cross-platform high-performance streaming client built with Flutter, embedding a local **Concord (`concord-net/concord`)** Rust proxy core, an embedded **media_kit (libmpv)** player, and an extensible **declarative YAML plugin engine** with the **SiX visual design system**.

Read these docs before exploring or making changes:

- [`PROJECT_MAP.md`](PROJECT_MAP.md): Complete repository directory map, modules, and file index.
- [`README.md`](README.md): High-level feature guide, architecture diagram, and plugin documentation.
- `app/lib/ui/`: Design tokens (continuous superellipses, 4-tier dark mode surfaces, HCT color schemes, iOS Dynamic Type, and GLSL liquid glass shaders).

## Subsystems

1. **Flutter App (`app/`)**:
   - `lib/main.dart` -> `lib/application.dart` -> `lib/views/home/home_shell.dart`.
   - **UI System (`lib/ui/`)**: Continuous superellipses via `AppCorner`, `AppRadius`, `AppShape` (`RoundedSuperellipseBorder`). Surface hierarchy via `SurfaceLevel` (page, card, block, inset). HCT dynamic colors via `seededColorScheme`. iOS Dynamic Type scale via `AppTextStyle`. Vector glyph engine (`AppGlyphs`, `GlyphPainter`). GLSL liquid glass shader (`shaders/liquid_glass.frag`).
   - **Core & Proxy (`lib/core/`)**: Embedded **Concord** supervisor (`MihomoController`), IPC/FFI transports & JSON-RPC 2.0 client (`lib/core/concord/`), profile generator (`ProfileGenerator`), and global traffic redirector (`ProxiedHttpOverrides` and Dio proxy adapter targeting the authenticated loopback mixed port).
   - **Player (`lib/player/`)**: `media_kit` factory configuring `http-proxy=http://127.0.0.1:<port>`, hardware decoding (`hwdec: auto`), Riverpod state notifier (`PlaybackNotifier`), and custom SiX-styled video HUD (`PlayerControlsOverlay`).
   - **Plugin Engine (`lib/plugins/`)**: `YamlSourceEngine` (JSONPath evaluator, BDIX IP rewriter, catalog/search/resolve pipeline).
   - **Logging System (`lib/common/app_logger.dart`, `lib/views/logs/logs_view.dart`)**: Ring buffer storing up to 1000 events, tagged logs (`FenzyCoreService`, `Library`, `Search`, `Player`), real-time stream, copy/clear/filter UI.

2. **Proxy Core (`core/concord/`)**:
   - Git submodule tracking `https://github.com/concord-net/concord.git` (tag `v0.1.1+3`).
   - Branded desktop executable lives in `app/assets/bin/fensyCore.exe` (driven over `concord-ipc/1` loopback IPC JSON-RPC 2.0).
   - Android native libraries live in `app/android/app/src/main/jniLibs/<abi>/libconcord.so` (built with `tools/build_concord_android.ps1` and driven in-process via `dart:ffi` JSON-RPC 2.0).
   - Legacy `core/Clash.Meta/` submodule is retained only for reference.

3. **Release Artifacts (`release/`)**:
   - `Fensy-1.0.0-windows-x64.zip`: Portable Windows release bundle.
   - `Fensy-1.0.0-android-universal.apk`: Universal Android release APK.
   - `SHA256SUMS.txt`: SHA256 checksums manifest.

## Critical Invariants

1. **Superellipse Corners Only**: Every corner in the application MUST use `AppShape` / `AppRadius` tokens from `lib/ui/shape.dart`. Never use `RoundedRectangleBorder`, `StadiumBorder`, or raw `BorderRadius.circular` directly.
2. **Surface Fill Levels**: Surfaces step in lightness via `SurfaceLevel.page`, `card`, `block`, and `inset` mapped to M3 containers. Never use decorative borders for elevation.
3. **Transparent Proxying**: Every byte of app network traffic (metadata, posters, video streams) routes through local mihomo proxy port `127.0.0.1:7890` via `HttpOverrides.global`, Dio proxy adapter, and libmpv `http-proxy` property.
4. **Declarative Plugins**: Never hardcode media sources in the app. Content sources are defined as declarative YAML plugins under `assets/plugins/` or imported by users at runtime.

## Common Development Commands

Run from `D:\3.APP&WEBSITE\Fensy\app`:

```bash
# Get dependencies
flutter pub get

# Run static analysis (must remain clean, 0 issues)
flutter analyze

# Run full test suite
flutter test

# Run specific integration tests
flutter test test/plugins/circleftp_test.dart
flutter test test/core/mihomo_controller_test.dart

# Build Release Artifacts (Note: On Windows, run in path without '&' e.g. via temp copy)
flutter build windows --release
flutter build apk --release
```
