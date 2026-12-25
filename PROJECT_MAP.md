# Fensy — Project Map

High-level directory mapping for the Fensy streaming client and Control Plane monorepo.

## Top-Level Layout

| Path | Purpose |
|---|---|
| `app/` | Flutter client application (cross-platform Windows & Android). |
| `web/` | Self-hosted Go Control Plane, QUIC presence server, crawler, and embedded Admin Console SPA. |
| `core/concord/` | Vendored Concord (`concord-net/concord`) Rust proxy core (Git submodule). |
| `core/Clash.Meta/` | Legacy Mihomo (Clash Meta) Go core submodule (retained for reference). |
| `tools/` | Build scripts (`build_concord_android.ps1`) and reference declarative plugin templates. |
| `LICENSE` | MIT open-source license. |
| `CONTRIBUTING.md` | Developer setup and contribution guidelines. |
| `AGENTS.md` | Instructions and invariants for AI coding agents working in this repo. |

---

## 1. Flutter Client (`app/`)

- **Entry**: `lib/main.dart` -> `lib/application.dart`.
- **UI System**:
  - `lib/ui/shape.dart`: Superellipse radii tokens (`AppCorner`, `AppRadius`, `AppShape`).
  - `lib/ui/surface.dart`: Surface elevation levels (`page`, `card`, `block`, `inset`).
  - `lib/ui/color.dart`: Seeded M3 color schemes with Apple tone clamps.
  - `lib/ui/typography.dart`: 13-tier iOS dynamic type scale.
  - `lib/ui/icons/`: Vector glyph painter engine (`AppGlyphs`).
  - `shaders/liquid_glass.frag`: High-performance liquid glass GLSL shader.
- **Embedded Proxy (Concord)**:
  - `lib/core/concord/concord_ipc_auth.dart`: `concord-ipc/1` mutual HMAC-SHA256 handshake.
  - `lib/core/concord/concord_transport.dart`: Desktop loopback IPC & Android `libconcord.so` FFI transports.
  - `lib/core/concord/concord_rpc_client.dart`: JSON-RPC 2.0 client with credit-based event streams.
  - `lib/core/mihomo_controller.dart`: Concord supervisor, lifecycle, & secret/staging cleanup.
  - `lib/core/profile_generator.dart`: Hardened Clash YAML config generator with encrypted `.fsv` persistence.
  - `lib/core/network/mihomo_api_client.dart`: Clash REST API & Concord RPC telemetry client.
  - `lib/core/network/proxied_client.dart`: `ProxiedHttpOverrides` & Dio proxy adapter.
- **Universal Player**:
  - `lib/player/player_factory.dart`: `media_kit` factory with `--http-proxy` option.
  - `lib/player/playback_state.dart`: Riverpod playback state notifier.
  - `lib/player/ui/`: Custom HUD controls, mini player dock, and subtitle settings sheet.
- **Declarative YAML Plugins**:
  - `lib/plugins/engine/yaml_source_engine.dart`: Generic plugin executor.
  - `lib/plugins/engine/html_live_scraper.dart`: HTML Live TV channel scraper.
  - `lib/plugins/plugin_manager.dart`: Plugin catalog & runtime store.
  - `lib/plugins/plugin_sync_service.dart`: Background sync queue with cooldown and exponential backoff.
- **Screens**:
  - `lib/views/home/home_shell.dart`: Adaptive shell (desktop sidebar / mobile dock).
  - `lib/views/library/`: Library grid, watchlist, and hero banner.
  - `lib/views/search/search_dialog.dart`: Debounced multi-plugin search.
  - `lib/views/player/watch_view.dart`: Fullscreen/desktop watch view.
  - `lib/views/plugins/plugin_manager_view.dart`: Source manager & YAML importer.
  - `lib/views/settings/`: App settings, watch history, and Concord core manager.
  - `lib/views/logs_view.dart`: Live system log viewer with filters & copy.

---

## 2. Go Control Plane & Admin Console (`web/`)

- **Entry**: `cmd/fensy-server/main.go` (HTTP `:8090` + QUIC `:4244/udp`).
- **API & Middleware (`internal/api/`)**:
  - `server.go`: Routes, security/CSP headers, Fetch Metadata CSRF guard, system health, audit logs, bulk user ops, broadcast push, and SSE live stats.
  - `gzip.go`: Pooled gzip compression middleware (bypasses SSE and pre-compressed DB downloads).
  - `access_handlers.go`: Auto-login rules (`ASN`, `IP/CIDR`, `Country`), GeoIP sync & lookup tester.
  - `config_handlers.go`: Plugin CRUD, Concord profile YAML, Sealed Vault delivery, and Hosted DB upload/rename/delete.
  - `crawler_handlers.go`: Automated catalog crawler settings, trigger & live status.
- **Data & Services**:
  - `internal/store/store.go`: SQLite (WAL) persistence for admins, users, sessions, plugins, access rules, config ledger, hosted DB metadata, and `audit_logs`.
  - `internal/presence/hub.go`: Active QUIC connection registry, pub/sub broadcaster, and 60-minute real telemetry ring buffer.
  - `internal/geoip/service.go`: Offline MaxMind MMDB reader & auto-sync service.
  - `internal/crawler/service.go`: Automated source crawler with IMDb/Cinemeta enrichment and gzipped SQLite publisher.
  - `internal/vault/`: Ed25519/X25519 sealed config & `FSVDB1` database streaming encryption.
- **Embedded Admin Console (`internal/adminui/static/`)**:
  - `theme-init.js`: Zero-FOUC theme boot script (CSP-safe).
  - `index.html`: Semantic HTML5 SPA with 5 views (`Overview`, `Users`, `Access & GeoIP`, `Catalog Engine`, `Audit Log`) and native `<dialog>` modals.
  - `style.css`: System-font `light-dark()` theme, responsive layout, container-query tables, and reduced-motion support.
  - `app.js`: Lazy-loading SPA with smart SSE diffing, real SVG telemetry chart, sortable tables, command palette (`Ctrl+K`), and plugin studio helpers.
- **Deployment (`deploy/`, `Dockerfile`, `docker-compose.yml`, `.env.example`)**:
  - Containerized deployment configured via environment variables (`deploy/deploy.py` accepts CLI flags or env vars).

---

## 3. Core Proxy Subsystem (`core/concord/`)

- Concord Rust Core repository (submodule `https://github.com/concord-net/concord.git`, tag `v0.1.1+3`).
- Desktop binary is built locally into `app/assets/bin/fensyCore.exe` (gitignored).
- Android native libraries are built with `tools/build_concord_android.ps1` into `app/android/app/src/main/jniLibs/<abi>/libconcord.so` (gitignored).
