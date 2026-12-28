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

## Mixed Editor, Tags & Image Workflow (C43)

Matches Atomic Notes App `35b32609` (`docs/NOTE_LIMITS.md`,
`lib/database/note_document.dart`, `lib/database/note_rich_content.dart`,
`lib/database/note_word_limit.dart`, `lib/editor/rich_text_controller.dart`,
`lib/editor/editor_media.dart`, `lib/editor/note_image_viewer.dart`) strictly
inside the opt-in offline workspace (`ATOMIC_WEB_OFFLINE_WORKSPACE=true`):

- **Supported formats & safe protection:** reads plain text, legacy `todo`,
  `atomic-notes:task-lines:v1` (escaped task syntax with continuation lines),
  and `atomic-notes:rich-document:v2` (explicit tags, blocks, UTF-16 style
  runs, and embedded JPEG blocks). Untouched legacy notes retain exact stored
  fields. Unknown versions (`rich-document:v3`), malformed JSON, invalid style
  runs, prose with `done: true`, and corrupt/oversize images stay protected and
  read-only (`Unsupported note format`) and are excluded from search.
- **Validated kind conversion:** `LocalProfileNotesStore.updateNote` permits
  `NoteKind.todo` → `NoteKind.text` only when the replacement carries a valid
  `task-lines:v1` or `rich-document:v2` payload and matches the original
  precondition (`id`, `kind`, `contentSig`, `updatedAt`, `serverVersion`,
  `pinned`, `important`, `locked`, `deleted`). Concurrent edits or deletions
  fail closed with `conflict` or `deletedOrMissing`.
- **Tags & formatting:** explicit document tags appear immediately after
  `Title` (`Title` → `Add tag` → toolbar → `Body`, matching visual order per
  WCAG 2.4.3). Leading `#` is stripped before counting grapheme clusters
  (`package:characters`). Formatting (`Bold`/`Italic`/`Underline`/`Strike`/
  `Heading` + `Ctrl/Cmd+B/I/U`) preserves selection, grapheme clusters, and IME
  composing ranges. Individual lines switch cleanly between text and checklist
  while keeping text, compatible styles, order, and unaffected check states.
- **Images & viewer:** local file selection and clipboard image paste share
  `inspectLocalImageHeader` (magic-byte sniffing + pre-decode dimension bounds
  for JPEG/PNG/GIF/WebP) and off-screen canvas compression (`createImageBitmap`
  with `imageOrientation: 'from-image'`, white alpha flatten, EXIF stripped,
  JPEG `<= 60,000` raw bytes per new image). Lists render a lightweight type/
  image-count badge without decoding full-resolution images. The black modal
  viewer provides proportional sizing, `1×–5×` zoom, double-tap toggle, an
  accessible `Reset zoom` button, `Escape` close with focus return, cache
  eviction on close, and explicit removal confirmation (`Cancel` default).
  Pending media work disables `Save` and ignores late callbacks after closing
  or switching notes.
- **Document limits (no silent truncation):** `3,000` words (`LEGACY MAX`
  preserved for already-over-limit notes), `3` explicit tags (unique
  case-insensitively, `15` grapheme clusters each; legacy `<= 12` tags up to
  `40` UTF-16 units preserved and removable), `3` new images (`60,000` raw
  JPEG bytes each; legacy reader accepts `60 KiB` and extra small images),
  `180,000` aggregate raw image bytes, `300` UTF-16 title units, `262,144`
  body chars, `393,216` encrypted payload chars, and `400,000` wire bytes.
- **List type & filter mapping:**
  - Plain text or rich text/image without checklists → chip `Text`, matches `Notes`.
  - Legacy `todo` or encoded checklist-only → chip `Checklist`, `done/total done`,
    matches `To-dos`.
  - Mixed (checklists plus prose or images) → chip `Mixed`, `done/total done ·
    prose · N image(s)`, matches **both** `Notes` and `To-dos`.
  - Search matches title, non-image block text, explicit tags, and C42 inline
    hashtags (with URL/Unicode boundary rules), and never matches raw JSON,
    format markers, style keys, base64, or `[Image]`. No per-tag chips appear
    on cards or filter strips.

## Accessibility & Responsive Usability (C45)

Applies strictly inside the opt-in offline workspace
(`ATOMIC_WEB_OFFLINE_WORKSPACE=true`), keeping C44 caching, projection reuse,
style caching, localized rebuilds, and memory-lifecycle assertions intact:

- **Contrast (WCAG 2.2 AA targeted):**
  - Input hint text uses `AppColors.slateData` (`#4A4D55`, `7.72:1` on paper /
    `7.64:1` on `surfaceLow`, replacing `#76777B` at `4.08:1`).
  - Unfocused filter/choice/tag chip borders use `AppColors.outline` (`4.08:1`
    on paper / `4.47:1` on white, replacing `outlineVariant` at `1.55:1`).
  - Image viewer focus rings and active loading indicator use `#F4F5F1`
    (`17.98:1` on `#0A0B0D`, replacing `#3A2FF0` at `2.67:1`).
- **Focus, semantics, and live regions:**
  - `OFFLINE WORKSPACE` carries header semantics; note cards expose selected
    state; `Pinned`/`Important` switches merge accessible labels with tap-on-
    label toggling; prose block controls distinguish `Body` vs `Text 2`; each
    image exposes a single view/zoom focus stop; format/block controls meet
    `>= 44×44 px` and filter/choice chips use padded (`>= 48 px`) tap targets.
  - Status, empty-search, tag-validation, and conflict banners attach
    `liveRegion` strictly to message text (keeping recovery actions outside).
  - Over-limit word counts add an error icon and sibling `OVER LIMIT` text cue
    (plus combined semantic label) while preserving exact `count / limit` text.
- **Reduced motion & responsive breakpoints:**
  - Under `MediaQuery.disableAnimationsOf(context)` /
    `prefers-reduced-motion: reduce`, indeterminate spinners switch to static
    status/rule indicators and `themeAnimationDuration` is `Duration.zero`.
  - Breakpoints verified at `320×568`, `390×844`, `479/480×800`, `640×360`,
    `768×1024`, `839/840×800`, `1024×768`, `1280×800`, and `1440×900` (at
    `1.0×` and `2.0×` text scale in VM tests). Header actions switch to compact
    icons below `480 px` (or high text scale), stack below the heading at
    intermediate widths, and Shortcuts/tag/switch layouts avoid overflow and
    preserve unsaved drafts across resizes.
- **Manual verification still pending:** manual TalkBack/VoiceOver/NVDA speech
  output, physical keyboard/device checks, and native desktop browser UI zoom
  (headless Chromium tests `640×400` at `dpr=2` as a 200% zoom proxy only).
