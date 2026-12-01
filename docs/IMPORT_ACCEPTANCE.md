# Browser foundation import acceptance

This package imports accepted App sources at `7468460d7e36c4936f03f9fa29084c611975e0e1`. `IMPORT_MANIFEST.json` records SHA-256 hashes of source Git blobs and imported bytes plus every deliberate transformation. The import never reads the source working tree, so prepared-operation codec edits cannot enter this change.

The package name is `atomic_notes_webapp`; internal package imports change accordingly. The browser startup test loses its Hive dependency and native-box assertions because no Hive package or native runtime exists here. A VM preview smoke test is added. Unused InkLogoMark is removed from editorial helpers to avoid importing unrelated image/animation assets. The plain Note model and pure LogoutEnvelope adapter are compatibility-test dependencies only, not a notes runtime.

## What this proves

The existing four suites exercise real Chromium IndexedDB transaction completion, aborts, coherent snapshots, opening lifecycle, owner fences and exact preimages. Their cleanup stays limited to owned randomized fixture database names; they do not open application databases. CI also runs the original fail-closed proof runners and parser tests, which record HEAD, lock/source hashes and fixed-name outcome booleans without raw database output. Original scope documents are retained as historical acceptance evidence, not assertions that their former cross-repository workflows run here.

The 16 shared envelope vectors were established against Server `95070c0cff488e4984bd669d31bfdf348ec74aca`; the imported suite checks these fixed expected hashes/bytes on VM and Chrome. The legacy logout JSON goldens are preserved. This repository does not rerun the original live Server-source comparison and must not claim fresh Server interoperability proof. No visual screenshot goldens existed for this guarded preview.

## Deliberate limits

No authentication, cloud dispatch, editing, production store adapter, prepared-operation codec, journal, cross-tab single-writer guarantee, crash/quota acceptance, Safari/Firefox support, PWA/update/rescue acceptance or deployment is added. `main.dart` imports only Flutter widgets and the informational gate. Release compilation verifies a buildable preview, not release readiness.

Flutter is pinned to 3.44.8; cryptography 2.9.0 and flutter_lints 3.0.2 match the accepted resolution. Use the existing SDK/cache. No configuration or credential file is needed. Source LICENSE is preserved verbatim. The accepted source has no separate font license notices. Fonts are therefore deliberately not bundled. Existing theme family names resolve through Flutter system-font fallback; this preview is not final visual acceptance. Font licensing and final typography belong to a later bounded task.
