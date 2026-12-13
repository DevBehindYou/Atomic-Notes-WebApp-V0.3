@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:atomic_notes_webapp/database/note.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:flutter_test/flutter_test.dart';

const instant = '2026-01-02T03:04:05.678901Z';

ProfileNote note(int n, {String body = '', bool deleted = false}) =>
    ProfileNote(
      id: '00000000-0000-0000-0000-${n.toString().padLeft(12, '0')}',
      createdAt: instant,
      updatedAt: instant,
      body: body,
      deleted: deleted,
      important: true,
      pinned: true,
      dirty: true,
      serverVersion: 3,
      syncedSig: 'synthetic',
    );

Matcher failure(BrowserRecordFailure code) =>
    isA<BrowserRecordException>().having((e) => e.code, 'code', code);
JSAny? js(String code) => globalContext.callMethod('eval'.toJS, code.toJS);

void main() {
  final run = DateTime.now().microsecondsSinceEpoch.toString();
  BrowserOwnerContext owner(String name, [int epoch = 1]) =>
      BrowserOwnerContext(owner: 'c31-$run-$name', epoch: epoch);
  Future<ProfileStore> open(String name, [int epoch = 1]) async {
    final db = await ProfileStore.open(owner(name, epoch));
    addTearDown(db.close);
    return db;
  }

  test(
      'portable bytes preserve precision, rich data, tombstones and sealed metadata',
      () async {
    final store = await open('roundtrip');
    const sealed = 'opaque-box';
    final records = [
      note(1, body: r'{"type":"rich","tags":["a"],"lines":["b"]}'),
      note(2, deleted: true),
      ProfileNote(
          id: note(3).id,
          createdAt: instant,
          updatedAt: instant,
          kind: NoteKind.todo,
          items: [(text: 'complete', done: true), (text: 'next', done: false)]),
      ProfileNote(
          id: note(4).id,
          createdAt: instant,
          updatedAt: instant,
          payload: sealed),
    ];
    final result = await store.commit(await store.read(), records);
    store.close();
    final actual = await (await open('roundtrip')).read();
    expect(actual.notes.length, 4);
    for (final input in records) {
      final output = actual.notes[input.id]!;
      final portable = jsonEncode(input.toPortable());
      expect(jsonEncode(output.toPortable()), portable);
      final restored = ProfileNote.fromPortable(
          jsonDecode(portable) as Map<String, dynamic>);
      expect(jsonEncode(restored.toPortable()), portable);
      expect(restored.dirty, false);
      expect(restored.serverVersion, 0);
      expect(restored.syncedSig, '');
      expect(output.dirty, input.dirty);
      expect(output.serverVersion, input.serverVersion);
      expect(output.syncedSig, input.syncedSig);
    }
    expect(result.notes[note(4).id]!.toPortable()['encV'], 1);
    expect(actual.notes[note(2).id]!.deleted, true);
    expect(() => actual.notes.clear(), throwsUnsupportedError);
    expect(
        () => actual.notes[note(3).id]!.items.clear(), throwsUnsupportedError);
  });

  test('invalid records fail closed without content in errors', () {
    final valid = note(1, body: 'private').toPortable();
    for (final patch in <Map<String, Object>>[
      {'encV': 1, 'payload': 'private'},
      {'payload': 'private'},
      {'id': 'private'},
      {'kind': 'unknown'},
      {'createdAt': '2026-02-30T00:00:00.000Z'},
      {'foreign': 'private'},
      {
        'items': [
          {'t': 'private', 'd': 1}
        ]
      },
    ]) {
      expect(() => ProfileNote.fromPortable({...valid, ...patch}),
          throwsA(failure(BrowserRecordFailure.invalidRecord)));
    }
    expect(() => note(1, body: 'a' * (1024 * 1024)),
        throwsA(failure(BrowserRecordFailure.limit)));
  });

  test(
      'same ID across owners, stale handles and borrowed snapshots never cross fences',
      () async {
    final a = await open('one');
    final b = await open('two');
    final before = await a.commit(await a.read(), [note(1, body: 'first')]);
    await b.commit(await b.read(), [note(1, body: 'second')]);
    await expectLater(b.commit(before, [note(1)]),
        throwsA(failure(BrowserRecordFailure.contextMismatch)));
    final stale = await open('one');
    await a.advanceEpoch();
    await expectLater(stale.commit(before, [note(1)]),
        throwsA(failure(BrowserRecordFailure.contextMismatch)));
    await expectLater(
        open('one'), throwsA(failure(BrowserRecordFailure.contextMismatch)));
    final current = await open('one', 2);
    expect((await current.read()).notes.values.single.body, 'first');
    expect((await b.read()).notes.values.single.body, 'second');
  });

  test(
      'racing writers cannot overfill the profile or strand an unreadable snapshot',
      () async {
    final stores = await Future.wait([open('race'), open('race')]);
    const limit = BrowserRecordBoundary.maxRecords;
    final before = await stores.first.commit(
        await stores.first.read(), List.generate(limit - 1, (i) => note(i)));
    Future<BrowserRecordFailure?> write(int index) async {
      try {
        await stores[index].commit(before, [note(limit + index)]);
        return null;
      } on BrowserRecordException catch (e) {
        return e.code;
      }
    }

    expect(await Future.wait([write(0), write(1)]),
        unorderedEquals([null, BrowserRecordFailure.preimageMismatch]));
    final full = await stores.last.read();
    expect(full.notes.length, limit);
    await expectLater(stores.first.commit(full, [note(500)]),
        throwsA(failure(BrowserRecordFailure.limit)));
    expect((await (await open('race')).read()).notes.keys, full.notes.keys);
  });

  test('UTF-8 aggregate byte limit leaves the last readable profile intact',
      () async {
    final store = await open('bytes');
    final text = '\u20ac' * 300000;
    final before = await store.commit(
        await store.read(), List.generate(4, (i) => note(i, body: text)));
    await expectLater(store.commit(before, [note(5, body: text)]),
        throwsA(failure(BrowserRecordFailure.limit)));
    expect((await store.read()).notes.length, 4);
  });

  test(
      'orphan and malformed profiles rejected without writes or leaked handles',
      () async {
    for (final orphan in [true, false]) {
      final context = owner('broken-$orphan');
      final name = ProfileStore.databaseName(context.owner);
      final raw = await BrowserRecordBoundary.open(name);
      if (!orphan) await BrowserOwnerFence(raw).bootstrap(context);
      await raw.commitBatch(puts: {'profile/notes/v1': 'invalid'});
      final before = await raw.readSnapshot();
      await expectLater(
          ProfileStore.open(context),
          throwsA(failure(orphan
              ? BrowserRecordFailure.missingContext
              : BrowserRecordFailure.invalidRecord)));
      expect(await raw.readSnapshot(), before);
      raw.close();
      await (js('new Promise((ok, fail)=>{const req=indexedDB.deleteDatabase("$name");req.onsuccess=ok;req.onerror=req.onblocked=fail;})')
              as JSPromise<JSAny?>)
          .toDart;
    }
  });

  test('ack follows native completion and a late abort preserves old data',
      () async {
    final store = await open('abort');
    final name = ProfileStore.databaseName(store.context.owner);
    js('''(() => {
      const original = IDBObjectStore.prototype.put;
      const begin = IDBDatabase.prototype.transaction;
      window.c31Reset = () => {
        IDBDatabase.prototype.transaction = begin;
        IDBObjectStore.prototype.put = original;
      };
      IDBDatabase.prototype.transaction = function (...args) {
        const tx = begin.apply(this, args);
        if (tx.db.name === "$name" && tx.mode === "readwrite") {
          tx.addEventListener("complete", () => window.c31Completed = true);
        }
        return tx;
      };
      window.c31Completed = false;
      window.c31Abort = false;
      IDBObjectStore.prototype.put = function (...args) {
        const req = original.apply(this,args);
        if(this.transaction.db.name === "$name"){
          req.addEventListener("success", () => { if(window.c31Abort) this.transaction.abort(); });
        }
        return req;
      };
    })()''');
    addTearDown(() {
      js('window.c31Reset()');
    });
    final saved =
        await store.commit(await store.read(), [note(1, body: 'original')]);
    expect((js('window.c31Completed') as JSBoolean).toDart, true);
    js('window.c31Abort=true');
    await expectLater(store.commit(saved, [note(1, body: 'lost'), note(2)]),
        throwsA(failure(BrowserRecordFailure.aborted)));
    expect((await store.read()).notes.values.single.body, 'original');
  });
}
