import 'dart:js_interop';

import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';

@JS('location.pathname')
external JSString get _path;

@JS('location.replace')
external void _visit(JSString path);

// This probe is served only on loopback in a fresh browser profile.
Future<void> main() async {
  const owner = BrowserOwnerContext(owner: 'c31-reload-synthetic', epoch: 1);
  const id = '12345678-abcd-4321-aaaa-abcdef123456';
  const timestamp = '2026-01-02T03:04:05.678901Z';
  try {
    final db = await ProfileStore.open(owner);
    final snapshot = await db.read();
    if (_path.toDart == '/seed' && snapshot.notes.isEmpty) {
      await db.commit(snapshot, [
        ProfileNote(
            id: id,
            createdAt: timestamp,
            updatedAt: timestamp,
            body: 'synthetic',
            important: true,
            dirty: true),
      ]);
      db.close();
      _visit('/reopen'.toJS);
      return;
    }
    db.close();
    final saved = snapshot.notes[id];
    if (_path.toDart == '/reopen' &&
        saved != null &&
        saved.updatedAt == timestamp &&
        saved.dirty &&
        saved.important &&
        saved.body == 'synthetic') {
      _visit('/pass'.toJS);
      return;
    }
  } catch (_) {
    // Only report pass or fail. Never report browser content or record values.
  }
  _visit('/fail'.toJS);
}
