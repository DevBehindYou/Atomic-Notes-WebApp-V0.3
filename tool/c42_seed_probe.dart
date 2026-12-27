import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store_web.dart';

@JS('location.pathname')
external JSString get _pathname;

@JS('fetch')
external JSPromise<JSObject> _fetch(JSString url, JSObject init);

const _accountOwner = '00000000-0000-4000-8000-000000c42a01';
const _accountNoteId = '00000000-0000-4000-8000-000000c42b01';
const _externalEditId = '00000000-0000-4000-8000-000000c42005';
const _externalDeleteId = '00000000-0000-4000-8000-000000c42006';

Future<void> _post(String path, Map<String, Object?> payload) async {
  final headers = JSObject();
  headers.setProperty('Content-Type'.toJS, 'application/json'.toJS);
  final init = JSObject();
  init.setProperty('method'.toJS, 'POST'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  init.setProperty('headers'.toJS, headers);
  init.setProperty('body'.toJS, jsonEncode(payload).toJS);
  await _fetch(path.toJS, init).toDart;
}

Future<String> _snapshotDigest(LocalProfileNotesStore store) async {
  final snap = await store.readSnapshot();
  final summary = <String>[
    for (final r in snap.allRecords)
      '${r.id}|${r.updatedAt}|${r.contentSig}|${r.pinned}|${r.important}|${r.deleted}|${r.locked}',
  ]..sort();
  return summary.join('\n');
}

Future<void> _runSeed() async {
  // Seed a separate synthetic account profile.
  final account = await ProfileStore.open(
    const BrowserOwnerContext(owner: _accountOwner, epoch: 1),
  );
  try {
    await account.commit(await account.read(), <ProfileNote>[
      ProfileNote(
        id: _accountNoteId,
        createdAt: '2026-12-27T00:00:00.000Z',
        updatedAt: '2026-12-27T00:00:00.000Z',
        title: 'ACCOUNT-ONLY-C42',
        body: 'ACCOUNT-BODY-C42 #workshop',
        dirty: true,
      ),
    ]);
  } finally {
    account.close();
  }

  // Seed 100 mixed editable notes + 2 tombstones.
  final raw = await ProfileStore.open(
    const BrowserOwnerContext(
      owner: kLocalWorkspaceOwner,
      epoch: kLocalWorkspaceEpoch,
    ),
  );
  try {
    final notes = <ProfileNote>[];
    for (var i = 0; i < 100; i++) {
      final idx = i.toString().padLeft(3, '0');
      final isTodo = i % 3 == 0;
      final isWork = i == 5 || i == 6 || i == 7;
      final ts =
          '2026-12-27T00:${(i ~/ 60).toString().padLeft(2, '0')}:${(i % 60).toString().padLeft(2, '0')}.000Z';
      notes.add(
        ProfileNote(
          id: '00000000-0000-4000-8000-000000c42$idx',
          kind: isTodo ? NoteKind.todo : NoteKind.text,
          createdAt: ts,
          updatedAt: ts,
          title: i == 5
              ? 'Workshop agenda'
              : (i == 7
                  ? 'Homework plain'
                  : (i == 8 ? 'Link reference' : 'Corpus item $idx')),
          body: i == 5
              ? 'Planning #workshop café details'
              : (i == 6
                  ? 'External delete candidate #workshop'
                  : (i == 7
                      ? 'Contains homework word only'
                      : (i == 8
                          ? 'Docs https://example.test/guide/#workshop and [guide](https://example.test/guide?sort=#workshop)'
                          : 'Filler ' * 20))),
          items: isTodo
              ? <({String text, bool done})>[
                  (
                    text: i == 9 ? 'Todo target #specialpin' : 'Step $idx',
                    done: false,
                  ),
                ]
              : const <({String text, bool done})>[],
          pinned: i == 9 || i % 25 == 0,
          important: i == 9 || i % 20 == 0,
        ),
      );
      if (isWork) {
        // Keep exact expected flags predictable for #workshop check.
        notes[notes.length - 1] = ProfileNote(
          id: notes.last.id,
          kind: notes.last.kind,
          createdAt: ts,
          updatedAt: ts,
          title: notes.last.title,
          body: notes.last.body,
          items: notes.last.items,
          pinned: i == 5,
          important: i == 5,
        );
      }
    }
    // 2 tombstones, 2 locked sentinels, 1 unsupported oversized note.
    notes.addAll(<ProfileNote>[
      ProfileNote(
        id: '00000000-0000-4000-8000-000000c42901',
        createdAt: '2026-12-27T01:00:00.000Z',
        updatedAt: '2026-12-27T01:00:00.000Z',
        title: 'Deleted #workshop',
        body: 'TOMB-C42',
        deleted: true,
      ),
      ProfileNote(
        id: '00000000-0000-4000-8000-000000c42904',
        createdAt: '2026-12-27T01:00:00.000Z',
        updatedAt: '2026-12-27T01:00:00.000Z',
        title: 'Deleted two #workshop',
        body: 'TOMB-C42-2',
        deleted: true,
      ),
      ProfileNote(
        id: '00000000-0000-4000-8000-000000c42902',
        createdAt: '2026-12-27T01:00:00.000Z',
        updatedAt: '2026-12-27T01:00:00.000Z',
        title: 'LOCKED-C42-TAG',
        body: 'LOCKED-C42-BODY #workshop #secretc42',
        remoteProtected: true,
      ),
      ProfileNote(
        id: '00000000-0000-4000-8000-000000c42905',
        createdAt: '2026-12-27T01:00:00.000Z',
        updatedAt: '2026-12-27T01:00:00.000Z',
        title: 'LOCKED-C42-TAG-2',
        body: 'LOCKED-C42-BODY-2 #workshop #secretc42',
        remoteProtected: true,
      ),
      ProfileNote(
        id: '00000000-0000-4000-8000-000000c42903',
        createdAt: '2026-12-27T01:00:00.000Z',
        updatedAt: '2026-12-27T01:00:00.000Z',
        title: 'U' * (kLocalMaxTitleLength + 12),
        body: 'UNSUP-C42 #workshop #secretc42',
      ),
    ]);
    await raw.commit(await raw.read(), notes);
  } finally {
    raw.close();
  }

  final local = await LocalProfileNotesStore.open();
  try {
    await _post('/probe-done?role=seed', <String, Object?>{
      'ok': true,
      'digest': await _snapshotDigest(local),
      'editableCount': 100,
    });
  } finally {
    local.close();
  }
}

Future<void> _runSnapshot() async {
  final local = await LocalProfileNotesStore.open();
  try {
    await _post('/probe-done?role=snapshot', <String, Object?>{
      'ok': true,
      'digest': await _snapshotDigest(local),
    });
  } finally {
    local.close();
  }
}

Future<void> _runExternalTabUpdate() async {
  final local = await LocalProfileNotesStore.open();
  try {
    final snap = await local.readSnapshot();
    final editTarget = snap.byId(_externalEditId)!;
    final deleteTarget = snap.byId(_externalDeleteId)!;
    await local.updateNote(
      expected: editTarget,
      draft: LocalNoteDraft(
        id: editTarget.id,
        kind: editTarget.kind,
        title: 'Workshop renamed externally',
        body: 'Updated #workshop body from tab B',
        pinned: true,
        important: true,
      ),
    );
    await local.deleteNote(expected: deleteTarget);
    await _post('/probe-done?role=external', <String, Object?>{'ok': true});
  } finally {
    local.close();
  }
}

Future<void> main() async {
  try {
    switch (_pathname.toDart) {
      case '/seed':
        await _runSeed();
      case '/snapshot':
        await _runSnapshot();
      case '/external':
        await _runExternalTabUpdate();
      default:
        await _post('/probe-done?role=unknown', <String, Object?>{'ok': false});
    }
  } catch (error) {
    await _post('/probe-done?role=error', <String, Object?>{
      'ok': false,
      'type': error.runtimeType.toString(),
    });
  }
}
