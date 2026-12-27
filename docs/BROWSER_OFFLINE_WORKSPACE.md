# Professional Offline Workspace (C40)

Explicit compile-time opt-in local-only Flutter Web workspace backed by
`ProfileStore` and IndexedDB. Preserves the default development preview and the
guarded `ATOMIC_WEB_WORKSPACE` pilot entry. Google sign-in, Drive sync, vault
unlock UI, and backup activation remain disabled.

## Build Flags & Combination Behavior

`lib/main.dart` delegates to `selectBrowserEntry(...)`
(`lib/platform/browser_entry.dart`):

| `ATOMIC_WEB_WORKSPACE` | `ATOMIC_WEB_OFFLINE_WORKSPACE` | Selected entry |
| --- | --- | --- |
| unset / `false` | unset / `false` | `BrowserPreviewGate` (default development preview) |
| `true` | unset / `false` | Existing guarded `browserWorkspace()` |
| unset / `false` | `true` | `LocalWorkspaceApp` (device-local offline mode) |
| `true` | `true` | `BrowserPreviewGate` (fails closed on conflicting flags) |

Build command for the isolated C40 local workspace:

```bash
flutter build web --release --no-pub --dart-define=ATOMIC_WEB_OFFLINE_WORKSPACE=true
```

No runtime URL query, hash, `localStorage`, or UI input can enable or switch
namespaces. Returning to the default build (`flutter build web --release --no-pub`)
leaves local notes untouched inside the browser's IndexedDB database.

## Storage Namespace & Durable Preconditions

- Namespace: `kLocalWorkspaceOwner = 'atomic-notes-local-browser-workspace:v1:device-only'`,
  `kLocalWorkspaceEpoch = 1` (`lib/platform/local_notes_store.dart`). Deliberately
  non-UUID and isolated from signed-in account `ProfileStore` databases.
- Reuses `ProfileStore`, `BrowserOwnerFence`, and `BrowserRecordBoundary` as-is
  (no shared store edits, no silent clear/reseed, no in-memory fallback).
- Zero auth, gateway, sync, Drive, or `localStorage`/`sessionStorage` calls.
- Create reuses a draft UUID generated when the editor opens so duplicate clicks
  and retries after transient errors cannot create duplicate records.
- Edit and delete re-read the current snapshot, verify exact preconditions
  (`id`, `kind`, `locked`, `deleted`, `contentSig`, `updatedAt`,
  `serverVersion`, `pinned`, `important`), and commit through
  `BrowserOwnerFence.compareAndCommit`. Deletions write durable tombstones
  (`deleted: true`). Stale edits and stale deletes fail with `conflict` or
  `deletedOrMissing`, keeping both the newer record and the user's draft intact
  (with `Reload newer version` and `Save as copy` recovery actions).
- **Locked notes (`remoteProtected || payload != null`):** `title`, `body`, and
  `items` are stripped inside `LocalProfileNotesStore._toRecord` so protected
  content never enters widget memory or semantics. Edit and delete are disabled.
- **Unsupported notes (exceeding `300` title chars, `262,144` body chars, `100`
  checklist items, or `2,000` chars per item):** marked read-only so nothing is
  silently truncated or converted.

## Offline Boundary & Limitations

- C40 supports **API-offline** operation once frontend static assets are loaded
  (zero `/api/*` requests required to start, create, edit, delete, or reopen).
- C40 does **not** add a Service Worker or claim cold uncached URL installs
  without available frontend assets (`coldUncachedUrlSupported: false`).
- Local notes live in browser site data; clearing browser data removes them.
- Reserved-namespace separation assumes authenticated account IDs are UUIDs (as
  enforced by the server); a future shared-store PR could add a separate
  `atomic.local.v1.*` DB prefix if arbitrary non-UUID owner strings are ever
  introduced.

## Keyboard Navigation & Shortcuts (C41)

Discoverable inside the workspace via the header `Shortcuts` button (icon tooltip
`Keyboard shortcuts` below `480 px`). Bindings are scoped strictly to avoid
browser, OS, text-editing, and IME conflicts:

| Scope | Windows / Linux | macOS (simulated in VM tests) | Action |
| --- | --- | --- | --- |
| Workspace | `Tab` / `Shift+Tab` | `Tab` / `Shift+Tab` | Move focus across header, create actions, list, and editor |
| Buttons / note row | `Enter` or `Space` | `Enter` or `Space` | Activate focused control or open focused note |
| Note list (scoped) | `ArrowUp` / `ArrowDown` | `ArrowUp` / `ArrowDown` | Traverse editable note rows (skips locked and read-only rows) |
| Note list (scoped) | `Home` / `End` | `Home` / `End` | Jump to first or last editable note row (scrolls lazily) |
| Editor (scoped) | `Ctrl+Enter` | `Cmd+Enter` | Save note (ignores repeats, in-flight saves, and active IME composition) |
| Editor / dialog | `Escape` | `Escape` | Dismiss open dialog first, or close editor through dirty-draft guard |
| Delete dialog | `Tab` / `Enter` / `Escape` | `Tab` / `Enter` / `Escape` | Starts on `Cancel`; two-step confirmation required to delete |

No single-letter, `Alt+letter`, or `Delete`/`Backspace` note-removal bindings
are registered. Browser shortcuts (`Ctrl/Cmd+F`, `T`, `W`, `L`, `R`, zoom) and
text-editing shortcuts (selection, clipboard, undo/redo, carets) stay intact.

## Search & Organization Filters (C42)

- **Search field (`Search notes`)**: searches `title`, `body`, and checklist
  item text in memory using case-insensitive whitespace-collapsed matching
  (Unicode letters/diacritics and punctuation preserved; stored strings untouched).
- **Derived inline `#tags`**: the portable note model has no separate `tags`
  field. Hashtags matching `(?:^|[^\p{L}\p{N}_#])#([\p{L}\p{N}][\p{L}\p{N}_-]*)`
  (Unicode) are derived strictly in memory from plaintext fields and never
  written back or rendered as a per-tag chip strip. `#tag` queries match derived
  tag prefixes independently from substring matching (`#work` matches `#work`
  and `#workshop`, excluding `homework`, `foo#work`, URL fragments, `## heading`,
  and bare `#`).
- **Filters**: `All`, `Notes`, `To-dos`, `Pinned`, and `Important` combine with
  logical `AND` alongside any search query. Results keep pinned-first,
  newest-first, ascending-ID tie-breaker ordering.
- **Privacy & freshness**: tombstones, locked notes, and unsupported records are
  never indexed and never contribute to results, derived tags, or filtered
  counts. Existing protected placeholders stay visible only in the unfiltered
  list. Search and filter actions never write to IndexedDB or discard active
  drafts. Derived index state is rebuilt on snapshot updates and cleared on
  unavailable storage or dispose; monotonic `queryRevision`/`snapshotRevision`
  guards reject stale results.
