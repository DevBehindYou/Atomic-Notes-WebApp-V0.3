import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store_web.dart';

@JS('fetch')
external JSPromise<JSObject> _fetch(JSString url, JSObject init);

Future<void> _post(Map<String, Object?> payload) async {
  final headers = JSObject();
  headers.setProperty('Content-Type'.toJS, 'application/json'.toJS);
  final init = JSObject();
  init.setProperty('method'.toJS, 'POST'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  init.setProperty('headers'.toJS, headers);
  init.setProperty('body'.toJS, jsonEncode(payload).toJS);
  await _fetch('/seed-done'.toJS, init).toDart;
}

Future<void> main() async {
  try {
    final store = await LocalProfileNotesStore.open();
    try {
      for (var i = 0; i < 12; i++) {
        final idx = i.toString().padLeft(2, '0');
        await store.createNote(
          LocalNoteDraft(
            id: '00000000-0000-4000-8000-000000c410$idx',
            kind: NoteKind.text,
            title: 'Seeded note $idx',
            body: 'Seeded body $idx',
          ),
        );
      }
    } finally {
      store.close();
    }
    // Seed one locked sentinel directly via ProfileStore on the same local namespace.
    final raw = await ProfileStore.open(
      const BrowserOwnerContext(
        owner: kLocalWorkspaceOwner,
        epoch: kLocalWorkspaceEpoch,
      ),
    );
    try {
      await raw.commit(await raw.read(), <ProfileNote>[
        ProfileNote(
          id: '00000000-0000-4000-8000-000000c41999',
          createdAt: '2026-12-27T00:00:00.000Z',
          updatedAt: '2026-12-27T02:00:00.000Z',
          title: 'LOCKED-SENTINEL-C41',
          body: 'LOCKED-SENTINEL-BODY-C41',
          remoteProtected: true,
        ),
      ]);
    } finally {
      raw.close();
    }
    await _post(<String, Object?>{'ok': true});
  } catch (error) {
    await _post(<String, Object?>{
      'ok': false,
      'type': error.runtimeType.toString(),
    });
  }
}
