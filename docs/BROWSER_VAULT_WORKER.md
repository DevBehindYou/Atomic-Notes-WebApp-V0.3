# Browser Vault Worker and Lifecycle (C35)

Inactive, pure-Dart vault cryptography, dedicated same-origin Web Worker, and
fail-closed browser lifecycle controller. **Not wired** into
`lib/platform/browser_workspace_web.dart`, startup, gateway routes, IndexedDB,
or the guarded preview UI (`ATOMIC_WEB_WORKSPACE` remains held off).

## Compatibility Contract

Matches pinned Atomic Notes App commit
`35b326099f61c3153128f65c842c9a92e144d5ed` using the pinned
`cryptography: 2.9.0` dependency (zero new packages, zero custom crypto):

- `encVersion`: `1`
- KDF: `Argon2id` (`memory = 65536` KiB, `iterations = 3`, `parallelism = 1`,
  `hashLength = 32`)
- Salt: `SHA-256("atomic-notes-vault-v1|" + owner)`
- Cipher: `AES-256-GCM`, 12-byte random nonce, 16-byte MAC, no AAD, serialized
  as `base64(nonce[12] ++ ciphertext ++ mac[16])`
- Verifier plaintext: `"atomic-notes-vault-check-v1"`
- Note envelope: `{"title": String, "body": String, "items": List<Map>}`
- Wordlist (`lib/security/wordlist.dart`): byte-for-byte copy of App
  `35b32609...` (8,681 bytes, LF with trailing `\n`; full-file SHA-256
  `b37a3705f6eb2147b78986641c18816d413885a7fd2f823d025fbf004ccedb4c`; trimming
  the single trailing `\n` produces
  `c8364beb85ada1e3dd2fd80dbae6d9e268786b169e2197d88fd5b8e7cbb6b1ae`)
- `lib/security/seed_phrase.dart`: byte-for-byte pure-Dart copy of App
  `35b32609...`

The live validator (`VaultKdfProfile.validateProduction()`) and the worker
reject malformed, unsupported, legacy (`32/1/1`), or excessive parameters before
Argon2id allocation. Reduced-cost vectors in `vault_vectors.dart` are
`TEST_FIXTURE_ONLY` and never accepted by live validation or the worker.

## Dedicated Worker & Key Lifetime

- Entry point: `tool/vault_worker_entry.dart`, compiled at build/test time with
  `python3 tool/build_vault_worker.py --output-dir build/vault_worker`
  (`dart compile js -O2 --no-source-maps`). No generated JS is committed to Git,
  and the builder refuses to write into tracked `web/`.
- Client: `lib/security/vault_worker_client_web.dart` spawns a classic
  same-origin dedicated `Worker` (`script-src 'self'; worker-src 'self'`). No
  blob workers, remote scripts, `'unsafe-eval'`, or main-thread fallback.
- Web Worker runtime compatibility with `cryptography: 2.9.0`:
  - `BrowserCryptography` reads `window.isSecureContext`, which is undefined in
    `DedicatedWorkerGlobalScope`; `tool/vault_worker_entry.dart` sets
    `Cryptography.instance = DartCryptography()` before any `VaultCrypto` access.
  - `cryptography: 2.9.0`'s default `newNonce()` reads
    `window.crypto.getRandomValues`; `_handleSeal` draws the fresh 96-bit nonce
    directly from `self.crypto.getRandomValues`.
- Derived `SecretKey` bytes stay exclusively inside worker memory. The page
  receives only an opaque random `sessionRef` and typed results.
- Phrase bytes travel as a transferred `ArrayBuffer` and are zeroed on a
  best-effort basis in `finally` blocks. Best-effort zeroing and
  `worker.terminate()` do **not** guarantee erasure of copies made by a browser
  JS runtime or garbage collector.
- Zero writes to `localStorage`, `sessionStorage`, `IndexedDB`, URLs, logs, or
  error strings. `VaultException`, `VaultUnlockResult`, and protocol types omit
  phrases, verifiers, keys, payloads, and owner IDs from `toString()`.

## Bounded Concurrency & Lifecycle Fencing

- `BrowserVaultController` (`lib/security/vault_lifecycle.dart`) uses a
  pure-Dart `VaultOwnerContext` (mirroring C33's `BrowserOwnerContext` without
  pulling `dart:js_interop` into VM tests).
- `maxConcurrentJobs == 1` per tab: equivalent in-flight unlocks (same owner,
  epoch, generation, verifier, KDF profile, and normalized phrase) share one
  worker job (`deduplicated: true`); any other overlapping request receives
  `VaultFailure.busy`. No unbounded queue and no cross-tab sharing.
- Every lock, cancel, dispose, owner switch, epoch change, session invalidation,
  context mismatch, `visibilitychange` (`hidden`), `pagehide`, and `pageshow`
  (`persisted: true`) synchronously bumps `generation`, clears `sessionRef`,
  settles pending waiters exactly once with `cancelled`, and terminates the
  worker. Delayed replies from old `(owner, epoch, generation, jobId, sessionRef)`
  tuples are ignored.
- Invalidation and lifecycle transitions (`onOwnerChanged`, `onEpochChanged`,
  `bindContext` context change, `onSessionInvalidated`, `onContextMismatch`,
  `logout`, `onVisibilityHidden`, `onPageHide`, and `onPageShow` when
  persisted/active) set `requiresRevalidation = true`, blocking new `unlock()`
  calls with `VaultFailure.sessionInvalidated` and zero worker spawns until
  explicit `revalidate(context)` is called. `revalidate(context)` clears the
  gate while keeping the vault strictly locked until an explicit `unlock()`.
- Request deduplication copies phrase bytes into `BytesBuilder(copy: true)`
  before hashing and zeroing temporary buffers, preventing same-length distinct
  phrases from aliasing to an identical SHA-256 fingerprint.
- Even when locked and already revalidated, `unlock()` never rebinds an
  established `_context`: a mismatched owner returns `VaultFailure.wrongOwner`
  and a mismatched epoch returns `VaultFailure.epochMismatch` with zero worker
  spawns and no context, generation, or session-reference change. Switching
  owner or epoch requires an explicit lifecycle transition (`onOwnerChanged`,
  `onEpochChanged`, `bindContext`) followed by `revalidate(context)`.
- `logout(sendLogout:)` clears context, marks `requiresRevalidation = true`, and
  calls `_lockInternal(...)` synchronously **before** awaiting `sendLogout`,
  keeping the vault locked even if logout rejects or hangs.
- `attachVaultLifecycleHooks` (`lib/security/vault_lifecycle_hooks_web.dart`)
  registers and cleanly detaches `document.visibilitychange`, `window.pagehide`,
  and `window.pageshow`.

## Verification

- VM: `flutter test --no-pub test/security/vault_crypto_test.dart test/security/vault_lifecycle_test.dart`
- Parser controls: `python3 -m unittest discover -s tool -p 'test_browser_*_proof.py'`
- Real Chromium worker proof: `python3 tool/run_browser_vault_worker_proof.py`
  (compiles `vault_worker.js` in release mode, serves it under strict
  `worker-src 'self'`, exercises production `65536/3/1` unlock + heartbeat gap,
  bidirectional note round-trips, dedupe/busy, rejections, cancel/retry,
  lifecycle hooks, logout ordering, stale reply replay, missing/CSP-blocked/
  malformed workers, two-tab isolation, reopen, and storage/redaction audits;
  emits sanitized `ci-browser-vault-worker-proof.json` in CI).

## Unwired Workspace Gaps (Tracked Separately)

C35 leaves existing workspace, sync, gateway, and hosting files unchanged:

- `lib/platform/browser_workspace_web.dart:88-93`: `dispose()` does not call
  `_lease?.dispose()`.
- `lib/platform/browser_workspace_web.dart:349-354`: `Sign out` awaits
  `_gateway.logout(_owner!)` before `_closeProfile()`, and is not guarded by
  `_busy`.
- `lib/platform/browser_workspace_web.dart:124,154-156`: `_checkSession()`
  hardcodes `epoch: 1`, and `_run` catches `BrowserRecordException` without
  closing the profile on `contextMismatch`.
- `lib/platform/browser_workspace_web.dart:83-85`: `didChangeAppLifecycleState`
  ignores `hidden`/`paused`/`inactive`/`detached` and skips resume recheck when
  `_busy`.
- Gateway/Server: no `/api/browser/vault` route exists; browser-standard sync
  continues to exclude protected note contents.
