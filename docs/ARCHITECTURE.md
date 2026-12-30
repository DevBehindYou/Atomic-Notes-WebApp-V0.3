# Architecture for the next browser client

## Decisions

The planned WebApp uses Next.js with React and TypeScript, Node.js tooling and Tailwind CSS. Keep the existing WebApp repository and the separate WebApp Server gateway. Reuse Server as the authority for authentication, sync, entitlement and economy rules.

Browser → same-origin gateway → central Server → existing database and Drive integration.

## Boundaries

- Render note content in the browser. Keep private notes, account data, tokens and encryption material out of prerendered HTML, analytics, shared caches and logs.
- Retain owner-scoped IndexedDB profiles, immutable retries and explicit conflict handling. Inspect the archived store and test vectors before deciding how to open any existing profile.
- Never wipe an older browser database on schema mismatch. Stop writes and provide recovery guidance. A migration needs a verified restorable preimage and a rollback rehearsal.
- Keep browser session handling in the gateway. No direct database connection or privileged service credentials in the frontend. The pilot is disabled by default.
- Android and WebApp must interoperate on mixed documents, checkbox state, important and pinned flags, tombstones, attachment limits, note ownership and encrypted record formats.

## Open decisions

Choose the editor, IndexedDB wrapper, state library and worker model only after prototyping format round-trips, multilingual composition, memory use and offline behavior. No new backend or database is planned.
