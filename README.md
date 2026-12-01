# Atomic Notes WebApp V0.3

Dedicated Flutter Web workspace for Atomic Notes, maintained by DevBehindYou.

This repository separates browser storage, authentication, UI, lifecycle and release work from the Android optimization repositories. The owner confirmed Flutter Web and Android release **2.03.9+9** on 16 October 2026.

The web-only `atomic_notes_webapp` package imports accepted browser foundations from Android App main `7468460d7e36c4936f03f9fa29084c611975e0e1`. Its sole entry point is an informational preview; notes, sign-in and cloud access remain unavailable. Unmerged prepared-operation codec work will be reviewed here before integration. No browser notes runtime or deployment is accepted merely by creating this repository.

## Related repositories

- Browser-specific backend: `DevBehindYou/Atomic-Notes-WebApp-Server-V0.3`.
- Android App: `DevBehindYou/Atomic-Notes-App-V0.3`.
- Android/shared mutation Server: `DevBehindYou/Atomic-Notes-Server-V0.3`.
- Website and Controller: `DevBehindYou/Atomic-Notes-Community-V0.3`.

See [architecture and acceptance](docs/ARCHITECTURE.md). Local credentials, authentication exports, personal conversation archives and build caches do not belong in this repository.

## Local verification

Use the existing Flutter **3.44.8** SDK and cache. No credentials or environment configuration are required.

```sh
flutter pub get --offline
flutter analyze --no-pub --fatal-infos --fatal-warnings
flutter test --no-pub test/sync_envelope_test.dart test/preview_test.dart
python -m unittest discover -s tool -p 'test_browser_*_proof.py'
flutter test --no-pub --platform chrome test/browser_record_boundary_test.dart test/browser_open_lifecycle_test.dart test/browser_owner_fence_test.dart test/browser_record_preimages_test.dart test/sync_envelope_test.dart test/web/browser_startup_test.dart
flutter build web --release --no-pub
```

Set `CHROME_EXECUTABLE` to an existing Chrome installation when needed. The proof runner scripts are CI-only; local browser tests still exercise real IndexedDB. CI verifies the lockfile and records sanitized provenance. See [import scope and limits](docs/IMPORT_ACCEPTANCE.md), [source manifest](docs/IMPORT_MANIFEST.json), and [import plan](docs/IMPORT_PLAN.md). Building is not deployment approval.
