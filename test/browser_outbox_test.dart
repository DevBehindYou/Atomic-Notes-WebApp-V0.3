@TestOn('browser')
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:flutter_test/flutter_test.dart';

const created = '2026-10-01T10:05:00.123456Z';
const updated = '2026-10-01T10:06:00.000Z';

ProfileNote note(int n,
        {String body = '', String? payload, bool deleted = false}) =>
    ProfileNote(
        id: '00000000-0000-0000-0000-${n.toString().padLeft(12, '0')}',
        createdAt: created,
        updatedAt: created,
        body: body,
        important: true,
        payload: payload,
        dirty: true,
        deleted: deleted,
        serverVersion: 2);

Map<String, dynamic> ok(String id) =>
    {'id': id, 'ok': true, 'version': 3, 'updated_at': updated};

void main() {
  final run = DateTime.now().microsecondsSinceEpoch;
  late ProfileStore store;
  late BrowserOwnerContext owner;
  var n = 0;
  setUp(() async {
    owner = BrowserOwnerContext(owner: 'outbox-$run-${n++}', epoch: 1);
    store = await ProfileStore.open(owner);
  });
  tearDown(() => store.close());
  Future<ProfileSnapshot> reload() async {
    store.close();
    store = await ProfileStore.open(owner);
    return store.read();
  }

  Future<ProfileSnapshot> queue(List<ProfileNote> rows) async {
    final saved = await store.commit(await store.read(), rows);
    return store.preparePush(saved, rows.map((r) => r.id).toList(),
        mode: SyncEnvelopeMode.standard);
  }

  Future<ProfileSnapshot> ack(
          ProfileSnapshot state, List<Map<String, dynamic>> rows,
          {int status = 200, String? requestId}) =>
      store.acknowledgePush(state,
          requestId: requestId ?? state.push!.envelope.requestId,
          status: status,
          response: {
            'ok': status == 200,
            if (status == 502) 'error': 'note_sync_failed',
            'results': rows
          });
  final rejected = throwsA(isA<BrowserRecordException>());

  test('lost reply replays exact bytes and settlement keeps a newer edit',
      () async {
    final a = note(1, body: 'draft');
    final b = note(2, payload: 'frozen-ciphertext');
    final prepared = await queue([a, b]);
    final wire = prepared.push!.envelope.wireJson;
    expect(jsonDecode(wire)['rows'][1]['payload'], b.payload);
    final before = await reload();
    expect(before.push!.envelope.wireJson, wire);
    final edited =
        await store.commit(before, [note(1, body: 'newer', deleted: true)]);
    await expectLater(ack(before, [ok(a.id), ok(b.id)]), rejected);
    final receipt = await ack(edited, [ok(b.id), ok(a.id)]);
    expect(receipt.push!.acknowledged, true);
    final recovered = await reload();
    expect(recovered.push!.accepted, {a.id: 3, b.id: 3});
    await store.settlePush(recovered);
    final done = await reload();
    expect(done.push, isNull);
    expect(done.notes[a.id]!.body, 'newer');
    expect(done.notes[a.id]!.deleted, true);
    expect(done.notes[a.id]!.dirty, true);
    expect(done.notes[a.id]!.serverVersion, 3);
    expect(done.notes[a.id]!.syncedSig, a.contentSig);
    expect(done.notes[a.id]!.syncedSig, isNot(done.notes[a.id]!.contentSig));
    expect(done.notes[b.id]!.syncedSig, b.contentSig);
    expect(b.contentSig, isNot(note(2, payload: 'different').contentSig));
    expect(done.notes[b.id]!.dirty, false);
    expect(done.notes[b.id]!.updatedAt, updated);
    expect(done.notes[b.id]!.payload, b.payload);
    await expectLater(store.settlePush(recovered), rejected);
  });

  test(
      'malformed, wrong request, duplicate and incomplete replies keep the batch',
      () async {
    final a = note(1), b = note(2);
    final s = await queue([a, b]);
    for (final replies in [
      [ok(a.id)],
      [ok(a.id), ok(a.id)],
      [ok(a.id), ok(note(3).id)],
      [ok(a.id), ok(b.id)..['version'] = 1],
      [ok(a.id), ok(b.id)..['updated_at'] = 'wrong'],
    ]) {
      await expectLater(ack(s, replies), rejected);
    }
    for (final failure in [
      {'error': 'note_write_failed', 'version': 3},
      {'error': 'note_conflict', 'version': -1},
      {'error': 'note_conflict', 'version': 'bad'},
      {'error': 'unknown'},
    ]) {
      await expectLater(
          ack(
              s,
              [
                ok(a.id),
                {'id': b.id, 'ok': false, ...failure}
              ],
              status: 502),
          rejected);
    }
    await expectLater(
        ack(s, [ok(a.id), ok(b.id)], requestId: 'wrong'), rejected);
    await expectLater(ack(s, [ok(a.id), ok(b.id)], status: 502), rejected);
    await expectLater(
        store.acknowledgePush(s,
            requestId: s.push!.envelope.requestId,
            status: 200,
            response: {
              'ok': true,
              'requestId': 'different',
              'results': [ok(a.id), ok(b.id)]
            }),
        rejected);
    await expectLater(
        store.preparePush(s, [a.id], mode: SyncEnvelopeMode.instant), rejected);
    await expectLater(store.settlePush(s), rejected);
    final reopened = await reload();
    expect(reopened.push!.acknowledged, false);
    expect(reopened.push!.envelope.wireJson, s.push!.envelope.wireJson);
  });

  test('terminal partial reply only cleans confirmed rows', () async {
    final a = note(1), b = note(2);
    final s = await queue([a, b]);
    await ack(
        s,
        [
          ok(a.id),
          {'id': b.id, 'ok': false, 'error': 'note_write_failed'}
        ],
        status: 502);
    final done = await store.settlePush(await store.read());
    expect(done.notes[a.id]!.dirty, false);
    expect(done.notes[b.id]!.dirty, true);
    final next =
        await store.preparePush(done, [b.id], mode: SyncEnvelopeMode.standard);
    expect(next.push!.envelope.requestId, isNot(s.push!.envelope.requestId));
  });

  test('conflict receipt remains durable until preservation and pull',
      () async {
    final a = note(1), b = note(2);
    final s = await queue([a, b]);
    await ack(
        s,
        [
          ok(b.id),
          {'id': a.id, 'ok': false, 'error': 'note_conflict', 'version': 4}
        ],
        status: 502);
    final conflict = await reload();
    await expectLater(store.settlePush(conflict), rejected);
    expect(conflict.push!.conflictVersions[a.id], 4);
    expect(conflict.push!.accepted, {b.id: 3});
    expect(conflict.notes[b.id]!.dirty, true);
    await expectLater(
        store.preparePush(conflict, [b.id], mode: SyncEnvelopeMode.standard),
        rejected);
    expect((await store.read()).push!.failures[a.id], 'note_conflict');
  });

  test('stale epoch and other profile cannot consume an outstanding reply',
      () async {
    final a = note(1);
    final s = await queue([a]);
    final other = await ProfileStore.open(
        BrowserOwnerContext(owner: 'other-$run', epoch: 1));
    addTearDown(other.close);
    await expectLater(
        other.acknowledgePush(s,
            requestId: s.push!.envelope.requestId,
            status: 200,
            response: {
              'ok': true,
              'results': [ok(a.id)]
            }),
        rejected);
    await store.advanceEpoch();
    await expectLater(ack(s, [ok(a.id)]), rejected);
    expect((await other.read()).push, isNull);
  });

  test('aggregate capacity failure preserves the prior dirty profile',
      () async {
    final rows = List.generate(15, (i) => note(i, body: 'a' * 252000));
    final saved = await store.commit(await store.read(), rows);
    await expectLater(
        store.preparePush(saved, [rows.first.id, rows.last.id],
            mode: SyncEnvelopeMode.standard),
        rejected);
    final reopened = await reload();
    expect(reopened.push, isNull);
    expect(reopened.notes.length, 15);
  });

  test(
      'post-receipt edit survives stale settlement and retries from the accepted base',
      () async {
    final a = note(1, body: 'sent');
    final pending = await queue([a]);
    final receipt = await ack(pending, [ok(a.id)]);
    final edited = ProfileNote(
        id: a.id,
        createdAt: created,
        updatedAt: created,
        body: a.body,
        important: false,
        dirty: true,
        serverVersion: 2);
    final other = await ProfileStore.open(owner);
    addTearDown(other.close);
    await other.commit(await other.read(), [edited]);
    await expectLater(store.settlePush(receipt), rejected);
    final latest = await reload();
    final settled = await store.settlePush(latest);
    final local = settled.notes[a.id]!;
    expect(local.important, false);
    expect(local.dirty, true);
    expect(local.updatedAt, created);
    expect(local.syncedSig, a.contentSig);
    expect(local.contentSig, isNot(a.contentSig));
    final retry = await store.preparePush(settled, [a.id],
        mode: SyncEnvelopeMode.instant);
    expect(retry.push!.envelope.rows.single['base_version'], 3);
    expect(retry.push!.envelope.requestId,
        isNot(pending.push!.envelope.requestId));
  });

  test(
      'a frozen checklist and operation ID survive local edits and epoch renewal',
      () async {
    final a = ProfileNote(
        id: note(1).id,
        createdAt: created,
        updatedAt: created,
        kind: NoteKind.todo,
        items: [(text: 'first', done: true)],
        dirty: true,
        serverVersion: 2);
    final s = await queue([a]);
    final sent = s.push!.envelope;
    expect(() => sent.rows.single['items'][0]['done'] = false,
        throwsUnsupportedError);
    for (final invalid in [
      ProfileNote.fromPortable(a.toPortable(), serverVersion: 2),
      ProfileNote.fromPortable(a.toPortable(), dirty: true, serverVersion: 3),
    ]) {
      await expectLater(store.commit(s, [invalid]), rejected);
    }
    await store.commit(s, [note(1, body: 'later')]);
    await store.advanceEpoch();
    owner = BrowserOwnerContext(owner: owner.owner, epoch: 2);
    final recovered = await reload();
    expect(recovered.push!.envelope.wireJson, sent.wireJson);
    expect(recovered.push!.envelope.fingerprint, sent.fingerprint);
    await expectLater(ack(s, [ok(a.id)]), rejected);
  });

  test('corrupt operation identity fails closed without rewriting storage',
      () async {
    final s = await queue([note(1)]);
    final raw = await BrowserRecordBoundary.open(
        ProfileStore.databaseName(owner.owner));
    addTearDown(raw.close);
    const key = 'profile/notes/v1';
    final value = (await raw.readSnapshot())[key]!;
    for (final field in [
      s.push!.envelope.requestId,
      s.push!.envelope.fingerprint
    ]) {
      final corrupt = value.replaceFirst(
          field, field.replaceRange(0, 1, field.startsWith('a') ? 'b' : 'a'));
      await raw.commitBatch(puts: {key: corrupt});
      await expectLater(store.read(), rejected);
      expect((await raw.readSnapshot())[key], corrupt);
    }
  });

  test(
      'late IndexedDB abort rolls back prepare, acknowledgement and settlement',
      () async {
    final a = note(1);
    final saved = await store.commit(await store.read(), [a]);
    final name = ProfileStore.databaseName(owner.owner);
    void js(String code) => globalContext.callMethod('eval'.toJS, code.toJS);
    Future<void> abort(Future<ProfileSnapshot> Function() write) async {
      js('''(() => {
        const put = IDBObjectStore.prototype.put;
        window.restoreC32 = () => { IDBObjectStore.prototype.put = put; };
        IDBObjectStore.prototype.put = function(...args) {
          const req = put.apply(this,args);
          if (this.transaction.db.name === "$name") {
            req.addEventListener("success", () => this.transaction.abort());
          }
          return req;
        };
      })()''');
      try {
        await expectLater(
            write(),
            throwsA(isA<BrowserRecordException>()
                .having((e) => e.code, 'code', BrowserRecordFailure.aborted)));
      } finally {
        js('window.restoreC32(); delete window.restoreC32;');
      }
    }

    Future<ProfileSnapshot> prepare() =>
        store.preparePush(saved, [a.id], mode: SyncEnvelopeMode.standard);
    await abort(prepare);
    expect((await reload()).push, isNull);
    final pending = await prepare();
    await abort(() => ack(pending, [ok(a.id)]));
    expect((await reload()).push!.acknowledged, false);
    final receipt = await ack(pending, [ok(a.id)]);
    await abort(() => store.settlePush(receipt));
    final recovered = await reload();
    expect(recovered.push!.accepted, {a.id: 3});
    expect(recovered.notes[a.id]!.dirty, true);
    expect((await store.settlePush(recovered)).notes[a.id]!.dirty, false);
  });

  test('quota failure leaves an unacknowledged retry byte-identical', () async {
    final a = note(1);
    final s = await queue([a]);
    final name = ProfileStore.databaseName(owner.owner);
    void js(String code) => globalContext.callMethod('eval'.toJS, code.toJS);
    js('''(() => {
      const put = IDBObjectStore.prototype.put;
      window.restoreC32 = () => { IDBObjectStore.prototype.put = put; };
      IDBObjectStore.prototype.put = function(...args) {
        if (this.transaction.db.name === "$name") {
          throw new DOMException("synthetic", "QuotaExceededError");
        }
        return put.apply(this,args);
      };
    })()''');
    try {
      await expectLater(
          ack(s, [ok(a.id)]),
          throwsA(isA<BrowserRecordException>()
              .having((e) => e.code, 'code', BrowserRecordFailure.enqueue)));
    } finally {
      js('window.restoreC32(); delete window.restoreC32;');
    }
    final retry = await reload();
    expect(retry.push!.acknowledged, false);
    expect(retry.push!.envelope.wireJson, s.push!.envelope.wireJson);
    await ack(retry, [ok(a.id)]);
  });

  test('over-limit wire is refused without freezing the batch', () async {
    final notes = List.generate(10, (i) => note(i, body: 'a' * 251000));
    await expectLater(
        queue(notes),
        throwsA(isA<BrowserRecordException>()
            .having((e) => e.code, 'code', BrowserRecordFailure.limit)));
    expect((await reload()).push, isNull);
  });
}
