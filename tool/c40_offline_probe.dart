import 'dart:async';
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

@JS('eval')
external JSAny? _jsEval(JSString code);

const _localOwner = 'c40-proof-local-workspace:v1:device-only';
const _localCtx = BrowserOwnerContext(owner: _localOwner, epoch: 1);
const _accountOwner = '00000000-0000-4000-8000-000000c40a01';
const _accountCtx = BrowserOwnerContext(owner: _accountOwner, epoch: 1);

const _textId = '00000000-0000-4000-8000-000000c40011';
const _todoId = '00000000-0000-4000-8000-000000c40012';
const _deletedId = '00000000-0000-4000-8000-000000c40013';
const _lockedId = '00000000-0000-4000-8000-000000c40014';
const _unsupportedId = '00000000-0000-4000-8000-000000c40015';
const _conflictId = '00000000-0000-4000-8000-000000c40016';
const _copyId = '00000000-0000-4000-8000-000000c40017';
const _retryId = '00000000-0000-4000-8000-000000c40018';
const _accountNoteId = '00000000-0000-4000-8000-000000c40b01';
const _ts = '2026-12-27T00:00:00.000Z';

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

Future<void> _signal(String name) async {
  final init = JSObject();
  init.setProperty('method'.toJS, 'POST'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  await _fetch('/signal?name=${Uri.encodeQueryComponent(name)}'.toJS, init)
      .toDart;
}

Future<void> _waitBarrier(String name) async {
  final init = JSObject();
  init.setProperty('method'.toJS, 'GET'.toJS);
  init.setProperty('cache'.toJS, 'no-store'.toJS);
  await _fetch('/wait?name=${Uri.encodeQueryComponent(name)}'.toJS, init)
      .toDart;
}

Future<bool> _verifyPersistedState() async {
  final localStore = await LocalProfileNotesStore.open(context: _localCtx);
  final accountStore = await ProfileStore.open(_accountCtx);
  try {
    final snap = await localStore.readSnapshot();
    final visibleIds = snap.visibleNotes.map((n) => n.id).toSet();
    final text = snap.byId(_textId);
    final todo = snap.byId(_todoId);
    final deleted = snap.byId(_deletedId);
    final locked = snap.byId(_lockedId);
    final unsupported = snap.byId(_unsupportedId);

    final acctSnap = await accountStore.read();
    final acctNote = acctSnap.notes[_accountNoteId];

    final checklistOk = todo != null &&
        !todo.deleted &&
        todo.items.length == 2 &&
        todo.items[0].text == 'Pack cable' &&
        !todo.items[0].done &&
        todo.items[1].text == 'Check battery' &&
        todo.items[1].done;

    final lockedOk = locked != null &&
        locked.locked &&
        locked.title.isEmpty &&
        locked.body.isEmpty &&
        locked.items.isEmpty;

    final unsupportedOk = unsupported != null &&
        unsupported.unsupported &&
        !unsupported.isEditable &&
        unsupported.title.length == kLocalMaxTitleLength + 12;

    final accountOk = acctSnap.notes.length == 1 &&
        acctNote != null &&
        acctNote.body == 'Account-only synthetic note' &&
        acctNote.dirty;

    return text != null &&
        text.title == 'Offline text edited' &&
        text.body == 'Durable local content' &&
        text.important &&
        checklistOk &&
        deleted != null &&
        deleted.deleted &&
        !visibleIds.contains(_deletedId) &&
        visibleIds.contains(_textId) &&
        visibleIds.contains(_todoId) &&
        lockedOk &&
        unsupportedOk &&
        accountOk;
  } finally {
    localStore.close();
    accountStore.close();
  }
}

Future<void> _runSeed() async {
  // Seed a separate synthetic signed-in account ProfileStore first.
  final accountStore = await ProfileStore.open(_accountCtx);
  try {
    final before = await accountStore.read();
    await accountStore.commit(before, <ProfileNote>[
      ProfileNote(
        id: _accountNoteId,
        createdAt: _ts,
        updatedAt: _ts,
        title: 'Account synthetic',
        body: 'Account-only synthetic note',
        dirty: true,
      ),
    ]);
  } finally {
    accountStore.close();
  }

  // Seed locked + unsupported rows via raw ProfileStore on local namespace.
  final rawLocal = await ProfileStore.open(_localCtx);
  try {
    await rawLocal.commit(await rawLocal.read(), <ProfileNote>[
      ProfileNote(
        id: _lockedId,
        createdAt: _ts,
        updatedAt: _ts,
        title: 'LOCKED-SENTINEL-TITLE',
        body: 'LOCKED-SENTINEL-BODY',
        remoteProtected: true,
      ),
      ProfileNote(
        id: _unsupportedId,
        createdAt: _ts,
        updatedAt: _ts,
        title: 'U' * (kLocalMaxTitleLength + 12),
        body: 'Preserve unsupported record verbatim',
      ),
    ]);
  } finally {
    rawLocal.close();
  }

  final localStore = await LocalProfileNotesStore.open(context: _localCtx);
  try {
    await localStore.createNote(
      LocalNoteDraft(
        id: _textId,
        kind: NoteKind.text,
        title: 'Offline text',
        body: 'Initial content',
        important: true,
      ),
    );
    await localStore.createNote(
      LocalNoteDraft(
        id: _todoId,
        kind: NoteKind.todo,
        title: 'Offline checklist',
        body: 'Checklist context',
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'Pack cable', done: false),
          LocalTodoItem(text: 'Check battery', done: true),
        ],
      ),
    );
    await localStore.createNote(
      LocalNoteDraft(
        id: _deletedId,
        kind: NoteKind.text,
        title: 'Delete me',
        body: 'Will become a tombstone',
      ),
    );
    final loaded = await localStore.readSnapshot();
    await localStore.updateNote(
      expected: loaded.byId(_textId)!,
      draft: LocalNoteDraft(
        id: _textId,
        kind: NoteKind.text,
        title: 'Offline text edited',
        body: 'Durable local content',
        important: true,
      ),
    );
    await localStore.deleteNote(expected: loaded.byId(_deletedId)!);

    // Confirm locked and unsupported records reject mutation directly.
    var lockedRejected = false;
    try {
      await localStore.deleteNote(expected: loaded.byId(_lockedId)!);
    } on LocalStoreException catch (e) {
      lockedRejected = e.code == LocalStoreFailure.locked;
    }
    var unsupportedRejected = false;
    try {
      await localStore.deleteNote(expected: loaded.byId(_unsupportedId)!);
    } on LocalStoreException catch (e) {
      unsupportedRejected = e.code == LocalStoreFailure.unsupported;
    }

    // Confirm duplicate create fails with conflict (never duplicates rows).
    var dupCreateRejected = false;
    try {
      await localStore.createNote(
        LocalNoteDraft(
          id: _textId,
          kind: NoteKind.text,
          title: 'Duplicate attempt',
          body: 'Should fail',
        ),
      );
    } on LocalStoreException catch (e) {
      dupCreateRejected = e.code == LocalStoreFailure.conflict;
    }

    await _post('/event?role=seed', <String, Object?>{
      'ok': await _verifyPersistedState() &&
          lockedRejected &&
          unsupportedRejected &&
          dupCreateRejected,
      'lockedRejected': lockedRejected,
      'unsupportedRejected': unsupportedRejected,
      'dupCreateRejected': dupCreateRejected,
    });
  } finally {
    localStore.close();
  }
}

Future<void> _runReload() async {
  await _post('/event?role=reload', <String, Object?>{
    'ok': await _verifyPersistedState(),
  });
}

Future<void> _runRestart() async {
  await _post('/event?role=restart', <String, Object?>{
    'ok': await _verifyPersistedState(),
  });
}

Future<void> _runTabA() async {
  final store = await LocalProfileNotesStore.open(context: _localCtx);
  try {
    await store.createNote(
      LocalNoteDraft(
        id: _conflictId,
        kind: NoteKind.text,
        title: 'Shared note',
        body: 'v1',
      ),
    );
    final v1 = (await store.readSnapshot()).byId(_conflictId)!;
    await _signal('tab-a-seeded');
    await _waitBarrier('tab-b-wrote-v2');

    // Stale save and stale delete must both fail with conflict.
    var staleSaveConflict = false;
    try {
      await store.updateNote(
        expected: v1,
        draft: LocalNoteDraft(
          id: _conflictId,
          kind: NoteKind.text,
          title: 'Shared note',
          body: 'stale tab A edit',
        ),
      );
    } on LocalStoreException catch (e) {
      staleSaveConflict = e.code == LocalStoreFailure.conflict;
    }
    var staleDeleteConflict = false;
    try {
      await store.deleteNote(expected: v1);
    } on LocalStoreException catch (e) {
      staleDeleteConflict = e.code == LocalStoreFailure.conflict;
    }
    final afterRefusals = (await store.readSnapshot()).byId(_conflictId);
    final v2Preserved =
        afterRefusals != null && afterRefusals.body == 'v2 from tab B';

    await _signal('tab-a-stale-checked');
    await _waitBarrier('tab-b-deleted');

    // Attempting to save over a tombstone must fail with deletedOrMissing.
    var resurrectRefused = false;
    try {
      await store.updateNote(
        expected: afterRefusals!,
        draft: LocalNoteDraft(
          id: _conflictId,
          kind: NoteKind.text,
          title: 'Resurrect attempt',
          body: 'nope',
        ),
      );
    } on LocalStoreException catch (e) {
      resurrectRefused = e.code == LocalStoreFailure.deletedOrMissing;
    }

    // Save as copy with a new UUID succeeds cleanly without disturbing tombstone.
    await store.createNote(
      LocalNoteDraft(
        id: _copyId,
        kind: NoteKind.text,
        title: 'Shared note copy',
        body: 'stale tab A edit',
      ),
    );
    final finalSnap = await store.readSnapshot();
    final copyOk = finalSnap.byId(_conflictId)?.deleted == true &&
        finalSnap.byId(_copyId)?.body == 'stale tab A edit';

    await _signal('tab-a-done');
    await _post('/event?role=tab-a', <String, Object?>{
      'ok': staleSaveConflict &&
          staleDeleteConflict &&
          v2Preserved &&
          resurrectRefused &&
          copyOk,
      'staleSaveConflict': staleSaveConflict,
      'staleDeleteConflict': staleDeleteConflict,
      'v2Preserved': v2Preserved,
      'resurrectRefused': resurrectRefused,
      'copyOk': copyOk,
    });
  } finally {
    store.close();
  }
}

Future<void> _runTabB() async {
  final store = await LocalProfileNotesStore.open(context: _localCtx);
  try {
    await _waitBarrier('tab-a-seeded');
    final v1 = (await store.readSnapshot()).byId(_conflictId)!;
    final afterV2 = await store.updateNote(
      expected: v1,
      draft: LocalNoteDraft(
        id: _conflictId,
        kind: NoteKind.text,
        title: 'Shared note',
        body: 'v2 from tab B',
      ),
    );
    await _signal('tab-b-wrote-v2');
    await _waitBarrier('tab-a-stale-checked');
    await store.deleteNote(expected: afterV2.byId(_conflictId)!);
    await _signal('tab-b-deleted');
    await _waitBarrier('tab-a-done');
    await _post('/event?role=tab-b', <String, Object?>{'ok': true});
  } finally {
    store.close();
  }
}

Future<void> _runStorageFault() async {
  final targetDb = ProfileStore.databaseName(_localOwner);
  final store = await LocalProfileNotesStore.open(context: _localCtx);
  try {
    final beforeCount = (await store.readSnapshot()).visibleNotes.length;
    // Inject a one-shot transaction abort strictly on our owned local DB.
    _jsEval(
      '''
      (() => {
        const target = "$targetDb";
        const origPut = IDBObjectStore.prototype.put;
        window.__c40OrigPut = origPut;
        window.__c40FaultFired = false;
        IDBObjectStore.prototype.put = function(value, key) {
          if (!window.__c40FaultFired && this.transaction && this.transaction.db && this.transaction.db.name === target) {
            window.__c40FaultFired = true;
            this.transaction.abort();
            return origPut.call(this, value, key);
          }
          return origPut.call(this, value, key);
        };
      })();
      '''
          .toJS,
    );

    var faultCaught = false;
    try {
      await store.createNote(
        LocalNoteDraft(
          id: _retryId,
          kind: NoteKind.text,
          title: 'Retry after abort',
          body: 'Should not report false success',
        ),
      );
    } on LocalStoreException catch (e) {
      faultCaught = e.code == LocalStoreFailure.storageError;
    } finally {
      _jsEval(
        '''
        (() => {
          if (window.__c40OrigPut) {
            IDBObjectStore.prototype.put = window.__c40OrigPut;
            delete window.__c40OrigPut;
          }
        })();
        '''
            .toJS,
      );
    }

    final afterAbort = await store.readSnapshot();
    final untouchedAfterAbort = afterAbort.visibleNotes.length == beforeCount &&
        afterAbort.byId(_retryId) == null;

    // Retry with the exact same draft ID succeeds cleanly.
    await store.createNote(
      LocalNoteDraft(
        id: _retryId,
        kind: NoteKind.text,
        title: 'Retry after abort',
        body: 'Saved on retry',
      ),
    );
    final afterRetry = await store.readSnapshot();
    final retryOk = afterRetry.byId(_retryId)?.body == 'Saved on retry' &&
        afterRetry.visibleNotes.length == beforeCount + 1;

    await _post('/event?role=fault', <String, Object?>{
      'ok': faultCaught && untouchedAfterAbort && retryOk,
      'faultCaught': faultCaught,
      'untouchedAfterAbort': untouchedAfterAbort,
      'retryOk': retryOk,
    });
  } finally {
    store.close();
  }
}

Future<void> main() async {
  try {
    switch (_pathname.toDart) {
      case '/seed':
        await _runSeed();
      case '/reload':
        await _runReload();
      case '/restart':
        await _runRestart();
      case '/tab-a':
        await _runTabA();
      case '/tab-b':
        await _runTabB();
      case '/fault':
        await _runStorageFault();
      default:
        await _post('/event?role=unknown', <String, Object?>{'ok': false});
    }
  } catch (error) {
    await _post('/event?role=error', <String, Object?>{
      'ok': false,
      'type': error.runtimeType.toString(),
    });
  }
}
