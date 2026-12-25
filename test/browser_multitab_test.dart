@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';

import 'package:atomic_notes_webapp/api/browser_sync.dart';
import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/note.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:flutter_test/flutter_test.dart';

const _time = '2026-12-23T12:00:00.000Z';

ProfileNote _draft(String id, String body,
        {int serverVersion = 0, String syncedSig = ''}) =>
    ProfileNote(
      id: id,
      createdAt: _time,
      updatedAt: _time,
      body: body,
      important: true,
      dirty: true,
      serverVersion: serverVersion,
      syncedSig: syncedSig,
    );

Map<String, dynamic> _emptyPage(int cursor) =>
    {'nextCursor': cursor, 'hasMore': false, 'rows': <Object>[], 'skipped': 0};

Map<String, dynamic> _okPush(String id, int version) => {
      'ok': true,
      'results': [
        {'id': id, 'ok': true, 'version': version, 'updated_at': _time},
      ],
    };

final class _FakeClock {
  int now = 1000000;
  int call() => now;
}

final class _ControllableGateway extends GatewayClient {
  _ControllableGateway({this.onPush});
  final Future<PushReceipt> Function(String owner, String wire)? onPush;
  final pushRequests = <String>[];
  final pullCursors = <int>[];

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) async {
    pullCursors.add(after);
    return _emptyPage(after);
  }

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    final decoded = jsonDecode(immutableEnvelope) as Map<String, dynamic>;
    final reqId = decoded['requestId'] as String;
    pushRequests.add(reqId);
    if (onPush != null) return onPush!(owner, immutableEnvelope);
    final row = (decoded['rows'] as List).single as Map<String, dynamic>;
    return (
      status: 200,
      data: _okPush(row['id'] as String, (row['base_version'] as int) + 1),
    );
  }
}

void main() {
  test('M1 exclusive durable lease rejects contender and increments term',
      () async {
    final clock = _FakeClock();
    final store =
        await ProfileStore.open(BrowserOwnerContext(owner: newId(), epoch: 1));
    addTearDown(store.close);

    final t1 = await store.acquireSyncLease(
        holder: 'tab-a', nowMs: clock.call(), ttlMs: 30000);
    expect(t1.term, 1);

    await expectLater(
      store.acquireSyncLease(
          holder: 'tab-b', nowMs: clock.call(), ttlMs: 30000),
      throwsA(isA<BrowserRecordException>()
          .having((e) => e.code, 'code', BrowserRecordFailure.leaseHeld)),
    );

    // Releasing keeps term monotonic so t1 stays permanently unusable.
    expect(await store.releaseSyncLease(token: t1), isTrue);
    await expectLater(
      store.verifySyncLease(token: t1, nowMs: clock.call()),
      throwsA(isA<BrowserRecordException>()
          .having((e) => e.code, 'code', BrowserRecordFailure.leaseLost)),
    );

    final t2 = await store.acquireSyncLease(
        holder: 'tab-b', nowMs: clock.call(), ttlMs: 30000);
    expect(t2.term, 2);
    expect(await store.releaseSyncLease(token: t1), isFalse);
    // Releasing stale t1 never clears t2.
    await store.verifySyncLease(token: t2, nowMs: clock.call());
    expect(await store.releaseSyncLease(token: t2), isTrue);
  });

  test('M2 stale lease token aborts every sync mutation atomically', () async {
    final clock = _FakeClock();
    final owner = BrowserOwnerContext(owner: newId(), epoch: 1);
    final store = await ProfileStore.open(owner);
    addTearDown(store.close);
    final noteId = newId();
    final seeded =
        await store.commit(await store.read(), [_draft(noteId, 'v1')]);

    final t1 = await store.acquireSyncLease(
        holder: 'tab-a', nowMs: clock.call(), ttlMs: 1000);
    final prepared = await store.preparePush(seeded, [noteId],
        mode: SyncEnvelopeMode.standard, lease: t1, leaseNowMs: clock.call());

    // Advance clock past TTL; Tab B legitimately takes over term 2.
    clock.now += 1500;
    final t2 = await store.acquireSyncLease(
        holder: 'tab-b', nowMs: clock.call(), ttlMs: 30000);
    expect(t2.term, 2);

    // Stale t1 cannot release, acknowledge, settle, or advance pull cursor.
    await expectLater(
      store.releaseUncommittedPush(prepared, prepared.push!.envelope.requestId,
          lease: t1, leaseNowMs: clock.call()),
      throwsA(isA<BrowserRecordException>()
          .having((e) => e.code, 'code', BrowserRecordFailure.leaseLost)),
    );
    await expectLater(
      store.acknowledgePush(prepared,
          requestId: prepared.push!.envelope.requestId,
          status: 200,
          response: _okPush(noteId, 1),
          lease: t1,
          leaseNowMs: clock.call()),
      throwsA(isA<BrowserRecordException>()
          .having((e) => e.code, 'code', BrowserRecordFailure.leaseLost)),
    );

    final acked = await store.acknowledgePush(prepared,
        requestId: prepared.push!.envelope.requestId,
        status: 200,
        response: _okPush(noteId, 1),
        lease: t2,
        leaseNowMs: clock.call());
    await expectLater(
      store.settlePush(acked, lease: t1, leaseNowMs: clock.call()),
      throwsA(isA<BrowserRecordException>()
          .having((e) => e.code, 'code', BrowserRecordFailure.leaseLost)),
    );
    final settled =
        await store.settlePush(acked, lease: t2, leaseNowMs: clock.call());
    await expectLater(
      store.applyPull(settled, _emptyPage(5),
          lease: t1, leaseNowMs: clock.call()),
      throwsA(isA<BrowserRecordException>()
          .having((e) => e.code, 'code', BrowserRecordFailure.leaseLost)),
    );
    final afterStale = await store.read();
    expect(afterStale.pullCursor, 0);
    expect(afterStale.notes[noteId]!.serverVersion, 1);
    expect(afterStale.notes[noteId]!.dirty, isFalse);
  });

  test('M3 delayed old-tab response and quota refusal cannot corrupt takeover',
      () async {
    final clock = _FakeClock();
    final owner = BrowserOwnerContext(owner: newId(), epoch: 1);
    final storeA = await ProfileStore.open(owner);
    final storeB = await ProfileStore.open(owner);
    addTearDown(storeA.close);
    addTearDown(storeB.close);
    final noteId = newId();
    await storeA.commit(await storeA.read(), [_draft(noteId, 'initial')]);

    final tabAInFlight = Completer<void>();
    final releaseTabA = Completer<void>();
    final gwA = _ControllableGateway(onPush: (o, wire) async {
      if (!tabAInFlight.isCompleted) tabAInFlight.complete();
      await releaseTabA.future;
      return (status: 200, data: _okPush(noteId, 1));
    });
    final gwB = _ControllableGateway();

    final leaseA = BrowserTabLease(storeA,
        holder: 'tab-a', ttlMs: 1000, clock: clock.call, useWebLocks: false);
    final leaseB = BrowserTabLease(storeB,
        holder: 'tab-b', ttlMs: 30000, clock: clock.call, useWebLocks: false);

    final runA = BrowserSync(gwA, storeA, lease: leaseA).run();
    await tabAInFlight.future;

    // Contender refused before expiry.
    await expectLater(
      BrowserSync(gwB, storeB, lease: leaseB).run(),
      throwsA(isA<SyncOwnershipLost>()
          .having((e) => e.reason, 'reason', SyncOwnershipFailure.held)),
    );
    expect(gwB.pushRequests, isEmpty);

    // Tab A stalls past TTL; Tab B takes over and replays the SAME requestId.
    clock.now += 2000;
    final resB = await BrowserSync(gwB, storeB, lease: leaseB).run();
    expect(resB, SyncResult.current);
    expect(gwB.pushRequests.single, gwA.pushRequests.single);

    // A newer local edit commits after Tab B settles.
    final afterB = await storeB.read();
    await storeB.commit(afterB, [
      _draft(noteId, 'newer-edit',
          serverVersion: 1, syncedSig: afterB.notes[noteId]!.syncedSig),
    ]);

    // Delayed Tab A response returns now and MUST be fenced out.
    releaseTabA.complete();
    await expectLater(
      runA,
      throwsA(isA<SyncOwnershipLost>()
          .having((e) => e.reason, 'reason', SyncOwnershipFailure.lost)),
    );

    final finalSnap = await storeB.read();
    expect(finalSnap.push, isNull);
    expect(finalSnap.notes[noteId]!.body, 'newer-edit');
    expect(finalSnap.notes[noteId]!.dirty, isTrue);
    expect(finalSnap.notes[noteId]!.serverVersion, 1);
  });

  test('M4 delayed old-tab quota refusal cannot release new leader envelope',
      () async {
    final clock = _FakeClock();
    final owner = BrowserOwnerContext(owner: newId(), epoch: 1);
    final storeA = await ProfileStore.open(owner);
    final storeB = await ProfileStore.open(owner);
    addTearDown(storeA.close);
    addTearDown(storeB.close);
    final noteId = newId();
    await storeA.commit(await storeA.read(), [_draft(noteId, 'quota-note')]);

    final tabAInFlight = Completer<void>();
    final releaseTabA = Completer<void>();
    final gwA = _ControllableGateway(onPush: (o, wire) async {
      if (!tabAInFlight.isCompleted) tabAInFlight.complete();
      await releaseTabA.future;
      throw GatewayFailure.fromResponse(409, {
        'error': 'note_limit_reached',
        'noRowsCommitted': true,
        'limit': 30,
        'availableSlots': 0,
      });
    });

    final leaseA = BrowserTabLease(storeA,
        holder: 'tab-a', ttlMs: 1000, clock: clock.call, useWebLocks: false);
    final leaseB = BrowserTabLease(storeB,
        holder: 'tab-b', ttlMs: 30000, clock: clock.call, useWebLocks: false);

    final runA = BrowserSync(gwA, storeA, lease: leaseA).run();
    await tabAInFlight.future;

    // Tab B takes over after expiry and holds term 2 while Tab A's 409 arrives.
    clock.now += 2000;
    final tokenB = await storeB.acquireSyncLease(
        holder: 'tab-b', nowMs: clock.call(), ttlMs: 30000);
    final beforeRelease = await storeB.read();
    final origReqId = beforeRelease.push!.envelope.requestId;

    releaseTabA.complete();
    await expectLater(runA, throwsA(isA<SyncOwnershipLost>()));

    final afterLate409 = await storeB.read();
    expect(afterLate409.push, isNotNull);
    expect(afterLate409.push!.envelope.requestId, origReqId);
    expect(await storeB.releaseSyncLease(token: tokenB), isTrue);
    expect(leaseB.holder, 'tab-b');
  });

  test('M5 takeover settles persisted receipt with zero duplicate push',
      () async {
    final owner = BrowserOwnerContext(owner: newId(), epoch: 1);
    final store = await ProfileStore.open(owner);
    addTearDown(store.close);
    final noteId = newId();
    final seeded =
        await store.commit(await store.read(), [_draft(noteId, 'ok')]);
    final prepared = await store.preparePush(seeded, [noteId],
        mode: SyncEnvelopeMode.standard);
    await store.acknowledgePush(prepared,
        requestId: prepared.push!.envelope.requestId,
        status: 200,
        response: _okPush(noteId, 1));

    final gw = _ControllableGateway();
    final result = await BrowserSync(gw, store).run();
    expect(result, SyncResult.current);
    expect(gw.pushRequests, isEmpty);
    final snap = await store.read();
    expect(snap.push, isNull);
    expect(snap.notes[noteId]!.dirty, isFalse);
    expect(snap.notes[noteId]!.serverVersion, 1);
  });

  test('M6 owner isolation and lease disposal fence cross-owner operations',
      () async {
    final ownerA = BrowserOwnerContext(owner: newId(), epoch: 1);
    final ownerB = BrowserOwnerContext(owner: newId(), epoch: 1);
    final storeA = await ProfileStore.open(ownerA);
    final storeB = await ProfileStore.open(ownerB);
    addTearDown(storeA.close);
    addTearDown(storeB.close);

    final noteId = newId();
    await storeA.commit(await storeA.read(), [_draft(noteId, 'owner-a-only')]);
    expect((await storeB.read()).notes, isEmpty);

    final leaseA = BrowserTabLease(storeA, holder: 'tab-a');
    leaseA.dispose();
    await expectLater(
      BrowserSync(_ControllableGateway(), storeA, lease: leaseA).run(),
      throwsA(isA<SyncOwnershipLost>()
          .having((e) => e.reason, 'reason', SyncOwnershipFailure.closed)),
    );

    // Owner B acquires an independent term 1 lease in its own DB.
    final tokenB = await storeB.acquireSyncLease(
        holder: 'tab-b',
        nowMs: DateTime.now().millisecondsSinceEpoch,
        ttlMs: 30000);
    expect(tokenB.term, 1);
    expect(tokenB.owner, ownerB.owner);
    expect(await storeB.releaseSyncLease(token: tokenB), isTrue);
  });

  test('M7 reserved lease key cannot be written or exposed through snapshots',
      () async {
    final owner = BrowserOwnerContext(owner: newId(), epoch: 1);
    final store = await ProfileStore.open(owner);
    addTearDown(store.close);
    final token = await store.acquireSyncLease(
        holder: 'tab-a',
        nowMs: DateTime.now().millisecondsSinceEpoch,
        ttlMs: 30000);
    expect(token.term, 1);
    // Reading profile succeeds cleanly because @atomic/lease/v1 is omitted.
    expect((await store.read()).notes, isEmpty);

    final raw = await BrowserRecordBoundary.open(
        ProfileStore.databaseName(owner.owner));
    addTearDown(raw.close);
    final fence = BrowserOwnerFence(raw);
    await expectLater(
      fence.commitBatch(
        expected: owner,
        puts: {BrowserOwnerFence.leaseKey: 'tampered'},
      ),
      throwsA(isA<BrowserRecordException>()
          .having((e) => e.code, 'code', BrowserRecordFailure.reservedKey)),
    );
    expect(await fence.readSnapshot(owner), isEmpty);
  });

  test('M8 epoch advancement fences old lease token and lets new epoch recover',
      () async {
    for (final releaseFirst in [false, true]) {
      final ownerId = newId();
      final owner = BrowserOwnerContext(owner: ownerId, epoch: 1);
      final store = await ProfileStore.open(owner);
      addTearDown(store.close);
      final unrelatedOwner = BrowserOwnerContext(owner: newId(), epoch: 1);
      final unrelated = await ProfileStore.open(unrelatedOwner);
      addTearDown(unrelated.close);

      final noteId = newId();
      final seeded = await store.commit(await store.read(), [
        _draft(noteId, 'epoch-draft-${releaseFirst ? 'released' : 'active'}'),
      ]);
      final prepared = await store.preparePush(seeded, [noteId],
          mode: SyncEnvelopeMode.standard);
      final originalRequestId = prepared.push!.envelope.requestId;
      await unrelated.commit(
          await unrelated.read(), [_draft(newId(), 'unrelated-owner-note')]);

      final t1 = await store.acquireSyncLease(
          holder: 'tab-a', nowMs: 1000, ttlMs: 30000);
      if (releaseFirst) {
        expect(await store.releaseSyncLease(token: t1), isTrue);
      }

      await store.advanceEpoch();

      final nextStore = await ProfileStore.open(
          BrowserOwnerContext(owner: ownerId, epoch: 2));
      addTearDown(nextStore.close);

      // Unsynced note, pending journal / frozen retry requestId, and unrelated owner remain intact.
      final recovered = await nextStore.read();
      expect(recovered.notes[noteId]!.dirty, isTrue);
      expect(recovered.notes[noteId]!.body,
          'epoch-draft-${releaseFirst ? 'released' : 'active'}');
      expect(recovered.push, isNotNull);
      expect(recovered.push!.envelope.requestId, originalRequestId);
      expect((await unrelated.read()).notes.length, 1);

      // Old-epoch token stays permanently fenced across verify/renew/release/old handle.
      await expectLater(
        nextStore.verifySyncLease(token: t1, nowMs: 1001),
        throwsA(isA<BrowserRecordException>().having(
            (e) => e.code, 'code', BrowserRecordFailure.contextMismatch)),
      );
      await expectLater(
        store.verifySyncLease(token: t1, nowMs: 1001),
        throwsA(isA<BrowserRecordException>().having(
            (e) => e.code, 'code', BrowserRecordFailure.contextMismatch)),
      );
      await expectLater(
        nextStore.renewSyncLease(token: t1, nowMs: 1001, ttlMs: 30000),
        throwsA(isA<BrowserRecordException>().having(
            (e) => e.code, 'code', BrowserRecordFailure.contextMismatch)),
      );
      await expectLater(
        nextStore.releaseSyncLease(token: t1),
        throwsA(isA<BrowserRecordException>().having(
            (e) => e.code, 'code', BrowserRecordFailure.contextMismatch)),
      );

      // New epoch acquires immediately (even before old expiry) with monotonic term > t1.term.
      final t2 = await nextStore.acquireSyncLease(
          holder: 'tab-b', nowMs: 1001, ttlMs: 30000);
      expect(t2.owner, ownerId);
      expect(t2.epoch, 2);
      expect(t2.term, greaterThan(t1.term));

      // Successor lease can actually verify, renew, sync-settle, and release cleanly.
      await nextStore.verifySyncLease(token: t2, nowMs: 1002);
      final renewed =
          await nextStore.renewSyncLease(token: t2, nowMs: 2000, ttlMs: 30000);
      expect(renewed.term, t2.term);
      expect(await nextStore.releaseSyncLease(token: renewed), isTrue);

      final gw = _ControllableGateway();
      final result = await BrowserSync(
        gw,
        nextStore,
        lease: BrowserTabLease(nextStore,
            holder: 'tab-b',
            ttlMs: 30000,
            clock: () => 2500,
            useWebLocks: false),
      ).run();
      expect(result, SyncResult.current);
      expect(gw.pushRequests, [originalRequestId]);
      final settled = await nextStore.read();
      expect(settled.push, isNull);
      expect(settled.notes[noteId]!.dirty, isFalse);
      expect(settled.notes[noteId]!.serverVersion, 1);

      // An old-epoch handle cannot read or mutate after transition, and a sibling
      // owner remains isolated in its own database.
      await expectLater(
        store.read(),
        throwsA(isA<BrowserRecordException>().having(
            (e) => e.code, 'code', BrowserRecordFailure.contextMismatch)),
      );
      expect((await unrelated.read()).notes.length, 1);
    }

    // Advancing an epoch when no lease was ever held succeeds cleanly and starts at term 1.
    final freshOwnerId = newId();
    final fresh = await ProfileStore.open(
        BrowserOwnerContext(owner: freshOwnerId, epoch: 1));
    addTearDown(fresh.close);
    await fresh.advanceEpoch();
    final freshNext = await ProfileStore.open(
        BrowserOwnerContext(owner: freshOwnerId, epoch: 2));
    addTearDown(freshNext.close);
    final freshToken = await freshNext.acquireSyncLease(
        holder: 'tab-c', nowMs: 1000, ttlMs: 30000);
    expect(freshToken.epoch, 2);
    expect(freshToken.term, 1);
    expect(await freshNext.releaseSyncLease(token: freshToken), isTrue);
  });
}
