# Fensy

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Fensy** is a cross-platform high-performance streaming client built with **Flutter**, featuring the **SiX visual design system**, an embedded **Concord (`concord-net/concord`)** Rust proxy core, an embedded **media_kit (libmpv)** player, a **declarative YAML plugin engine**, and a **self-hosted Go Control Plane**.

---

## Architecture Overview

```
Flutter Client (Windows & Android)
  ├── UI Layer (SiX Design Tokens, Superellipse Shapes, Liquid Glass)
  ├── media_kit Player (libmpv universal codec engine, hwdec: auto)
  ├── Plugin Engine (YamlSourceEngine, JSONPath, HTML Live TV Scraper, BDIX Rewriter)
  ├── Background Sync Queue (instant warm startup, cooldown, atomic hot-swap)
  └── Proxied Network Layer (HttpOverrides.global + Dio Adapter)
        ↓ (authenticated loopback mixed port)
  Embedded Concord Core (Rust — desktop IPC / Android libconcord.so FFI)
        ↓ (Direct or Tunneled)
  Target Media Servers & BDIX Endpoints

Self-Hosted Control Plane (web/ — Go 1.24+)
  ├── HTTP Admin Console & REST/SSE API (:8090) — embedded SPA, strict CSP, gzip
  ├── QUIC Live Presence & Push Sync Server (:4244/udp)
  ├── Sealed Config Vault (Ed25519 + X25519 + hash-chained config ledger)
  ├── GeoIP / ASN Access Engine (offline MaxMind MMDB auto-sync)
  ├── Automated Catalog Crawler (IMDb & Cinemeta enrichment, SQLite + gzip)
  └── Persistent Audit Log, Bulk User Ops, Real-Time 60m Telemetry
```

---

## Key Features

### Flutter Client (`app/`)
- **SiX Visual Design Language**: Continuous superellipse corners (`AppShape` / `AppRadius`), 4-tier dark surface stepping (`SurfaceLevel`), HCT dynamic colors, iOS Dynamic Type scale, and GLSL Liquid Glass shaders (`shaders/liquid_glass.frag`).
- **Invisible Embedded Proxy (Concord Core)**: Driven via mutual HMAC-SHA256 authenticated loopback IPC (`concord-ipc/1`) on desktop (`fensyCore.exe`) and in-process `dart:ffi` (`libconcord.so`) on Android.
- **Universal Direct Playback**: Embedded `media_kit` / `libmpv` supporting `.mp4`, `.mkv`, `.m3u8`, `.ts`, `.avi`, and `.webm` with hardware decoding and custom gesture HUD.
- **Declarative YAML Plugins**: Zero hardcoded media sources. Supports REST-JSON catalogs, HTML Live TV scrapers, JSONPath extraction, BDIX IP rewriting, and hosted SQLite catalog DBs.
- **Background Plugin Sync**: Instant warm startup with 30-minute bundle cooldown, prioritized serial background queue, playback/network awareness, and exponential backoff.

### Self-Hosted Go Control Plane (`web/`)
- **Redesigned Admin Console**: Clean light/dark (`light-dark()`) responsive dashboard with zero external font dependencies, native `<dialog>` modals, sortable tables, `Ctrl+K` command palette, and mobile navigation drawer.
- **Live Presence & Real Telemetry**: Real server-recorded 60-minute SVG telemetry chart, SSE push updates, active QUIC session viewer with instant kick, and system health diagnostics (uptime, memory, goroutines, Vault fingerprint, ledger height).
- **User Management**: Filter tabs (`All`, `Online`, `Auto`, `Disabled`, `Expiring`), multi-select bulk actions (`Enable`, `Disable`, `Revoke`, `Delete`), Device Sessions Inspector, CSV export, password generator, and expiry presets.
- **Access Rules & Offline GeoIP**: Inline rule creation & editing (`ASN`, `IP/CIDR`, `Country`), live IP rule tester, and automatic offline MMDB database syncing.
- **Catalog Engine**: Plugin studio (templates for Movie JSON & Live TV HTML, `.yaml` import, 1-click Hosted DB linking), Hosted Database manager (upload with progress, rename/edit with automatic YAML reference rewriting), Automated Crawler with live stage pipeline & logs, and Concord Routing Core YAML editor with `Push Sync` broadcast.
- **Security & Performance**: Strict `Content-Security-Policy` (`script-src 'self'`), Fetch Metadata cross-site CSRF protection, dynamic `Secure` cookies behind HTTPS proxies, `Clear-Site-Data` on logout, pooled gzip compression middleware, and persistent SQLite `audit_logs`.

---

## Quick Start

### 1. Flutter Client (`app/`)
**Prerequisites:** Flutter 3.47+ (Dart 3.13+), Visual Studio 2022 C++ workload (Windows), Android SDK 34+ & JDK 17 (Android).

```bash
cd app
flutter pub get
flutter analyze
flutter test

# Windows release build
# (Tip: on Windows, build from a path without '&', e.g. via a directory junction)
flutter build windows --release

# Android release APK
flutter build apk --release
```

To rebuild the native Android Concord library:
```powershell
.\tools\build_concord_android.ps1
```

### 2. Self-Hosted Go Control Plane (`web/`)
**Prerequisites:** Go 1.24+ or Docker & Docker Compose.

Run tests:
```bash
cd web
go test -v ./...
```

Deploy with Docker Compose:
```bash
cd web
cp .env.example .env
# Edit .env with your FENSY_ADMIN_PASS, FENSY_PUBLIC_BASE_URL, and FENSY_QUIC_PUBLIC_ADDR
docker compose up -d --build
```

Verify health:
```bash
curl http://localhost:8090/health
```

Cross-compile & deploy to a Linux VPS via SSH/SFTP:
```powershell
cd web
.\scripts\build_all.ps1
python deploy/deploy.py --host your-server-ip --user root --password your-password
```

---

## Contributing & License

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines and local development tips.

Released under the [MIT License](LICENSE).
