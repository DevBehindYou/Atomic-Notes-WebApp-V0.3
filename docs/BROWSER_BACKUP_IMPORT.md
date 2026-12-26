# Browser Backup, Export, Validation, and Restore (C34)

Status: **Implemented in isolated `lib/recovery/` modules** on `antigravity/c34-browser-backup` (rebased/merged over C33 WebApp `main` `9a3cf0220bcb70ccdbbe1d2a34667a51c7cec147`). Not wired to UI startup or `lib/platform/browser_workspace_web.dart` yet. Wired into `.github/workflows/browser-foundations.yml` alongside the C33 multi-tab and reload proofs.

## Scope and files

- `lib/recovery/archive_manifest.dart` — pure-Dart `PortableNote`, `ArchiveVault`, `ArchiveEntry`, `ArchiveManifest`, `ArchivedNote`, `ArchiveNoteCodec`, `parseArchiveUtcTimestamp`.
- `lib/recovery/export_writer.dart` — pure-Dart `ArchiveContainer`, `ArchiveKey`, `ArchiveSource`, `ExportTarget`, `MemoryExportTarget`, `ExportCancel`, `ExportWriter`, `ArchiveByteSource`, `ArchiveReader`, `archiveBytesSha256`.
- `lib/recovery/import_validator.dart` — pure-Dart `LocalNotesView`, `ImportIssue`, `ImportPreview`, `ArchiveNoteContentValidator`, `ImportValidator`, `archiveDigest`.
- `lib/recovery/restore_coordinator.dart` — pure-Dart `ConflictChoice`, `RestorePhase`, `RestoreMarker`, `RestoreStore`, `RestoreRefused`, `RestoreCancelled`, `RestoreResult`, `RestoreCoordinator`.
- `lib/recovery/browser_backup_adapter.dart` — browser-only `BrowserRestoreStageStore` (isolated IndexedDB `atomic.restore-stage.v1.<base64url(sha256(owner))>`), `ProfileLocalNotesView`, `BrowserBackupAdapter`.
- `test/fixtures/recovery/` — public synthetic cross-platform fixtures generated independently from the App C11–C12 specification (`mobile_archive_vectors.dart`, `mobile_plain_entry.json`, `mobile_plain_manifest.json`).
- `test/recovery/` — VM tests (`archive_manifest_test.dart`, `export_writer_test.dart`, `import_validator_test.dart`, `restore_coordinator_test.dart`) and real Chromium IndexedDB tests (`browser_backup_adapter_test.dart`).
- `tool/browser_backup_probe.dart`, `tool/run_browser_backup_proof.py`, `tool/test_browser_backup_proof.py` — disposable headless Chromium end-to-end proof plus unit tests for the independent Python App C11–C12 verifier.

Zero changes to `lib/database/*`, `lib/api/*`, `lib/platform/*`, `lib/main.dart`, `lib/theme/*`, `pubspec.yaml`, or `pubspec.lock`. `.github/workflows/browser-foundations.yml` runs both C33 and C34 proofs.

## Wire-format parity with App C11–C14 (`48b371c73cf315278e978063df3a581f32e1925d`)

- **Container (`ATNA`)**: magic `[0x41, 0x54, 0x4e, 0x41]`, container version `1`, `modePlain = 0`, `modePassword = 1`.
- **Password mode (`mode = 1`)**: `kdf = 1` (Argon2id), big-endian `memory u32 = 65536` (KiB), `iterations u32 = 3`, `parallelism u8 = 1`, `salt` (16 bytes). Any other KDF profile is refused (`unsupported_kdf`) before key derivation starts.
- **Frame authentication**: AES-256-GCM (12-byte nonce, 16-byte MAC) with AAD `SHA-256(header) || uint32be(frameIndex) || uint8(trailerFlag)`.
- **Manifest**: `format: "atomic-notes-archive"`, `version: 1`, `requires: []`, closed objects (except open `ext`), `entries` at derived `notes/<uuid>.json`, duplicate IDs rejected case-insensitively, limits `4 MiB` manifest / `5000` entries / `1 MiB` entry / `256 MiB` total.
- **Entry JSON (`ArchiveNoteCodec`)**: exact key order `id, kind, title, body, items[{t,d}], pinned, important, deleted, createdAt, updatedAt[, encV: 1, payload]`. Verified against App's pinned golden entry JSON byte-for-byte. No device sync state (`dirty`, `serverVersion`, `syncedSig`, `remoteProtected`, `writeRetry`) or account identifiers are written.
- **Trailer**: final frame must be strictly `{"entries": N}`; trailing bytes are rejected (`malformed`).
- **Timestamps**: `parseArchiveUtcTimestamp` keeps canonical UTC ISO-8601 strings (`YYYY-MM-DDTHH:MM:SS.mmmZ` or `YYYY-MM-DDTHH:MM:SS.mmmuuuZ`) without routing microseconds through JavaScript `Date`, so microsecond precision survives `dart2js` and IndexedDB reload.
- **Content signature**: `PortableNote.contentSig` matches Web `ProfileNote.contentSig` (`BrowserPush._contentSig`, SHA-256 base64url).

## Failure atomicity and `ProfileStore` constraints

- **Locked preview privacy**: `ImportPreview.locked()` exposes no counts, IDs, issues, or digest and performs zero reads against `LocalNotesView`.
- **Digest binding**: `RestoreCoordinator` binds restore to the reviewed `archiveDigest` (`SHA-256(headerDigest || manifestBytes)`) on both preflight inspection and staging read.
- **Owner fencing**: `BrowserBackupAdapter` and `BrowserRestoreStageStore` require `expectedOwner == store.context.owner`. The staging IndexedDB database (`atomic.restore-stage.v1.<sha256(owner)>`) is isolated from `atomic.profile.v1.<sha256(owner)>` and fenced with `BrowserOwnerFence` at epoch 1 so same-owner `resume()` survives a profile epoch bump while cross-owner access is refused.
- **Pending outbox refusal**: `restore()` and `put()` refuse while `before.push != null` (`RestoreRefused`) so queued outbox edits are never clobbered or interleaved with restore.
- **Capacity preflight**: Before writing any staging marker, `BrowserBackupAdapter` checks `BrowserRecordBoundary.maxRecords` (`256`) and `BrowserRecordBoundary.maxBytes` (`4 MiB`), including `ProfileStore`'s `410,000`-byte dirty-unlocked sync headroom reserve.
- **Two-phase durable restore with atomic operation ownership and newer-edit preservation**:
  - `claimMarker`: atomically inserts `restore/marker/v1` only when absent (`compareAndCommit` with `expectedRecords: {markerKey: null}`), so only one same-owner restore can enter `staging`.
  - `transitionMarker` / `clearMarkerIfMatches`: every phase change, progress update, cancel, and cleanup compares the exact expected marker JSON (`operationId`, `phase`, `ids`, `appliedIds`, `preservedIds`) before mutating or deleting. A blocked or stale contender never alters another operation's marker.
  - `staging`: holds an exclusive non-blocking Web Lock (`navigator.locks`, scoped to owner DB + `operationId`) continuously from marker claim through staging, backup capture, `committing`, progress recording, and `cleanup` (and across all phases in `resume()`, re-reading the marker while holding the lock). Stages copies and binds each target's write-once pre-restore backup (`restore/backup/<op>`) directly to the immutable record reviewed during conflict inspection (`reviewedRecords`, verified against `ImportPreview.localPreimages` SHA-256 digests — `null` for reviewed-as-absent IDs) — **never** re-sampling live storage as a new overwrite baseline. `ProfileStore` is untouched during `staging`. A second tab calling `resume()` during any active phase (`staging`, `committing`, or `cleanup`) refuses safely with `RestoreRefused` without modifying the marker, staged records, or profile. Once the owning tab crashes or closes (releasing the lock automatically), `resume()` acquires the lock, re-reads the marker, and either clears the matching `staging` marker before discarding staged records and pre-commit backups (returns `null`) or finishes `committing`/`cleanup`.
  - `committing`: runs under the same exclusive operation lock and commits each note via `putIfMatches(id, expected: backup.previous, record: staged)` backed by `ProfileStore.commit()` (`compareAndCommit`), using the pre-commit baseline captured during `staging`. Because the lock stays held through cleanup, a delayed writer cannot outlive its marker and overwrite a later explicitly approved restore. If a crash occurs between a durable note write and marker progress recording, or if a second tab edits a later note after `committing` begins:
    - When `current == staged`, `resume()` recognizes the write as already applied, skips rewriting, and records `id` in `appliedIds`.
    - When `current != backup.previous && current != staged`, `resume()` preserves the newer edit untouched, records durable reconciliation evidence (`outcome: "preservedNewerEdit"`, `staged`, `observedSha256`) under `restore/reconcile/<op>` while keeping `restore/backup/<op>` intact, and records `id` in `preservedIds` so repeat resumes never replay an archive copy over a subsequent edit.
    - For legacy/incomplete `committing` markers missing a backup entry for an existing note (`current != null && current != staged`), `resume()` refuses to treat `current` as the backup baseline, preserves `current`, and records `outcome: "preservedMissingBaseline"`.
  - `cleanup`: transitions atomically to `cleanup`, discards staged records, and deletes only the matching `cleanup` marker. Backups and reconciliation entries remain in `atomic.restore-stage.v1.<sha256(owner)>` until explicitly removed via `deleteBackups(operationId)`.
- **No silent merge**: conflicts require explicit `ConflictChoice.keepDevice` or `ConflictChoice.useArchive`.
- **Transaction abort safety**: If IndexedDB aborts a `ProfileStore.commit()` transaction, the profile snapshot rolls back atomically while the `committing` marker remains resumable.

## Unsupported formats and known limits

| Area | Behavior | Owning contract |
| --- | --- | --- |
| Sealed vault note restore | Refused (`sealed_unsupported`). Sealed rows still export safely with empty plaintext fields and `encV: 1` when `vault` metadata is present. | App C13/C14 (`vault_crypto.dart` binds inner salt to source account ID; no verified source context/rekeying yet). |
| Future `atomic-notes:rich-document:*` markers (e.g. `v3`) | Refused (`unsupported_format`) without truncation or dropping content. | App `NoteDocument` / C13. |
| Non-JPEG images, malformed JPEGs, single image `> 60 KiB`, dimensions `> 4096` or pixels `> 4 Mi`, total images `> 180 KB` | Refused (`unsupported_format`). Note: matching App `NoteDocument`, `maxImagesPerNote = 3` is an insertion rule, while `180,000` bytes is the hard decoder/budget cap (so 4 tiny valid JPEGs totaling `<= 180 KB` are preserved). | App `NoteImageContent` / `NoteContentBudget`. |
| Native `FileExportTarget` / `dart:io` | Excluded; browser recovery uses `ExportTarget` / `MemoryExportTarget` and `ArchiveByteSource.bytes(...)` (zero `dart:io` imports). | Web browser boundary (C34). |
| Exact `package:characters` grapheme count for tags `> 40` UTF-16 units | Approximated via `_approxGraphemeCount` (handles regional indicators, combining marks, variation selectors, skin tones, and ZWJ sequences) because `pubspec.yaml` does not declare `characters`. Rare edge-case Unicode grapheme break clusters (e.g. complex Indic conjuncts) may differ slightly from App. | `pubspec.yaml` lockfile boundary. |
| Browser Argon2id runtime cost | Pure-Dart `DartArgon2id` (`65536` KiB / `3` / `1`) works in both VM and browser (`dart2js`) yielding every 500 blocks, but is CPU/memory-heavy on single-threaded browser UI threads; UI wiring should run password derivation visibly with cancellation/progress or inside a Web Worker. | Future UI integration task. |
| Staging + backup size ceiling | `BrowserRestoreStageStore` shares `BrowserRecordBoundary.maxBytes` (`4 MiB`) per owner DB (`restore/marker/v1`, `restore/stage/<op>`, `restore/backup/<op>`, `restore/reconcile/<op>`). Backups and reconciliation entries persist until pruned. | `lib/platform/browser_record_boundary.dart`. |
| Existing `remoteProtected` conflict overwritten via `useArchive` | `RestoreCoordinator.restoreRecord` sets `dirty: true, remoteProtected: false, serverVersion: 0, syncedSig: ''` matching App C14; UI integration should warn or disallow overwriting `remoteProtected` notes if policy requires. | `lib/database/profile_store.dart` / `lib/api/browser_sync.dart`. |
| Timestamp normalization | Non-millisecond UTC inputs such as `...Z`, `...+00:00`, or `....123000Z` normalize to `ProfileNote`-compatible `.mmmZ` / `.mmmuuuZ`. Non-UTC offsets (e.g. `+02:00`) and >6 fractional digits are rejected. | `ProfileNote._validTime` (`lib/database/profile_store.dart`). |

## CI wiring

`.github/workflows/browser-foundations.yml` runs both the C33 and C34 suites in draft PR `#13`:
- `flutter test --no-pub test/recovery/archive_manifest_test.dart test/recovery/export_writer_test.dart test/recovery/import_validator_test.dart test/recovery/restore_coordinator_test.dart`
- `python3 -m unittest discover -s tool -p 'test_browser_*_proof.py'`
- `python3 tool/run_browser_backup_proof.py` (with `python3-cryptography` availability guard)
- `flutter test --no-pub --platform chrome ... test/browser_multitab_test.dart test/recovery/browser_backup_adapter_test.dart`
- `python3 tool/run_browser_multitab_proof.py` and `python3 tool/run_profile_reload.py`

## Rollback

Because C34 adds only isolated files under `lib/recovery/`, `test/recovery/`, `test/fixtures/recovery/`, `tool/*backup*`, and this doc with zero wiring into `lib/main.dart`, `lib/database/`, `lib/api/`, or `lib/platform/`, rollback is simply reverting the C34 commit or removing these files. No stored `atomic.profile.v1.*` schema migration occurs.
