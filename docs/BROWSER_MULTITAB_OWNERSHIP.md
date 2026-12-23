# Browser Multi-Tab Ownership and Recovery (C33)

Status: Draft implementation on `antigravity/c33-browser-multitab` (base `fe8113787a9fb9de22e0febb1c91867a27bbb71d`). Browser workspace activation remains gated off (`ATOMIC_WEB_WORKSPACE` unset).

## Source Audit (Before C33)

| Responsibility | Authority on `fe811378` | Multi-tab Gap Found |
| --- | --- | --- |
| Persistent store open / owner fence | `lib/database/profile_store.dart:265-289`, `lib/platform/browser_owner_fence.dart:53` | Every tab opened `atomic.profile.v1.<sha256(owner)>` at `epoch: 1` (`lib/platform/browser_workspace_web.dart:117`); explicitly no cross-tab leadership. |
| Upload dispatch (`preparePush`, `gateway.push`) | `lib/api/browser_sync.dart:25-145`, `lib/database/profile_outbox.dart:210-238` | Tab B read Tab A's unacknowledged `push` envelope (`replay = true`) and dispatched the same `requestId` concurrently while Tab A was still in flight. |
| Receipt / settlement / release | `lib/database/profile_outbox.dart:240-349` | `compareAndCommit` guarded only the JSON preimage of `profile/notes/v1`, not sync leadership; Tab B crashed with unhandled `BrowserRecordException(preimageMismatch)`, and delayed Tab A errors could attempt `releaseUncommittedPush` without checking ownership. |
| Pull cursor advancement | `lib/database/profile_pull.dart:9-96` | No leadership fence checked inside the `applyPull` transaction. |
| Local draft persistence | `lib/database/profile_store.dart:298-320`, `lib/platform/browser_workspace_web.dart:238-276` | Protected by exact preimage CAS and kept open in `_Editor` on failure; preserved unchanged. |

## Failing-Before Reproduction

Executed two real Chromium tabs sharing one `--user-data-dir` profile and origin against unmodified `fe811378`:
- `maxConcurrentPushes`: **`2`** (`tab-a` and `tab-b` both dispatched `POST /gw/push` with `requestId: 31929d65-2387-4237-99e3-61e1ece334f4` concurrently).
- `tab-b` failed with unhandled `error:BrowserRecordException`.
- Separate isolated context (`--user-data-dir`) confirmed `noteCount: 0` (`isolated`).

## Ownership Contract (C33)

1. **Durable monotonic lease in IndexedDB (`@atomic/lease/v1`):**
   - Stored in the existing `records` object store inside `atomic.profile.v1.<sha256(owner)>` (no DB schema version bump; omitted from `BrowserOwnerFence.readSnapshot` alongside `@atomic/context/v1`; reserved under `@atomic/` prefix so arbitrary writes fail with `reservedKey`).
   - Fields: `{"schema":1,"owner":"...","epoch":1,"holder":"<uuid>"|null,"term":N,"expiresAtMs":...}`.
   - `term` increases strictly monotonically across every acquisition and is **never reset** on release or expiry.
2. **Atomic single-transaction fencing (`BrowserRecordPreimages.compareAndCommit`):**
   - `preparePush`, `acknowledgePush`, `releaseUncommittedPush`, `settlePush`, and `applyPull` accept optional `{SyncLeaseToken? lease, int? leaseNowMs}` and verify `(owner, epoch, holder, term, expiresAtMs > nowMs)` **inside the exact same native IndexedDB `readwrite` transaction** as the `profile/notes/v1` preimage check.
   - Any superseded, expired, released, or epoch-mismatched token aborts atomically with `BrowserRecordFailure.leaseLost`.
   - `ProfileStore.commit()` (local draft saves) stays independent so editing continues safely with preimage CAS and zero silent draft loss.
3. **Web Locks fast-path + durable fallback (`lib/platform/browser_tab_lease.dart`):**
   - When `navigator.locks` is available, `BrowserTabLease` acquires exclusive lock `'atomic.sync.v1.' + databaseName(owner)` (`ifAvailable: true`), allowing immediate takeover after abrupt tab crash/close without waiting for TTL expiry, while still incrementing and checking the durable IndexedDB `term`.
   - Without Web Locks (or under `useWebLocks: false`), lease expiry (`ttlMs = 30s`, heartbeat renewal every `ttlMs ~/ 3`) gates takeover, and the atomic `term` check still prevents any delayed old-tab write even across clock skew.
4. **Reconciliation on takeover (`lib/api/browser_sync.dart`):**
   - `BrowserSync` always re-reads `profile` *after* acquiring the fenced lease.
   - Pending unacknowledged push (`!push.acknowledged`) replays with the **exact same immutable `requestId` and `wireJson`**.
   - Persisted receipt (`push.acknowledged`) settles immediately with **zero duplicate `gateway.push` calls**.
   - Before every `gateway.push` and `gateway.pull`, `session.assertActive()` verifies the lease is still current.
   - `SyncOwnershipLost` (`held`, `lost`, `closed`) is surfaced cleanly in `browser_workspace_web.dart` without discarding drafts or showing a generic storage error.

## Connection Loss & Rollback Behavior

- **Network loss during `push`:** The frozen `push` envelope stays durably persisted in `profile/notes/v1`. The lease releases cleanly on exit (retaining `term`). Next sync (same tab or another tab) acquires `term + 1`, re-reads `profile`, and replays the identical `requestId`.
- **Abrupt tab crash mid-upload:** Browser releases the Web Lock immediately. Another tab takes over (`term + 1`), sees the persisted unacknowledged envelope, replays the identical `requestId`, and settles once.
- **Delayed old-tab HTTP completion / quota 409 after takeover:** Old tab's `acknowledgePush`, `releaseUncommittedPush`, `settlePush`, and `applyPull` abort with `BrowserRecordFailure.leaseLost` inside IndexedDB. Newer edits and receipts are untouched.
- **Rollback of C33 release:** Reverting C33 leaves `profile/notes/v1` completely unchanged (identical schema `1` JSON, zero migration). Any existing `@atomic/lease/v1` key resides under the already-reserved `@atomic/` namespace; note that a pre-C33 `BrowserOwnerFence.readSnapshot` only skipped `@atomic/context/v1`, so rolling back an active staging origin should clear only `@atomic/lease/v1` or reset disposable staging profiles before downgrading. Production/pilot activation remains gated off.
