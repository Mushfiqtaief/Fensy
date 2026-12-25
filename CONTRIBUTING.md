# Contributing to Fensy

Thank you for contributing to Fensy. The project combines a Flutter streaming client, an embedded Concord proxy core, declarative YAML plugins, and a self-hosted Go Control Plane.

## Development Setup

### Prerequisites
- **Flutter** `3.47+` (Dart `3.13+`)
- **Go** `1.24+` (for the Control Plane backend & QUIC presence helper)
- **Rust** toolchain (only required when rebuilding `core/concord` or `core/fensy_engine`)
- **Python 3** with `paramiko` (optional, for automated VPS deployment)

### Flutter Client (`app/`)
```bash
cd app
flutter pub get
flutter analyze
flutter test
```

> **Windows tip:** If your workspace path contains `&`, create a temporary directory junction (for example `C:\Temp\fensy_build`) before invoking `flutter build windows --release` or Gradle APK builds.

### Go Control Plane (`web/`)
```bash
cd web
go test -v ./...
```

Run locally for development:
```bash
export FENSY_HTTP_ADDR=127.0.0.1:8090
export FENSY_QUIC_ADDR=127.0.0.1:4244
export FENSY_DATA_DIR=./data
export FENSY_ADMIN_USER=admin
export FENSY_ADMIN_PASS=dev-password
go run ./cmd/fensy-server
```

## Coding Guidelines
- **Client UI**: Follow existing superellipse shape tokens (`AppShape`, `AppRadius`) and surface hierarchy (`SurfaceLevel`). Keep views noise-free.
- **Plugins**: Never hardcode content sources in Dart. Define sources as declarative YAML manifests.
- **Control Plane Web UI**: Zero inline `<script>` or event handlers (strict `script-src 'self'` CSP). Use native `<dialog>` overlays and `light-dark()` color tokens.
- **Security**: Never commit `.env` files, private keys, server credentials, or compiled release artifacts (`*.apk`, `*.exe`, `*.so`, `*.db.gz`).

## Pull Requests
1. Keep changes focused and logically grouped.
2. Ensure `flutter analyze` and `flutter test` (for app changes) or `go test ./...` (for backend changes) pass.
3. Update documentation if adding configuration options or new endpoints.
