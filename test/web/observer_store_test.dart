@TestOn('browser')
library;

import 'dart:convert';
import 'package:atomic_notes_webapp/platform/local_note_rich_controller.dart' show countLocalGraphemes;
import 'dart:js_interop';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind, newId;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store_web.dart';
import 'package:flutter_test/flutter_test.dart';

@JS('eval')
external JSPromise<JSAny?> _evalPromise(JSString code);

Future<void> _deleteDb(String name) async {
  await _evalPromise(
    'new Promise((ok, fail)=>{const req=indexedDB.deleteDatabase("$name");req.onsuccess=ok;req.onerror=req.onblocked=fail;})'
        .toJS,
  ).toDart;
}

void main() {
  final dbs = <String>[];

  tearDown(() async {
    for (final db in dbs.reversed) {
      await _deleteDb(db);
    }
    dbs.clear();
  });

  test('local store persists create, edit, tombstone delete, and reopen',
      () async {
    final owner = 'c40-local-test-${newId()}';
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    dbs.add(ProfileStore.databaseName(owner));

    final store = await LocalProfileNotesStore.open(context: ctx);
    final textId = newId();
    final todoId = newId();
    try {
      await store.createNote(
        LocalNoteDraft(
          id: textId,
          kind: NoteKind.text,
          title: 'Local text',
          body: 'Durable body',
          important: true,
        ),
      );
      await store.createNote(
        LocalNoteDraft(
          id: todoId,
          kind: NoteKind.todo,
          title: 'Local checklist',
          body: 'Notes',
          items: const <LocalTodoItem>[
            LocalTodoItem(text: 'First', done: false),
            LocalTodoItem(text: 'Second', done: true),
          ],
        ),
      );

      final snap = await store.readSnapshot();
      expect(snap.visibleNotes, hasLength(2));
      final loadedText = snap.byId(textId)!;
      await store.updateNote(
        expected: loadedText,
        draft: LocalNoteDraft(
          id: textId,
          kind: NoteKind.text,
          title: 'Local text edited',
          body: 'Updated durable body',
          important: true,
        ),
      );
      await store.deleteNote(expected: snap.byId(todoId)!);
    } finally {
      store.close();
    }

    final reopened = await LocalProfileNotesStore.open(context: ctx);
    try {
      final snap = await reopened.readSnapshot();
      expect(snap.visibleNotes.map((n) => n.id).toList(), <String>[textId]);
      expect(snap.byId(textId)!.title, 'Local text edited');
      expect(snap.byId(textId)!.body, 'Updated durable body');
      expect(snap.byId(textId)!.important, isTrue);
      // Tombstone stays persisted durably and hidden from visible list.
      expect(snap.byId(todoId)!.deleted, isTrue);
    } finally {
      reopened.close();
    }
  });

  test('namespace stays strictly isolated from signed-in account ProfileStore',
      () async {
    final localOwner = 'c40-local-iso-${newId()}';
    final accountOwner = newId();
    dbs.add(ProfileStore.databaseName(localOwner));
    dbs.add(ProfileStore.databaseName(accountOwner));
    expect(
      ProfileStore.databaseName(localOwner),
      isNot(ProfileStore.databaseName(accountOwner)),
    );
    expect(
      LocalProfileNotesStore.localDatabaseName,
      isNot(ProfileStore.databaseName(accountOwner)),
    );

    final accountStore = await ProfileStore.open(
      BrowserOwnerContext(owner: accountOwner, epoch: 1),
    );
    final localStore = await LocalProfileNotesStore.open(
      context: BrowserOwnerContext(owner: localOwner, epoch: 1),
    );
    try {
      final acctNoteId = newId();
      final localNoteId = newId();
      const ts = '2026-12-27T00:00:00.000Z';
      final acctBefore = await accountStore.read();
      await accountStore.commit(acctBefore, <ProfileNote>[
        ProfileNote(
          id: acctNoteId,
          createdAt: ts,
          updatedAt: ts,
          title: 'Account note',
          body: 'Private account body',
          dirty: true,
        ),
      ]);
      await localStore.createNote(
        LocalNoteDraft(
          id: localNoteId,
          kind: NoteKind.text,
          title: 'Device-only note',
          body: 'Local body',
        ),
      );

      final localSnap = await localStore.readSnapshot();
      expect(localSnap.visibleNotes.map((n) => n.id).toList(), [localNoteId]);
      final acctSnap = await accountStore.read();
      expect(acctSnap.notes.keys.toList(), [acctNoteId]);
      expect(acctSnap.notes[acctNoteId]!.body, 'Private account body');
      expect(acctSnap.notes[acctNoteId]!.dirty, isTrue);
    } finally {
      localStore.close();
      accountStore.close();
    }
  });

  test('stale save and stale delete fail cleanly across two connections',
      () async {
    final owner = 'c40-local-conflict-${newId()}';
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    dbs.add(ProfileStore.databaseName(owner));

    final tabA = await LocalProfileNotesStore.open(context: ctx);
    final tabB = await LocalProfileNotesStore.open(context: ctx);
    final id = newId();
    try {
      await tabA.createNote(
        LocalNoteDraft(
          id: id,
          kind: NoteKind.text,
          title: 'Original',
          body: 'v1',
        ),
      );
      final readA = (await tabA.readSnapshot()).byId(id)!;
      final readB = (await tabB.readSnapshot()).byId(id)!;

      // Tab B saves v2 first.
      await tabB.updateNote(
        expected: readB,
        draft: LocalNoteDraft(
          id: id,
          kind: NoteKind.text,
          title: 'Original',
          body: 'v2 from Tab B',
        ),
      );

      // Tab A stale save and stale delete must both fail with conflict.
      await expectLater(
        tabA.updateNote(
          expected: readA,
          draft: LocalNoteDraft(
            id: id,
            kind: NoteKind.text,
            title: 'Original',
            body: 'stale v2 from Tab A',
          ),
        ),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.conflict,
          ),
        ),
      );
      await expectLater(
        tabA.deleteNote(expected: readA),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.conflict,
          ),
        ),
      );

      // Tab B deletes cleanly; stale edit from Tab A must not resurrect tombstone.
      final v2 = (await tabB.readSnapshot()).byId(id)!;
      await tabB.deleteNote(expected: v2);
      await expectLater(
        tabA.updateNote(
          expected: v2,
          draft: LocalNoteDraft(
            id: id,
            kind: NoteKind.text,
            title: 'Attempted resurrect',
            body: 'nope',
          ),
        ),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.deletedOrMissing,
          ),
        ),
      );
      final finalSnap = await tabB.readSnapshot();
      expect(finalSnap.visibleNotes, isEmpty);
      expect(finalSnap.byId(id)!.deleted, isTrue);
    } finally {
      tabA.close();
      tabB.close();
    }
  });

  test('locked note strips content at adapter boundary and refuses mutation',
      () async {
    final owner = 'c40-local-locked-${newId()}';
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    dbs.add(ProfileStore.databaseName(owner));

    final rawStore = await ProfileStore.open(ctx);
    final lockedId = newId();
    final sealedId = newId();
    const ts = '2026-12-27T00:00:00.000Z';
    try {
      await rawStore.commit(await rawStore.read(), <ProfileNote>[
        ProfileNote(
          id: lockedId,
          createdAt: ts,
          updatedAt: ts,
          title: 'HIDDEN-REMOTE-TITLE',
          body: 'HIDDEN-REMOTE-BODY',
          remoteProtected: true,
        ),
        ProfileNote(
          id: sealedId,
          createdAt: ts,
          updatedAt: ts,
          payload: 'c2VhbGVkLXBheWxvYWQ=',
        ),
      ]);
    } finally {
      rawStore.close();
    }

    final localStore = await LocalProfileNotesStore.open(context: ctx);
    try {
      final snap = await localStore.readSnapshot();
      final locked = snap.byId(lockedId)!;
      final sealed = snap.byId(sealedId)!;
      expect(locked.locked, isTrue);
      expect(locked.title, isEmpty);
      expect(locked.body, isEmpty);
      expect(locked.items, isEmpty);
      expect(sealed.locked, isTrue);
      await expectLater(
        localStore.updateNote(
          expected: locked,
          draft: LocalNoteDraft(
            id: lockedId,
            kind: NoteKind.text,
            title: 'overwrite',
            body: 'nope',
          ),
        ),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.locked,
          ),
        ),
      );
      await expectLater(
        localStore.deleteNote(expected: sealed),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.locked,
          ),
        ),
      );
      // Closed handle rejects subsequent operations without silent fallback.
      localStore.close();
      await expectLater(
        localStore.readSnapshot(),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.closed,
          ),
        ),
      );
    } finally {
      localStore.close();
    }
  });

  test(
      'C43 validated todo->text conversion persists, rejects invalid kind changes, and guards concurrent writes',
      () async {
    final owner = 'c43-local-convert-${newId()}';
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    dbs.add(ProfileStore.databaseName(owner));

    final tabA = await LocalProfileNotesStore.open(context: ctx);
    final tabB = await LocalProfileNotesStore.open(context: ctx);
    final id = newId();
    try {
      await tabA.createNote(
        LocalNoteDraft(
          id: id,
          kind: NoteKind.todo,
          title: 'Convertible list',
          body: '',
          items: const <LocalTodoItem>[
            LocalTodoItem(text: 'First task', done: true),
            LocalTodoItem(text: 'Second task', done: false),
          ],
          pinned: true,
          important: true,
        ),
      );
      final snapA = (await tabA.readSnapshot()).byId(id)!;
      final snapB = (await tabB.readSnapshot()).byId(id)!;

      // Reject unencoded todo -> plain text conversion.
      await expectLater(
        tabA.updateNote(
          expected: snapA,
          draft: LocalNoteDraft(
            id: id,
            kind: NoteKind.text,
            title: 'Convertible list',
            body: 'Unencoded plain text',
          ),
        ),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.invalidDraft,
          ),
        ),
      );

      // Validated rich-document:v2 conversion succeeds and keeps metadata.
      final doc = LocalNoteDocument.fromRecord(snapA);
      doc.addTag('Mixed');
      doc.toggleLineChecklist(1);
      final convertedDraft = doc.toDraft(
        id: id,
        title: snapA.title,
        pinned: snapA.pinned,
        important: snapA.important,
      );
      expect(convertedDraft.kind, NoteKind.text);
      final after = await tabA.updateNote(
        expected: snapA,
        draft: convertedDraft,
      );
      final converted = after.byId(id)!;
      expect(converted.kind, NoteKind.text);
      expect(converted.pinned, isTrue);
      expect(converted.important, isTrue);
      expect(converted.items.single.text, kLocalRichFormatMarker);

      // Concurrent stale conversion from Tab B fails with conflict.
      await expectLater(
        tabB.updateNote(
          expected: snapB,
          draft: convertedDraft,
        ),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.conflict,
          ),
        ),
      );

      // Reject text -> todo downgrade.
      await expectLater(
        tabA.updateNote(
          expected: converted,
          draft: LocalNoteDraft(
            id: id,
            kind: NoteKind.todo,
            title: converted.title,
            body: '',
            items: const <LocalTodoItem>[LocalTodoItem(text: 'Task')],
          ),
        ),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.invalidDraft,
          ),
        ),
      );

      // Delete wins over stale edit/conversion.
      await tabA.deleteNote(expected: converted);
      await expectLater(
        tabB.updateNote(expected: converted, draft: convertedDraft),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.deletedOrMissing,
          ),
        ),
      );
    } finally {
      tabA.close();
      tabB.close();
    }
  });

  test('C43 malformed rich-document:v3 stays unsupported and read-only',
      () async {
    final owner = 'c43-local-malformed-${newId()}';
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    dbs.add(ProfileStore.databaseName(owner));

    final raw = await ProfileStore.open(ctx);
    final futureId = newId();
    const ts = '2026-12-27T00:00:00.000Z';
    try {
      await raw.commit(await raw.read(), <ProfileNote>[
        ProfileNote(
          id: futureId,
          createdAt: ts,
          updatedAt: ts,
          kind: NoteKind.text,
          title: 'Future doc',
          body: jsonEncode(<String, Object>{
            'v': 3,
            'tags': <String>[],
            'blocks': <Object>[],
          }),
          items: const <({String text, bool done})>[
            (text: 'atomic-notes:rich-document:v3', done: false),
          ],
        ),
      ]);
    } finally {
      raw.close();
    }

    final store = await LocalProfileNotesStore.open(context: ctx);
    try {
      final rec = (await store.readSnapshot()).byId(futureId)!;
      expect(rec.unsupported, isTrue);
      await expectLater(
        store.updateNote(
          expected: rec,
          draft: LocalNoteDraft(
            id: futureId,
            kind: NoteKind.text,
            title: 'Overwrite',
            body: 'plain',
          ),
        ),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.unsupported,
          ),
        ),
      );
    } finally {
      store.close();
    }
  });

  test(
      'R2 final checklist item converts to ordinary plain text with conflict/delete guards',
      () async {
    final owner = 'c43-r2-plain-${newId()}';
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    dbs.add(ProfileStore.databaseName(owner));
    final tabA = await LocalProfileNotesStore.open(context: ctx);
    final tabB = await LocalProfileNotesStore.open(context: ctx);
    final id = newId();
    try {
      final initial = (await tabA.createNote(
        LocalNoteDraft(
          id: id,
          kind: NoteKind.todo,
          title: 'Synthetic',
          body: '',
          items: const <LocalTodoItem>[
            LocalTodoItem(text: 'Last task', done: true),
          ],
          pinned: true,
          important: true,
        ),
      ))
          .byId(id)!;
      final staleSnap = (await tabB.readSnapshot()).byId(id)!;

      final doc = LocalNoteDocument.fromRecord(initial);
      doc.toggleLineChecklist(0);
      final draft = doc.toDraft(
        id: id,
        title: initial.title,
        pinned: initial.pinned,
        important: initial.important,
      );
      expect(draft.kind, NoteKind.text);
      expect(draft.items, isEmpty);
      expect(draft.convertedFromTodo, isTrue);

      await tabA.updateNote(expected: initial, draft: draft);
      final reloaded = (await tabA.readSnapshot()).byId(id)!;
      expect(reloaded.kind, NoteKind.text);
      expect(reloaded.items, isEmpty);
      expect(reloaded.pinned, isTrue);
      expect(reloaded.important, isTrue);
      expect(reloaded.unsupported, isFalse);
      final out = LocalNoteDocument.fromRecord(reloaded);
      expect(out.lines.single.text, 'Last task');
      expect(out.lines.single.isChecklist, isFalse);

      // Stale conversion from Tab B fails with conflict.
      await expectLater(
        tabB.updateNote(expected: staleSnap, draft: draft),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.conflict,
          ),
        ),
      );

      // Second edit succeeds.
      out.replaceText(0, 'Last task updated');
      final secondDraft = out.toDraft(
        id: id,
        title: reloaded.title,
        pinned: reloaded.pinned,
        important: reloaded.important,
      );
      final second = (await tabA.updateNote(
        expected: reloaded,
        draft: secondDraft,
      ))
          .byId(id)!;
      expect(second.body, 'Last task updated');

      // Delete wins over stale update.
      await tabA.deleteNote(expected: second);
      await expectLater(
        tabB.updateNote(expected: second, draft: secondDraft),
        throwsA(
          isA<LocalStoreException>().having(
            (e) => e.code,
            'code',
            LocalStoreFailure.deletedOrMissing,
          ),
        ),
      );
    } finally {
      tabA.close();
      tabB.close();
    }
  });

  test(
      'R3 Devanagari 14/15 grapheme tags succeed for create and conversion while 16 stays protected',
      () async {
    final owner = 'c43-r3-unicode-${newId()}';
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    dbs.add(ProfileStore.databaseName(owner));
    final store = await LocalProfileNotesStore.open(context: ctx);
    try {
      for (final count in <int>[14, 15]) {
        final tag = 'किं' * count;
        final todoId = newId();
        final initial = (await store.createNote(
          LocalNoteDraft(
            id: todoId,
            kind: NoteKind.todo,
            title: 'Conv $count',
            body: '',
            items: const <LocalTodoItem>[
              LocalTodoItem(text: 'Last task', done: true),
            ],
            pinned: true,
          ),
        ))
            .byId(todoId)!;
        final doc = LocalNoteDocument.fromRecord(initial);
        doc.toggleLineChecklist(0);
        doc.addTag(tag);
        final convDraft = doc.toDraft(
          id: todoId,
          title: initial.title,
          pinned: true,
          important: false,
        );
        await store.updateNote(expected: initial, draft: convDraft);
        final convOut = (await store.readSnapshot()).byId(todoId)!;
        expect(convOut.unsupported, isFalse);
        expect(convOut.pinned, isTrue);
        expect(LocalNoteDocument.fromRecord(convOut).tags, <String>[tag]);

        // Direct creation with same Unicode tag also succeeds.
        final directId = newId();
        final directDoc = LocalNoteDocument.empty()
          ..replaceText(0, 'Direct')
          ..addTag(tag);
        final direct = (await store.createNote(
          directDoc.toDraft(
            id: directId,
            title: 'Direct $count',
            pinned: false,
            important: false,
          ),
        ))
            .byId(directId)!;
        expect(direct.unsupported, isFalse);
        expect(LocalNoteDocument.fromRecord(direct).tags, <String>[tag]);
      }

      // Stored 16-grapheme rich tag remains unsupported/read-only.
      final raw = await ProfileStore.open(ctx);
      final badId = newId();
      const ts = '2026-12-27T00:00:00.000Z';
      try {
        await raw.commit(await raw.read(), <ProfileNote>[
          ProfileNote(
            id: badId,
            createdAt: ts,
            updatedAt: ts,
            kind: NoteKind.text,
            title: 'Bad tag',
            body: jsonEncode(<String, Object>{
              'v': 2,
              'tags': <String>['किं' * 16],
              'blocks': <Object>[],
            }),
            items: const <({String text, bool done})>[
              (text: kLocalRichFormatMarker, done: false),
            ],
          ),
        ]);
      } finally {
        raw.close();
      }
      final bad = (await store.readSnapshot()).byId(badId)!;
      expect(bad.unsupported, isTrue);
    } finally {
      store.close();
    }
  });
  for (final mode in ['all-prose', 'rich-control', 'multiscript']) {
    test('observer legacy conversion $mode', () async {
      final owner='observer-c43-${newId()}';
      final ctx=BrowserOwnerContext(owner: owner,epoch:1);
      dbs.add(ProfileStore.databaseName(owner));
      final id=newId();
      final store=await LocalProfileNotesStore.open(context:ctx);
      try {
        final initial=(await store.createNote(LocalNoteDraft(id:id,kind:NoteKind.todo,title:'Synthetic',body:'',items:const [LocalTodoItem(text:'Last task',done:true)],pinned:true))).byId(id)!;
        final doc=LocalNoteDocument.fromRecord(initial,graphemeCounter:countLocalGraphemes);
        doc.toggleLineChecklist(0);
        if(mode=='rich-control') doc.addTag('work');
        if(mode=='multiscript') {
          final tag='किं'*15;
          expect(countLocalGraphemes(tag),15);
          doc.addTag(tag);
        }
        final draft=doc.toDraft(id:id,title:initial.title,pinned:true,important:false);
        expect(draft.kind,NoteKind.text);
        expect(LocalNoteDocument.fromDraft(draft,graphemeCounter:countLocalGraphemes).isReadOnly,isFalse);
        print('mode=$mode markers=${draft.items.length} legacyGuard=${LocalNoteDocument.isValidTodoToTextConversion(expected:initial,draft:draft)}');
        await store.updateNote(expected:initial,draft:draft);
        final updated=(await store.readSnapshot()).byId(id)!;
        expect(updated.pinned,isTrue);
        expect(updated.unsupported,isFalse);
        final out=LocalNoteDocument.fromRecord(updated);
        expect(out.lines.single.text, 'Last task');
        expect(out.lines.single.isChecklist, isFalse);
        expect(out.tags,doc.tags);
      } finally {store.close();}
    });
  }

}
