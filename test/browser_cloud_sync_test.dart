@TestOn('browser')
library;

import 'package:atomic_notes_webapp/api/browser_sync.dart';
import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/database/note.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';

const _time = '2026-12-15T08:05:00.000Z';
const _note = '2171539e-ea88-400c-b2e4-7542d15282da';

Map<String, dynamic> _remote(String body, {int version = 1}) => {
      'id': _note,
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
      throw const GatewayFailure(503, null);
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

void main() {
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
