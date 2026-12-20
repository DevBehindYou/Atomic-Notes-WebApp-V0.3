@TestOn('browser')
library;

import 'package:atomic_notes_webapp/api/browser_sync.dart';
import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/note.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';

const _time = '2026-12-15T08:05:00.000Z';
const _note = '2171539e-ea88-400c-b2e4-7542d15282da';

Map<String, dynamic> _remote(String body,
        {int version = 1, String id = _note}) =>
    {
      'id': id,
      'kind': 'text',
      'title': 'Mixed Case',
      'body': body,
      'items': [],
      'pinned': false,
      'important': true,
      'deleted': false,
      'created_at': _time,
      'updated_at': _time,
      'version': version,
      'enc_v': 0,
      'payload': null,
    };

Map<String, dynamic> _page(int cursor, [List<Object> notes = const []]) =>
    {'nextCursor': cursor, 'hasMore': false, 'rows': notes, 'skipped': 0};

class _Fixture extends GatewayClient {
  _Fixture(this.expectedOwner);
  final String expectedOwner;
  Map<String, dynamic> page = _page(1, [_remote('Server copy')]);
  final envelopes = <String>[];
  bool loseFirstResponse = true;
  GatewayFailure failure = const GatewayFailure(503, null);

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) async {
    expect(owner, expectedOwner);
    return after == page['nextCursor'] ? _page(after) : page;
  }

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    expect(owner, expectedOwner);
    envelopes.add(immutableEnvelope);
    if (loseFirstResponse) {
      loseFirstResponse = false;
      throw failure;
    }
    final envelope = jsonDecode(immutableEnvelope) as Map;
    final row = (envelope['rows'] as List).single as Map;
    expect(row['important'], true);
    expect(row['base_version'], 1);
    expect(envelope['mode'], 'standard');
    return (
      status: 200,
      data: {
        'ok': true,
        'results': [
          {'id': row['id'], 'ok': true, 'version': 2, 'updated_at': _time},
        ],
      },
    );
  }
}

class _LimitFixture extends GatewayClient {
  _LimitFixture({this.slots = 0});
  final int slots;

  final history = <List<String>>[];

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) async =>
      _page(after);

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    final data = jsonDecode(immutableEnvelope) as Map;
    final rows = (data['rows'] as List).cast<Map>();
    history.add(rows.map((row) => row['id'] as String).toList());
    if (rows.where((row) => row['base_version'] == 0).length > slots) {
      throw GatewayFailure.fromResponse(409, {
        'error': 'note_limit_reached',
        'noRowsCommitted': true,
        'limit': 120,
        'availableSlots': slots,
      });
    }
    return (
      status: 200,
      data: {
        'ok': true,
        'results': [
          for (final row in rows)
            {'id': row['id'], 'ok': true, 'version': 2, 'updated_at': _time},
        ]
      },
    );
  }
}

class _MetadataFailureFixture extends GatewayClient {
  final requests = <String>[];
  bool mismatch = false;
  int mismatchVersion = 1;
  bool repaired = false;

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) async {
    if (mismatch) {
      throw GatewayFailure(409, 'note_content_mismatch',
          noteId: _note, version: mismatchVersion);
    }
    if (repaired && after < 2) {
      return _page(2, [_remote('Local edit', version: 2)]);
    }
    return _page(after);
  }

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    final data = jsonDecode(immutableEnvelope) as Map<String, dynamic>;
    final row = (data['rows'] as List).single as Map<String, dynamic>;
    expect(row['id'], _note);
    expect(row['base_version'], 1);
    expect(row['body'], 'Local edit');
    requests.add(data['requestId'] as String);
    if (requests.length == 1) {
      mismatch = true;
      return (
        status: 502,
        data: {
          'ok': false,
          'error': 'note_sync_failed',
          'results': [
            {'id': _note, 'ok': false, 'error': 'note_write_failed'}
          ],
        },
      );
    }
    mismatch = false;
    repaired = true;
    return (
      status: 200,
      data: {
        'ok': true,
        'results': [
          {'id': _note, 'ok': true, 'version': 2, 'updated_at': _time}
        ],
      },
    );
  }
}

void main() {
  for (final newerDraft in [false, true]) {
    test(
        'verified unchanged acknowledgement settles with no new pull row '
        '(newer draft: $newerDraft)', () async {
      final owner = BrowserOwnerContext(owner: newId(), epoch: 1);
      final opened = await ProfileStore.open(owner);
      addTearDown(opened.close);
      final base = (await opened.applyPull(
          await opened.read(), _page(1, [_remote('Base')])))!;
      final original = base.notes[_note]!;
      final dirty = await opened.commit(base, [
        ProfileNote.fromPortable(original.toPortable(),
            dirty: true,
            writeRetry: true,
            serverVersion: 1,
            syncedSig: original.syncedSig),
      ]);
      var push = await opened.preparePush(dirty, [_note],
          mode: SyncEnvelopeMode.standard);
      if (newerDraft) {
        push = await opened.commit(push, [
          ProfileNote.fromPortable(
              {...original.toPortable(), 'body': 'New draft'},
              dirty: true,
              writeRetry: true,
              serverVersion: 1,
              syncedSig: original.syncedSig),
        ]);
      }
      await opened.acknowledgePush(push,
          requestId: push.push!.envelope.requestId,
          status: 200,
          response: {
            'ok': true,
            'results': [
              {
                'id': _note,
                'ok': true,
                'version': 1,
                'updated_at': _time,
                'unchanged': true
              },
            ],
          });
      opened.close();

      final store = await ProfileStore.open(owner);
      addTearDown(store.close);
      final settled = await store.settlePush(await store.read());
      final afterEmptyPull = (await store.applyPull(settled, _page(1)))!;
      expect(afterEmptyPull.pullCursor, 1);
      expect(afterEmptyPull.push, isNull);
      expect(afterEmptyPull.notes[_note]!.writeRetry, isFalse);
      expect(afterEmptyPull.notes[_note]!.dirty, newerDraft);
      expect(
          afterEmptyPull.notes[_note]!.body, newerDraft ? 'New draft' : 'Base');
    });
  }

  test('unverified same-version repair remains marked until a matching pull',
      () async {
    final store =
        await ProfileStore.open(BrowserOwnerContext(owner: newId(), epoch: 1));
    addTearDown(store.close);
    final base = (await store.applyPull(
        await store.read(), _page(1, [_remote('Base')])))!;
    final note = base.notes[_note]!;
    // The user reverted a failed local edit to its original content.
    final local = await store.commit(base, [
      ProfileNote.fromPortable(
        note.toPortable(),
        dirty: true,
        serverVersion: 1,
        writeRetry: true,
        syncedSig: note.syncedSig,
      )
    ]);
    final push = await store.preparePush(local, [_note],
        mode: SyncEnvelopeMode.standard);
    final receipt = await store.acknowledgePush(push,
        requestId: push.push!.envelope.requestId,
        status: 200,
        response: {
          'ok': true,
          'results': [
            {
              'id': _note,
              'ok': true,
              'version': 1,
              'updated_at': _time,
            },
          ],
        });
    final settled = await store.settlePush(receipt);
    expect(settled.notes[_note]!.writeRetry, isTrue);
    expect(settled.notes[_note]!.dirty, isTrue);
    expect(settled.pullCursor, 1);
    final confirmed =
        (await store.applyPull(settled, _page(2, [_remote('Base')])))!;
    expect(confirmed.notes[_note]!.writeRetry, isFalse);
    expect(confirmed.notes[_note]!.dirty, isFalse);
    expect(confirmed.pullCursor, 2);
  });

  test('metadata failure permits scoped repair and re-pull after reload',
      () async {
    final context = BrowserOwnerContext(owner: newId(), epoch: 1);
    final first = await ProfileStore.open(context);
    addTearDown(first.close);
    final original = (await first.applyPull(
        await first.read(), _page(1, [_remote('Base')])))!;
    await first.commit(original, [
      ProfileNote.fromPortable(
          {...original.notes[_note]!.toPortable(), 'body': 'Local edit'},
          dirty: true, serverVersion: 1),
    ]);
    final gateway = _MetadataFailureFixture();
    expect(await BrowserSync(gateway, first).run(), SyncResult.rejected);
    final failed = await first.read();
    expect(failed.notes[_note]!.writeRetry, isTrue);
    final other = newId();
    await first.commit(failed, [
      ProfileNote(
          id: other,
          body: 'Unrelated local draft',
          dirty: true,
          createdAt: _time,
          updatedAt: _time),
    ]);
    first.close();
    final store = await ProfileStore.open(context);
    addTearDown(store.close);

    gateway.mismatchVersion = 9;
    await expectLater(
        BrowserSync(gateway, store).run(), throwsA(isA<GatewayFailure>()));
    expect(gateway.requests, hasLength(1));
    expect((await store.read()).pullCursor, 1);

    gateway.mismatchVersion = 1;
    expect(await BrowserSync(gateway, store).run(), SyncResult.morePending);
    expect(gateway.requests, hasLength(2));
    expect(gateway.requests[0], isNot(gateway.requests[1]));
    final snapshot = await store.read();
    expect(snapshot.pullCursor, 2);
    expect(snapshot.notes[_note]!.body, 'Local edit');
    expect(snapshot.notes[_note]!.writeRetry, isFalse);
    expect(snapshot.notes[_note]!.dirty, isFalse);
    expect(snapshot.notes[other]!.dirty, isTrue);
  });

  test('only a separate manual sync sends the subset of new notes that fits', () async {
    final db =
        await ProfileStore.open(BrowserOwnerContext(owner: newId(), epoch: 1));
    addTearDown(db.close);
    final ids = [newId(), newId()];
    await db.commit(await db.read(), [
      for (final id in ids)
        ProfileNote(
            id: id,
            dirty: true,
            body: 'Local draft',
            createdAt: _time,
            updatedAt: _time),
    ]);
    final gateway = _LimitFixture(slots: 1);
    await expectLater(BrowserSync(gateway, db).run(),
        throwsA(isA<GatewayFailure>().having((e) => e.availableSlots, 'slots', 1)));
    expect(gateway.history, hasLength(1));
    final refused = await db.read();
    expect(refused.push, isNull);
    expect(refused.notes.values.every((note) => note.dirty), isTrue);
    expect(await BrowserSync(gateway, db).run(availableSlots: 1), SyncResult.atLimit);
    expect(gateway.history.length, 2);
    expect(gateway.history[0].toSet(), ids.toSet());
    expect(gateway.history[1], hasLength(1));
    final current = await db.read();
    expect(current.notes.values.where((note) => note.dirty), hasLength(1));
    expect(current.push, isNull);
  });

  test('protection persists even if a sibling has a conflict', () async {
    final db =
        await ProfileStore.open(BrowserOwnerContext(owner: newId(), epoch: 1));
    addTearDown(db.close);
    final other = newId();
    final initial = (await db.applyPull(
        await db.read(),
        _page(1, [
          _remote('Cached plaintext'),
          _remote('Original edit', id: other),
        ])))!;
    final dirty = await db.commit(initial, [
      for (final note in initial.notes.values)
        ProfileNote.fromPortable(
            {...note.toPortable(), 'body': 'Private draft'},
            dirty: true, serverVersion: 1),
    ]);
    final push = await db.preparePush(dirty, [_note, other],
        mode: SyncEnvelopeMode.standard);
    await db.acknowledgePush(push,
        requestId: push.push!.envelope.requestId,
        status: 502,
        response: {
          'ok': false,
          'error': 'note_sync_failed',
          'results': [
            {'id': _note, 'ok': false, 'error': 'note_protected', 'version': 2},
            {'id': other, 'ok': false, 'error': 'note_conflict', 'version': 2},
          ]
        });
    final receipt = await db.read();
    expect(receipt.notes[_note]!.locked, isTrue);
    expect(receipt.notes[_note]!.body, 'Private draft');
    expect(receipt.push!.failures[other], 'note_conflict');
    final settled = await db.settlePush(receipt, retainConflictsForPull: true);
    final marker = {
      ..._remote('', version: 2),
      'title': '',
      'enc_v': 1,
      'protected': true
    };
    expect(
        await db.applyPull(
            settled,
            _page(2, [
              _remote('Other device edit', id: other, version: 2),
              marker,
            ])),
        isNull);
    final after = await db.read();
    expect(after.notes[_note]!.locked, isTrue);
    expect(after.notes[_note]!.serverVersion, 2);
    expect(after.pullCursor, 1);
    expect(after.notes[other]!.body, 'Private draft');
  });

  test(
      'a definitive limit rejection keeps new drafts and permits existing edits',
      () async {
    final db =
        await ProfileStore.open(BrowserOwnerContext(owner: newId(), epoch: 1));
    addTearDown(db.close);
    final first =
        (await db.applyPull(await db.read(), _page(1, [_remote('Base')])))!;
    final newNote = newId();
    await db.commit(first, [
      ProfileNote.fromPortable(
          {...first.notes[_note]!.toPortable(), 'body': 'Existing edit'},
          dirty: true, serverVersion: 1),
      ProfileNote(
          id: newNote,
          body: 'New draft',
          dirty: true,
          createdAt: _time,
          updatedAt: _time),
    ]);
    final gateway = _LimitFixture();
    await expectLater(BrowserSync(gateway, db).run(),
        throwsA(isA<GatewayFailure>().having((e) => e.availableSlots, 'slots', 0)));
    expect(gateway.history, hasLength(1));
    expect((await db.read()).notes[_note]!.dirty, isTrue);
    expect(await BrowserSync(gateway, db).run(availableSlots: 0), SyncResult.atLimit);
    expect(gateway.history, [
      [_note, newNote],
      [_note]
    ]);
    final current = await db.read();
    expect(current.push, isNull);
    expect(current.notes[_note]!.dirty, isFalse);
    expect(current.notes[newNote]!.body, 'New draft');
    expect(current.notes[newNote]!.dirty, isTrue);
  });

  test('an interrupted receipt settles successful siblings after reload',
      () async {
    final owner = BrowserOwnerContext(owner: newId(), epoch: 1);
    final db = await ProfileStore.open(owner);
    addTearDown(db.close);
    final pendingId = newId();
    final saved = await db.commit(await db.read(), [
      for (final id in [_note, pendingId])
        ProfileNote(
            id: id,
            dirty: true,
            body: 'Local edit',
            createdAt: _time,
            updatedAt: _time),
    ]);
    final prepared = await db.preparePush(saved, [_note, pendingId],
        mode: SyncEnvelopeMode.standard);
    await db.acknowledgePush(prepared,
        requestId: prepared.push!.envelope.requestId,
        status: 502,
        response: {
          'ok': false,
          'error': 'note_sync_failed',
          'results': [
            {'id': _note, 'ok': true, 'version': 1, 'updated_at': _time},
            {'id': pendingId, 'ok': false, 'error': 'note_write_interrupted'},
          ]
        });
    db.close();
    final reopened = await ProfileStore.open(owner);
    addTearDown(reopened.close);
    final settled = await reopened.settlePush(await reopened.read());
    expect(settled.push, isNull);
    expect(settled.notes[_note]!.dirty, isFalse);
    expect(settled.notes[pendingId]!.dirty, isTrue);
  });

  test(
      'a protected marker removes old clean plaintext or hides an unsent draft',
      () async {
    for (final edited in [false, true]) {
      final db = await ProfileStore.open(
          BrowserOwnerContext(owner: newId(), epoch: 1));
      addTearDown(db.close);
      var current = (await db.applyPull(
          await db.read(), _page(1, [_remote('Old plaintext')])))!;
      if (edited) {
        current = await db.commit(current, [
          ProfileNote.fromPortable(
              {...current.notes[_note]!.toPortable(), 'body': 'Unsent draft'},
              dirty: true, serverVersion: 1)
        ]);
      }
      final marker = {
        ..._remote('', version: 2),
        'title': '',
        'enc_v': 1,
        'protected': true
      };
      await db.applyPull(current, _page(2, [marker]));
      final reloaded = await db.read();
      final note = reloaded.notes[_note]!;
      expect(reloaded.pullCursor, 2);
      expect(note.locked, isTrue);
      expect(note.remoteProtected, isTrue);
      expect(note.body, edited ? 'Unsent draft' : '');
      expect(note.payload, isNull);
      expect(note.dirty, edited);
    }
  });

  for (final (status, code) in [
    (429, 'sync_cooldown'),
    (429, 'quota_refusal_rate_limited'),
    (409, 'note_limit_reached'),
  ]) {
    test('$code without a definitive receipt preserves the frozen upload and newer edit', () async {
      final context = BrowserOwnerContext(owner: newId(), epoch: 1);
      final gateway = _Fixture(context.owner)
        ..failure = GatewayFailure.fromResponse(status, {
          'error': code,
          'retry_after_seconds': 604800,
          'noRowsCommitted': status == 429,
          'availableSlots': 0,
        });
      final first = await ProfileStore.open(context);
      addTearDown(first.close);
      final base = (await first.applyPull(
          await first.read(), _page(1, [_remote('Server copy')])))!;
      final original = base.notes[_note]!;
      ProfileNote edit(String body) => ProfileNote.fromPortable(
          {...original.toPortable(), 'body': body},
          dirty: true, serverVersion: 1, syncedSig: original.syncedSig);
      await first.commit(base, [edit('First edit')]);
      await expectLater(BrowserSync(gateway, first).run(), throwsA(same(gateway.failure)));
      final pending = await first.read();
      final frozen = pending.push!.envelope.wireJson;
      expect(gateway.envelopes, [frozen]);
      await first.commit(pending, [edit('Newer edit')]);
      first.close();

      final reopened = await ProfileStore.open(context);
      addTearDown(reopened.close);
      expect((await reopened.read()).push!.envelope.wireJson, frozen);
      expect(await BrowserSync(gateway, reopened).run(), SyncResult.morePending);
      expect(gateway.envelopes, [frozen, frozen]);
      final current = await reopened.read();
      expect(current.push, isNull);
      expect(current.notes[_note]!.body, 'Newer edit');
      expect(current.notes[_note]!.dirty, isTrue);
      expect(current.notes[_note]!.serverVersion, 2);
    });
  }

  test('lost response retries the exact owner-bound request after reopen',
      () async {
    final context = BrowserOwnerContext(owner: newId(), epoch: 1);
    final gateway = _Fixture(context.owner);
    final first = await ProfileStore.open(context);
    addTearDown(first.close);
    expect(await BrowserSync(gateway, first).run(), SyncResult.current);
    var snapshot = await first.read();
    expect(snapshot.pullCursor, 1);
    final remote = snapshot.notes[_note]!;
    expect(remote.important, isTrue);
    snapshot = await first.commit(snapshot, [
      ProfileNote.fromPortable({...remote.toPortable(), 'body': 'Local edit'},
          dirty: true,
          serverVersion: remote.serverVersion,
          syncedSig: remote.syncedSig),
    ]);

    await expectLater(
        BrowserSync(gateway, first).run(), throwsA(isA<GatewayFailure>()));
    expect(
        (await first.read()).push!.envelope.wireJson, gateway.envelopes.single);
    first.close();

    final second = await ProfileStore.open(context);
    addTearDown(second.close);
    expect(await BrowserSync(gateway, second).run(), SyncResult.current);
    expect(gateway.envelopes.length, 2);
    expect(gateway.envelopes[0], gateway.envelopes[1]);
    snapshot = await second.read();
    expect(snapshot.pullCursor, 1);
    expect(snapshot.push, isNull);
    final settled = snapshot.notes[_note]!;
    expect(settled.body, 'Local edit');
    expect(settled.serverVersion, 2);
    expect(settled.important, isTrue);
    expect(settled.dirty, isFalse);
  });

  test('a newer remote revision never advances the cursor over a dirty note',
      () async {
    final owner = newId();
    final db =
        await ProfileStore.open(BrowserOwnerContext(owner: owner, epoch: 1));
    addTearDown(db.close);
    final initial =
        (await db.applyPull(await db.read(), _page(1, [_remote('Base')])))!;
    final remote = initial.notes[_note]!;
    await db.commit(initial, [
      ProfileNote.fromPortable(
          {...remote.toPortable(), 'body': 'Keep my draft'},
          dirty: true, serverVersion: 1, syncedSig: remote.syncedSig),
    ]);
    final gateway = _Fixture(owner)
      ..page = _page(2, [_remote('Other edit', version: 2)]);
    expect(await BrowserSync(gateway, db).run(), SyncResult.conflict);
    expect(gateway.envelopes, isEmpty);
    final renewed = await db.read();
    expect(renewed.pullCursor, 1);
    expect(renewed.notes[_note]!.body, 'Keep my draft');
    expect(renewed.notes[_note]!.dirty, isTrue);
    final resolved = await db.applyPull(renewed, gateway.page, keepBoth: true);
    expect(resolved!.pullCursor, 2);
    expect(resolved.notes[_note]!.body, 'Other edit');
    final copy = resolved.notes.values.singleWhere((row) => row.id != _note);
    expect(copy.body, 'Keep my draft');
    expect(copy.dirty, isTrue);
    expect(copy.serverVersion, 0);
  });

  test('encrypted payload and important round trip without a plaintext edit',
      () async {
    final db =
        await ProfileStore.open(BrowserOwnerContext(owner: newId(), epoch: 1));
    addTearDown(db.close);
    final sealed = {
      ..._remote(''),
      'title': '',
      'enc_v': 1,
      'payload': 'fixture-ciphertext'
    };
    final applied = (await db.applyPull(await db.read(), _page(7, [sealed])))!;
    final note = applied.notes[_note]!;
    expect(note.payload, 'fixture-ciphertext');
    expect(note.important, isTrue);
    expect(note.dirty, isFalse);
    await expectLater(db.applyPull(applied, _page(6)),
        throwsA(isA<BrowserRecordException>()));
    expect((await db.read()).pullCursor, 7);
  });
}
