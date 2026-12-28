# C47 Real-Browser End-to-End Suite Runbook

Covers the offline/local and browser-adapter portion of **C47** over the opt-in
`ATOMIC_WEB_OFFLINE_WORKSPACE=true` build. Product backup UI controls and the
cloud pilot remain **OFF**. Live cross-browser Google consent, Drive write/
readback, and MongoDB-backed Server integration remain gated on **C39**.

## Existing Harness Inventory (Reused, Not Duplicated)

| Proof | Coverage Layer | What It Already Proves |
| --- | --- | --- |
| `tool/run_browser_multitab_proof.py` (C33) | `browser_adapter` + loopback stub | Single-owner lease, crash takeover, receipt reload, stale delayed owner fence, isolated context |
| `tool/run_browser_backup_proof.py` (C34) | `browser_adapter` + independent Python ATNA verifier | Plain/encrypted ATNA export, staging rollback, committing resume, reload persistence, outbox/sealed guards |
| `tool/run_profile_reload.py` (C31/C32) | `browser_adapter` | IndexedDB draft, frozen retry, edit, receipt, settlement across reloads |
| `tool/run_browser_c40_offline_proof.py` | `compiled_ui` + probe | Offline entry, reload/restart, two-tab stale preconditions, forced IDB abort |
| `tool/run_browser_c41_keyboard_proof.py` | `compiled_ui` + probe | Keyboard-only create/save, Escape dialog layering, locked-note skip |
| `tool/run_browser_c42_search_proof.py` | `compiled_ui` + probe | 100-note `#tag`/URL/filter search, zero writes, two-tab Refresh |
| `tool/run_browser_c43_editor_proof.py` | `compiled_ui` + probe | Mixed rich editor, tags, formatting, file pick/paste, viewer, conflict Reload, IDB abort retry |
| `tool/run_browser_c44_perf_proof.py` | `compiled_ui` + probe | 100-note benchmark, 20 viewer/editor cycles, forced-GC diagnostic |
| `tool/run_browser_c45_a11y_proof.py` | `compiled_ui` + probe | Contrast, AX roles/switches, reduced motion, 9 viewports, `1024 px` `260/259` focus/caret |

## What C47 Adds (`tool/run_browser_c47_e2e_proof.py`)

Compiles **one** verified `ATOMIC_WEB_OFFLINE_WORKSPACE=true` release bundle and
reuses it across five isolated disposable Chromium profiles (tabs A and B share
one profile and origin only inside the two-tab conflict runs):

1. `edit_and_reload` (`compiled_ui`): create mixed note (Title, `#e2e` tag, Bold prose, checked item, generated PNG) → `Ctrl+Enter` save → search `#e2e` → hard reload → independent IndexedDB readback (`recordCount == 1`).
2. `offline_save_failure_and_retry` (`compiled_ui`): bounded one-shot `IDBObjectStore.prototype.put` `AbortError` → draft preserved + durable digest unchanged → retry `Ctrl+Enter` → hard reload → single updated record.
3. `two_tab_conflict_reload` (`compiled_ui`, shared profile A+B): A commits first → B stale save rejected → surviving A record verified → B invokes **Reload newer version** → hard reload → `recordCount == 1`.
4. `two_tab_conflict_save_as_copy` (`compiled_ui`, shared profile A+B): A commits first → B stale save rejected → B invokes **Save as copy** → hard reload → `recordCount == 2` (original intact + copy persisted).
5. `archive_continuity` (`browser_adapter_and_compiled_ui`): real `BrowserBackupAdapter` plain + encrypted ATNA export (independent Python verifier), staging crash/resume, committing crash/resume into a second namespace, corrupt archive & pending-outbox refusal on a third namespace, then compiled UI check verifying source namespace isolation and zero exposed interactive backup/export/import/restore/archive controls on the ready workspace screen.
6. `focus_and_draft_continuity` (`compiled_ui`): mixed note across `1024 px` `800→500→260→259→150→500→800` checking focus/selection/caret before recovery, direct typing without refocus, save, hard reload, persistence.
7. `zero_api_calls` (`compiled_ui`): all `/api/*` requests refused (`503`) and `apiRequestCount == 0`.

## Running Locally

```bash
# Requires flutter, dart, python3 (+ cryptography), and CHROME_EXECUTABLE
python3 tool/run_browser_c47_e2e_proof.py --output ci-browser-c47-e2e-proof.json
python3 -m unittest discover -s tool -p 'test_browser_c47_e2e_proof.py'
```

## External Gateway / Server Integration Status

- **Pinned Gateway `origin/main`:** `5eb5df26e238a2fd935f5475b5ace63c28ecc15f`
- **Pinned Server `origin/main`:** `a6a204d6468b1ab38327edbc2ae4f16810dd097d`
- **Not run against a live disposable MongoDB replica set in this PR:** `Atomic-Notes-Server-V0.3/tests/clientFixture.ts` requires `MONGODB_URI` pointing at a disposable replica set, and neither `mongod` nor `docker` is installed on the worker host.
- **Separate mocked Gateway unit coverage:** `npm test` in `Atomic-Notes-WebApp-Server-V0.3` runs HTTP tests with mocked upstream responses (not a browser-to-Gateway-to-Server E2E run).
- **C39 gate:** Protected Google consent, live Drive write/readback, and live cross-browser recovery remain open under C39.
