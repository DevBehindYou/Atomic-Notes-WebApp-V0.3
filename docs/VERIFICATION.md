# Verification and release

Use synthetic notes and disposable browser profiles. Record the source commit, build configuration, fixture version, browser versions and pass or failure evidence.

| Area | Required evidence |
|---|---|
| Layout | Phone, tablet, desktop, short landscape, zoom, large type, both themes, reduced motion, keyboard and screen reader |
| Editor | Text, mixed checklists, images, formatting, Unicode, caret persistence, validation, cancel, delete and undo behavior |
| Persistence | Reload offline, storage failure, concurrent tabs, stale writers, owner changes, restore interruption and rollback |
| Sync | Preserve a newer local edit after a lost response, deduplicate retries, never expose locked content, test quota and partial writes |
| Performance | Paired cold and warm loads, long notes, image churn, search latency and retained memory after repeated cycles |
| Release | Verify the default gate is closed, logs are redacted, browser data survives an upgrade and the prior deployment can be restored |

Run loopback integration before any live testing. Real consent, Drive operations and opening the pilot require explicit owner approval. Historical Flutter passes cannot establish replacement-client acceptance. Do not increment project ledgers from this archive.
