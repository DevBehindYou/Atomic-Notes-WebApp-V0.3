@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';

import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:atomic_notes_webapp/recovery/browser_backup_adapter.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:atomic_notes_webapp/recovery/restore_coordinator.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/recovery/mobile_archive_vectors.dart';

@JS('indexedDB')
external _Idb? get _indexedDB;

extension type _Idb(JSObject _) implements JSObject {
  external _Req deleteDatabase(JSString name);
}

extension type _Req(JSObject _) implements JSObject {
  external set onsuccess(JSFunction? callback);
  external set onerror(JSFunction? callback);
  external set onblocked(JSFunction? callback);
}

Future<void> _deleteDatabase(String name) {
  final factory = _indexedDB;
  if (factory == null) return Future<void>.value();
  final completer = Completer<void>();
  final req = factory.deleteDatabase(name.toJS);
  void finish(JSAny? _) {
    if (!completer.isCompleted) completer.complete();
  }

  req.onsuccess = finish.toJS;
  req.onerror = finish.toJS;
  req.onblocked = finish.toJS;
  return completer.future.timeout(
    const Duration(seconds: 5),
    onTimeout: () {},
  );
}

const _abortHook = r'''
(() => {
  const put = IDBObjectStore.prototype.put;
  let targetDb = '';
  let abortNext = false;
  globalThis.c34AbortNextPut = (name) => {
    targetDb = name;
    abortNext = true;
  };
  IDBObjectStore.prototype.put = function (...args) {
    const req = put.apply(this, args);
    if (abortNext && this.transaction.db.name === targetDb) {
      abortNext = false;
      const txn = this.transaction;
      req.addEventListener('success', () => txn.abort());
    }
    return req;
  };
  globalThis.c34RestorePut = () => {
    IDBObjectStore.prototype.put = put;
    targetDb = '';
    abortNext = false;
  };
})();
''';

@JS('c34AbortNextPut')
external void _abortNextPut(JSString name);

@JS('c34RestorePut')
external void _restorePut();

const _ts = '2026-11-02T18:05:07.123456Z';
const _vault = ArchiveVault(
  encVersion: 1,
  kdfMemory: 65536,
  kdfIterations: 3,
  kdfParallelism: 1,
);

String _uuid(int n) =>
    '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}';

Map<String, Object?> _snapshotShape(ProfileSnapshot snap) => {
      'pullCursor': snap.pullCursor,
      'push': snap.push?.envelope.wireJson,
      'notes': {
        for (final entry in snap.notes.entries)
          entry.key: {
            'portable': entry.value.toPortable(),
            'dirty': entry.value.dirty,
            'remoteProtected': entry.value.remoteProtected,
            'writeRetry': entry.value.writeRetry,
            'serverVersion': entry.value.serverVersion,
            'syncedSig': entry.value.syncedSig,
          },
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> owners;

  setUp(() => owners = []);

  tearDown(() async {
    for (final owner in owners) {
      await _deleteDatabase(ProfileStore.databaseName(owner));
      await _deleteDatabase(BrowserRestoreStageStore.databaseName(owner));
    }
  });

  Future<ProfileStore> openOwner(String tag) async {
    final owner = 'c34-test-$tag-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    return ProfileStore.open(BrowserOwnerContext(owner: owner, epoch: 1));
  }

  test('PortableNote.contentSig matches ProfileNote.contentSig on Chromium',
      () {
    final profile = ProfileNote(
      id: _uuid(1),
      kind: NoteKind.todo,
      title: 'Checklist',
      items: const [
        (text: 'First', done: false),
        (text: 'Second', done: true),
      ],
      pinned: true,
      important: true,
      createdAt: _ts,
      updatedAt: _ts,
      dirty: true,
      serverVersion: 4,
    );
    expect(portableNoteFromProfile(profile).contentSig, profile.contentSig);
  });

  test(
      'exports from ProfileStore, imports mobile fixture, preserves microseconds',
      () async {
    final store = await openOwner('roundtrip');
    try {
      final adapter = BrowserBackupAdapter(
          store: store, expectedOwner: store.context.owner);
      final plainBytes = base64Decode(mobilePlainArchiveBase64);
      final preview =
          await adapter.inspect(ArchiveByteSource.bytes(plainBytes));
      expect(preview.canRestore, isTrue);
      expect(preview.total, 5);
      expect(preview.images, 1);

      final result = await adapter.restore(
        () => ArchiveByteSource.bytes(plainBytes),
        approved: preview,
      );
      expect(result.written, hasLength(5));

      final reopened = await store.read();
      final checklist = reopened.notes['22222222-2222-4222-8222-222222222222']!;
      expect(checklist.pinned, isTrue);
      expect(checklist.important, isTrue);
      expect(checklist.updatedAt, '2026-11-02T18:05:07.123456Z');
      expect(checklist.items.map((i) => (i.text, i.done)).toList(), [
        ('Buy milk', false),
        ('Ship', true),
        ('Verify', false),
      ]);
      expect(reopened.notes['55555555-5555-4555-8555-555555555555']!.deleted,
          isTrue);

      final key = ArchiveKey.forTesting(
        SecretKey(mobileTestKeyBytes),
        mobileTestSaltBytes,
      );
      final exportTarget = MemoryExportTarget();
      await adapter.exportArchive(exportTarget, key: key, vault: _vault);
      final second = await openOwner('target');
      try {
        final targetAdapter = BrowserBackupAdapter(
          store: second,
          expectedOwner: second.context.owner,
        );
        final locked = await targetAdapter
            .inspect(ArchiveByteSource.bytes(exportTarget.committed!));
        expect(locked.locked, isTrue);
        expect(locked.total, 0);

        final unlocked = await targetAdapter.inspect(
          ArchiveByteSource.bytes(exportTarget.committed!),
          unlock: (_) async => key,
        );
        expect(unlocked.canRestore, isTrue);
        await targetAdapter.restore(
          () => ArchiveByteSource.bytes(exportTarget.committed!),
          approved: unlocked,
          key: key,
        );
        final secondSnap = await second.read();
        expect(secondSnap.notes.length, 5);
        expect(
          secondSnap.notes['22222222-2222-4222-8222-222222222222']!.updatedAt,
          '2026-11-02T18:05:07.123456Z',
        );
      } finally {
        second.close();
      }
    } finally {
      store.close();
    }
  });

  test('owner mismatch, pending outbox, and capacity denial preserve snapshot',
      () async {
    final store = await openOwner('guards');
    try {
      final beforeSeed = await store.read();
      final seeded = await store.commit(beforeSeed, [
        ProfileNote(
          id: _uuid(1),
          title: 'Local draft',
          body: 'Keep me',
          important: true,
          createdAt: _ts,
          updatedAt: _ts,
          dirty: true,
        ),
      ]);
      final pushed = await store.preparePush(
        seeded,
        [_uuid(1)],
        mode: SyncEnvelopeMode.instant,
      );
      final expectedState = _snapshotShape(pushed);

      // Owner mismatch refused.
      final wrongOwner =
          BrowserBackupAdapter(store: store, expectedOwner: 'other-owner');
      await expectLater(
        wrongOwner.inspect(
          ArchiveByteSource.bytes(base64Decode(mobilePlainArchiveBase64)),
        ),
        throwsA(isA<RestoreRefused>()),
      );

      // Pending outbox refuses restore cleanly.
      final adapter = BrowserBackupAdapter(
          store: store, expectedOwner: store.context.owner);
      final preview = await adapter.inspect(
        ArchiveByteSource.bytes(base64Decode(mobilePlainArchiveBase64)),
      );
      await expectLater(
        adapter.restore(
          () => ArchiveByteSource.bytes(base64Decode(mobilePlainArchiveBase64)),
          approved: preview,
        ),
        throwsA(isA<RestoreRefused>()),
      );
      expect(_snapshotShape(await store.read()), expectedState);

      // Release push, fill store to 256 notes, then verify capacity refusal.
      var full = await store.releaseUncommittedPush(
        pushed,
        pushed.push!.envelope.requestId,
      );
      full = await store.commit(full, [
        for (var i = 2; i <= BrowserRecordBoundary.maxRecords; i++)
          ProfileNote(
            id: _uuid(i),
            body: 'n$i',
            createdAt: _ts,
            updatedAt: _ts,
          ),
      ]);
      final fullState = _snapshotShape(full);
      final overCapPreview = await adapter.inspect(
        ArchiveByteSource.bytes(base64Decode(mobilePlainArchiveBase64)),
      );
      await expectLater(
        adapter.restore(
          () => ArchiveByteSource.bytes(base64Decode(mobilePlainArchiveBase64)),
          approved: overCapPreview,
        ),
        throwsA(isA<RestoreRefused>()),
      );
      expect(_snapshotShape(await store.read()), fullState);
    } finally {
      store.close();
    }
  });

  test('injected transaction abort leaves profile notes intact and resumable',
      () async {
    final store = await openOwner('abort');
    final stage = await BrowserRestoreStageStore.open(
      profileStore: store,
      expectedOwner: store.context.owner,
    );
    globalContext.callMethod<JSAny?>('eval'.toJS, _abortHook.toJS);
    try {
      final empty = await store.read();
      final seeded = await store.commit(empty, [
        ProfileNote(
          id: _uuid(9),
          title: 'Sentinel',
          body: 'Do not lose me',
          createdAt: _ts,
          updatedAt: _ts,
        ),
      ]);
      final expectedBefore = _snapshotShape(seeded);
      final adapter = BrowserBackupAdapter(
        store: store,
        expectedOwner: store.context.owner,
        stageStore: stage,
      );
      final plainBytes = base64Decode(mobilePlainArchiveBase64);
      final preview =
          await adapter.inspect(ArchiveByteSource.bytes(plainBytes));
      _abortNextPut(ProfileStore.databaseName(store.context.owner).toJS);
      await expectLater(
        adapter.restore(
          () => ArchiveByteSource.bytes(plainBytes),
          approved: preview,
        ),
        throwsA(
          isA<BrowserRecordException>()
              .having((e) => e.code, 'code', BrowserRecordFailure.aborted),
        ),
      );
      // Native transaction abort rolled back the profile write atomically.
      expect(_snapshotShape(await store.read()), expectedBefore);
      expect((await stage.readMarker())?.phase, RestorePhase.committing);

      // Resuming after the transient abort completes the restore cleanly.
      final opId = await adapter.resume();
      expect(opId, isNotNull);
      expect(await stage.readMarker(), isNull);
      final after = await store.read();
      expect(after.notes.length, 6);
      expect(after.notes[_uuid(9)]!.title, 'Sentinel');
    } finally {
      _restorePut();
      stage.close();
      store.close();
    }
  });

  test('exports sealed row safely and refuses sealed restore on Chromium',
      () async {
    final store = await openOwner('sealed');
    try {
      final empty = await store.read();
      final seeded = await store.commit(empty, [
        ProfileNote(
          id: _uuid(50),
          createdAt: _ts,
          updatedAt: _ts,
          payload: 'synthetic-sealed-vault-payload',
          dirty: true,
        ),
      ]);
      final adapter = BrowserBackupAdapter(
          store: store, expectedOwner: store.context.owner);
      final target = MemoryExportTarget();
      await adapter.exportArchive(target, vault: _vault);
      final preview =
          await adapter.inspect(ArchiveByteSource.bytes(target.committed!));
      expect(preview.sealed, 1);
      expect(preview.issues.single.code, 'sealed_unsupported');
      expect(preview.canRestore, isFalse);
      await expectLater(
        adapter.restore(
          () => ArchiveByteSource.bytes(target.committed!),
          approved: preview,
        ),
        throwsA(isA<RestoreRefused>()),
      );
      expect(_snapshotShape(await store.read()), _snapshotShape(seeded));
    } finally {
      store.close();
    }
  });

  test(
      'two same-owner restores admit only one marker and preserve active owner',
      () async {
    final owner = 'c34-test-race-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final writerA = await ProfileStore.open(ctx);
    final writerB = await ProfileStore.open(ctx);
    final stageA = await BrowserRestoreStageStore.open(
      profileStore: writerA,
      expectedOwner: owner,
    );
    final stageB = await BrowserRestoreStageStore.open(
      profileStore: writerB,
      expectedOwner: owner,
    );
    final bSawEmpty = Completer<void>();
    final allowB = Completer<void>();
    final aClaimed = Completer<void>();
    final allowA = Completer<void>();

    Future<List<int>> makeArchive(String id, String body) async {
      final target = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target,
        [
          ArchiveSource(
            PortableNote(id: id, createdAt: _ts, updatedAt: _ts, body: body),
          ),
        ],
      );
      return target.committed!;
    }

    try {
      final archiveA = await makeArchive(_uuid(101), 'archive A');
      final archiveB = await makeArchive(_uuid(102), 'archive B');
      final adapterA = BrowserBackupAdapter(
        store: writerA,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stageA,
          afterClaim: (_) async {
            aClaimed.complete();
            await allowA.future;
          },
        ),
      );
      final adapterB = BrowserBackupAdapter(
        store: writerB,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stageB,
          onRead: (marker) async {
            if (!bSawEmpty.isCompleted) {
              expect(marker, isNull);
              bSawEmpty.complete();
              await allowB.future;
            }
          },
        ),
      );

      final approvedA =
          await adapterA.inspect(ArchiveByteSource.bytes(archiveA));
      final approvedB =
          await adapterB.inspect(ArchiveByteSource.bytes(archiveB));
      final runB = adapterB.restore(
        () => ArchiveByteSource.bytes(archiveB),
        approved: approvedB,
      );
      await bSawEmpty.future.timeout(const Duration(seconds: 10));
      final runA = adapterA.restore(
        () => ArchiveByteSource.bytes(archiveA),
        approved: approvedA,
      );
      await aClaimed.future.timeout(const Duration(seconds: 10));
      final markerA = await stageA.readMarker();
      expect(markerA?.phase, RestorePhase.staging);
      expect(markerA?.ids.single, _uuid(101));

      allowB.complete();
      await expectLater(
        runB.timeout(const Duration(seconds: 10)),
        throwsA(isA<RestoreRefused>()),
      );
      // Winner marker and notes are untouched; stale clear/transition refused.
      expect((await stageA.readMarker())?.operationId, markerA!.operationId);
      expect(
        await stageB.clearMarkerIfMatches(
          const RestoreMarker(
            operationId: 'wrong-op',
            phase: RestorePhase.staging,
            ids: [],
          ),
        ),
        isFalse,
      );
      expect((await writerB.read()).notes[_uuid(102)], isNull);

      allowA.complete();
      final resultA = await runA.timeout(const Duration(seconds: 10));
      expect(resultA.operationId, markerA.operationId);
      expect(resultA.written.single, _uuid(101));
      expect(await stageA.readMarker(), isNull);
      expect((await writerA.read()).notes[_uuid(101)]?.body, 'archive A');
    } finally {
      if (!allowA.isCompleted) allowA.complete();
      if (!allowB.isCompleted) allowB.complete();
      stageA.close();
      stageB.close();
      writerA.close();
      writerB.close();
    }
  });

  test(
      'resuming interrupted restore preserves newer unsynced edit and reconciles',
      () async {
    final owner = 'c34-test-resume-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final writer = await ProfileStore.open(ctx);
    final otherTab = await ProfileStore.open(ctx);
    final stage = await BrowserRestoreStageStore.open(
      profileStore: writer,
      expectedOwner: owner,
    );
    const op = 'interrupted-after-first-put';
    final firstId = _uuid(201);
    final secondId = _uuid(202);
    Map<String, Object?> row(String id, String body) =>
        RestoreCoordinator.restoreRecord(
          ArchivedNote(
            PortableNote(id: id, createdAt: _ts, updatedAt: _ts, body: body),
            null,
          ),
        );
    try {
      await writer.commit(await writer.read(), [
        ProfileNote(
          id: firstId,
          createdAt: _ts,
          updatedAt: _ts,
          body: 'before restore',
          dirty: true,
        ),
      ]);
      final staging = RestoreMarker(
        operationId: op,
        phase: RestorePhase.staging,
        ids: [firstId, secondId],
      );
      expect(await stage.claimMarker(staging), isTrue);
      final firstStaged = row(firstId, 'archive first');
      await stage.stage(op, firstId, firstStaged);
      await stage.stage(op, secondId, row(secondId, 'archive second'));
      expect(
        await stage.transitionMarker(
          staging,
          staging.withProgress(phase: RestorePhase.committing),
        ),
        isTrue,
      );
      final previous = await stage.current(firstId);
      await stage.backup(op, firstId, previous);
      expect(
        await stage.putIfMatches(
          firstId,
          expected: previous,
          record: firstStaged,
        ),
        isTrue,
      );
      // Crash before marker appliedIds recorded.
      stage.close();
      writer.close();

      await otherTab.commit(await otherTab.read(), [
        ProfileNote(
          id: firstId,
          createdAt: _ts,
          updatedAt: _ts,
          body: 'newer unsynced edit',
          dirty: true,
        ),
      ]);

      final adapter =
          BrowserBackupAdapter(store: otherTab, expectedOwner: owner);
      final recovered = await adapter.resume();
      expect(recovered, op);
      final finalNotes = (await otherTab.read()).notes;
      expect(finalNotes[firstId]?.body, 'newer unsynced edit');
      expect(finalNotes[firstId]?.dirty, isTrue);
      expect(finalNotes[secondId]?.body, 'archive second');
      expect(finalNotes[secondId]?.dirty, isTrue);

      final review = await BrowserRestoreStageStore.open(
        profileStore: otherTab,
        expectedOwner: owner,
      );
      try {
        expect(await review.readMarker(), isNull);
        final backups = await review.readBackups(op);
        expect(backups?[firstId]?['body'], 'before restore');
        final reconciliations = await review.readReconciliations(op);
        expect(
          reconciliations?[firstId]?['outcome'],
          'preservedNewerEdit',
        );
        expect(
          (reconciliations?[firstId]?['staged'] as Map)['body'],
          'archive first',
        );
      } finally {
        review.close();
      }

      // Repeat resume after another edit stays a no-op.
      await otherTab.commit(await otherTab.read(), [
        ProfileNote(
          id: firstId,
          createdAt: _ts,
          updatedAt: _ts,
          body: 'later edit after resume',
          dirty: true,
        ),
      ]);
      expect(await adapter.resume(), isNull);
      expect(
        (await otherTab.read()).notes[firstId]?.body,
        'later edit after resume',
      );
    } finally {
      otherTab.close();
    }
  });

  test('concurrent resume from two tabs settles once without backup overwrite',
      () async {
    final owner = 'c34-test-cresume-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final tabA = await ProfileStore.open(ctx);
    final tabB = await ProfileStore.open(ctx);
    final stageA = await BrowserRestoreStageStore.open(
      profileStore: tabA,
      expectedOwner: owner,
    );
    const op = 'concurrent-resume-op';
    final id1 = _uuid(301);
    final id2 = _uuid(302);
    Map<String, Object?> row(String id, String body) =>
        RestoreCoordinator.restoreRecord(
          ArchivedNote(
            PortableNote(id: id, createdAt: _ts, updatedAt: _ts, body: body),
            null,
          ),
        );
    try {
      await tabA.commit(await tabA.read(), [
        ProfileNote(
          id: id1,
          createdAt: _ts,
          updatedAt: _ts,
          body: 'original 1',
        ),
      ]);
      final staging = RestoreMarker(
        operationId: op,
        phase: RestorePhase.staging,
        ids: [id1, id2],
      );
      expect(await stageA.claimMarker(staging), isTrue);
      await stageA.stage(op, id1, row(id1, 'restored 1'));
      await stageA.stage(op, id2, row(id2, 'restored 2'));
      await stageA.backup(op, id1, await stageA.current(id1));
      await stageA.backup(op, id2, await stageA.current(id2));
      expect(
        await stageA.transitionMarker(
          staging,
          staging.withProgress(phase: RestorePhase.committing),
        ),
        isTrue,
      );

      final outcomes = await Future.wait([
        BrowserBackupAdapter(store: tabA, expectedOwner: owner).resume().then(
              (v) => (op: v, refused: false),
              onError: (Object e, StackTrace s) => e is RestoreRefused
                  ? (op: null, refused: true)
                  : Error.throwWithStackTrace(e, s),
            ),
        BrowserBackupAdapter(store: tabB, expectedOwner: owner).resume().then(
              (v) => (op: v, refused: false),
              onError: (Object e, StackTrace s) => e is RestoreRefused
                  ? (op: null, refused: true)
                  : Error.throwWithStackTrace(e, s),
            ),
      ]);
      expect(outcomes.where((o) => o.op == op).length, 1);
      expect(outcomes.where((o) => o.refused).length, 1);
      expect(await stageA.readMarker(), isNull);
      final after = await tabA.read();
      expect(after.notes[id1]?.body, 'restored 1');
      expect(after.notes[id2]?.body, 'restored 2');
      final backups = await stageA.readBackups(op);
      expect(backups?[id1]?['body'], 'original 1');
      expect(backups!.containsKey(id2) && backups[id2] == null, isTrue);
    } finally {
      stageA.close();
      tabA.close();
      tabB.close();
    }
  });

  test(
      'late-note edit after committing starts preserves edit and original backup',
      () async {
    final owner = 'c34-test-late-note-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final tabA = await ProfileStore.open(ctx);
    final tabB = await ProfileStore.open(ctx);
    final stageA = await BrowserRestoreStageStore.open(
      profileStore: tabA,
      expectedOwner: owner,
    );
    final id1 = _uuid(401);
    final id2 = _uuid(402);
    ProfileNote note(String id, String body) => ProfileNote(
          id: id,
          createdAt: _ts,
          updatedAt: _ts,
          body: body,
          dirty: true,
        );
    try {
      await tabA.commit(
        await tabA.read(),
        [note(id1, 'orig 1'), note(id2, 'orig 2')],
      );
      final target = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target,
        [
          ArchiveSource(
            PortableNote(
              id: id1,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'arch 1',
            ),
          ),
          ArchiveSource(
            PortableNote(
              id: id2,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'arch 2',
            ),
          ),
        ],
      );
      final bytes = target.committed!;
      final adapterA = BrowserBackupAdapter(
        store: tabA,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stageA,
          beforePut: (id) async {
            if (id == id2) {
              // After committing marker is durable and note 1 applied, edit
              // note 2 from another tab and interrupt the original restore.
              await tabB.commit(
                await tabB.read(),
                [note(id2, 'newer unsynced 2')],
              );
              throw StateError('simulated crash before note 2 commit');
            }
          },
        ),
      );
      final approved = await adapterA.inspect(ArchiveByteSource.bytes(bytes));
      await expectLater(
        adapterA.restore(
          () => ArchiveByteSource.bytes(bytes),
          approved: approved,
          choices: {
            id1: ConflictChoice.useArchive,
            id2: ConflictChoice.useArchive,
          },
        ),
        throwsStateError,
      );
      final op = (await stageA.readMarker())!.operationId;
      final resumed =
          await BrowserBackupAdapter(store: tabB, expectedOwner: owner)
              .resume();
      expect(resumed, op);
      final notes = (await tabB.read()).notes;
      expect(notes[id1]?.body, 'arch 1');
      expect(notes[id2]?.body, 'newer unsynced 2');
      expect(notes[id2]?.dirty, isTrue);
      expect(await stageA.readMarker(), isNull);
      final backups = await stageA.readBackups(op);
      expect(backups?[id2]?['body'], 'orig 2');
      final reconciliations = await stageA.readReconciliations(op);
      expect(reconciliations?[id2]?['outcome'], 'preservedNewerEdit');
      expect((reconciliations?[id2]?['staged'] as Map)['body'], 'arch 2');
    } finally {
      stageA.close();
      tabA.close();
      tabB.close();
    }
  });

  test('legacy committing marker missing baseline preserves existing note',
      () async {
    final owner = 'c34-test-nobaseline-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final tab = await ProfileStore.open(ctx);
    final stage = await BrowserRestoreStageStore.open(
      profileStore: tab,
      expectedOwner: owner,
    );
    const op = 'missing-baseline-op';
    final id1 = _uuid(501);
    final id2 = _uuid(502);
    Map<String, Object?> row(String id, String body) =>
        RestoreCoordinator.restoreRecord(
          ArchivedNote(
            PortableNote(id: id, createdAt: _ts, updatedAt: _ts, body: body),
            null,
          ),
        );
    try {
      await tab.commit(await tab.read(), [
        ProfileNote(
          id: id2,
          createdAt: _ts,
          updatedAt: _ts,
          body: 'device edit without baseline',
          dirty: true,
        ),
      ]);
      final staging = RestoreMarker(
        operationId: op,
        phase: RestorePhase.staging,
        ids: [id1, id2],
      );
      expect(await stage.claimMarker(staging), isTrue);
      await stage.stage(op, id1, row(id1, 'arch new 1'));
      await stage.stage(op, id2, row(id2, 'arch overwrite 2'));
      expect(
        await stage.transitionMarker(
          staging,
          staging.withProgress(phase: RestorePhase.committing),
        ),
        isTrue,
      );

      final resumed =
          await BrowserBackupAdapter(store: tab, expectedOwner: owner).resume();
      expect(resumed, op);
      final notes = (await tab.read()).notes;
      expect(notes[id1]?.body, 'arch new 1');
      expect(notes[id2]?.body, 'device edit without baseline');
      expect(notes[id2]?.dirty, isTrue);
      expect(await stage.readMarker(), isNull);
      final reconciliations = await stage.readReconciliations(op);
      expect(reconciliations?[id2]?['outcome'], 'preservedMissingBaseline');
    } finally {
      stage.close();
      tab.close();
    }
  });

  test(
      'active staging lock blocks resume discard and recovers after interruption',
      () async {
    final owner = 'c34-test-stagelock-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final tabA = await ProfileStore.open(ctx);
    final tabB = await ProfileStore.open(ctx);
    final stageA = await BrowserRestoreStageStore.open(
      profileStore: tabA,
      expectedOwner: owner,
    );
    final pausedInStaging = Completer<void>();
    final releaseA = Completer<void>();
    final id1 = _uuid(601);
    try {
      final target = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target,
        [
          ArchiveSource(
            PortableNote(
              id: id1,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'staged 1',
            ),
          ),
        ],
      );
      final bytes = target.committed!;
      final adapterA = BrowserBackupAdapter(
        store: tabA,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stageA,
          onStage: (id) async {
            if (id == id1 && !pausedInStaging.isCompleted) {
              pausedInStaging.complete();
              await releaseA.future;
            }
          },
        ),
      );
      final approved = await adapterA.inspect(ArchiveByteSource.bytes(bytes));
      final runA = adapterA.restore(
        () => ArchiveByteSource.bytes(bytes),
        approved: approved,
      );
      await pausedInStaging.future.timeout(const Duration(seconds: 10));
      final markerBefore = await stageA.readMarker();
      expect(markerBefore?.phase, RestorePhase.staging);

      // Second tab cannot silently discard active staging.
      await expectLater(
        BrowserBackupAdapter(store: tabB, expectedOwner: owner).resume(),
        throwsA(isA<RestoreRefused>()),
      );
      expect(
        (await stageA.readMarker())?.operationId,
        markerBefore!.operationId,
      );
      expect(await stageA.staged(markerBefore.operationId, id1), isNotNull);

      releaseA.complete();
      final result = await runA.timeout(const Duration(seconds: 10));
      expect(result.written.single, id1);
      expect(await stageA.readMarker(), isNull);
      expect((await tabA.read()).notes[id1]?.body, 'staged 1');

      // Abandoned staging (lock released after simulated crash) recovers cleanly.
      final id2 = _uuid(602);
      final target2 = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target2,
        [
          ArchiveSource(
            PortableNote(
              id: id2,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'abandoned 2',
            ),
          ),
        ],
      );
      final abandonedBytes = target2.committed!;
      final abandoned = BrowserBackupAdapter(
        store: tabA,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stageA,
          onStage: (_) async => throw StateError('simulated crash in staging'),
        ),
      );
      await expectLater(
        abandoned.restore(
          () => ArchiveByteSource.bytes(abandonedBytes),
          approved:
              await abandoned.inspect(ArchiveByteSource.bytes(abandonedBytes)),
        ),
        throwsStateError,
      );
      final abandonedMarker = await stageA.readMarker();
      expect(abandonedMarker?.phase, RestorePhase.staging);
      expect(
        await BrowserBackupAdapter(store: tabB, expectedOwner: owner).resume(),
        isNull,
      );
      expect(await stageA.readMarker(), isNull);
      expect(await stageA.staged(abandonedMarker!.operationId, id2), isNull);
      expect(await stageA.readBackups(abandonedMarker.operationId), isNull);
    } finally {
      if (!releaseA.isCompleted) releaseA.complete();
      stageA.close();
      tabA.close();
      tabB.close();
    }
  });

  test(
      'edit after approval and before baseline capture preserves newer dirty edit',
      () async {
    final owner = 'c34-test-preimage-edit-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final first = await ProfileStore.open(ctx);
    final second = await ProfileStore.open(ctx);
    final stage = await BrowserRestoreStageStore.open(
      profileStore: first,
      expectedOwner: owner,
    );
    final id1 = _uuid(701);
    final id2 = _uuid(702);
    ProfileNote note(String id, String body) => ProfileNote(
          id: id,
          createdAt: _ts,
          updatedAt: _ts,
          body: body,
          dirty: true,
        );
    try {
      await first.commit(
        await first.read(),
        [note(id1, 'reviewed device version'), note(id2, 'unchanged device 2')],
      );
      final target = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target,
        [
          ArchiveSource(
            PortableNote(
              id: id1,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'archive version',
            ),
          ),
          ArchiveSource(
            PortableNote(
              id: id2,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'archive 2',
            ),
          ),
        ],
      );
      final bytes = target.committed!;
      final adapter = BrowserBackupAdapter(
        store: first,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stage,
          onStage: (id) async {
            if (id == id1) {
              // Edit after staged row is written and before backup runs.
              await second.commit(
                await second.read(),
                [note(id1, 'newer dirty edit')],
              );
            }
          },
        ),
      );
      final approved = await adapter.inspect(ArchiveByteSource.bytes(bytes));
      expect(approved.conflicts, unorderedEquals([id1, id2]));
      final result = await adapter.restore(
        () => ArchiveByteSource.bytes(bytes),
        approved: approved,
        choices: {
          id1: ConflictChoice.useArchive,
          id2: ConflictChoice.useArchive,
        },
      );
      expect(result.written, [id2]);
      expect(result.preserved, [id1]);
      final notes = (await second.read()).notes;
      expect(notes[id1]?.body, 'newer dirty edit');
      expect(notes[id1]?.dirty, isTrue);
      expect(notes[id2]?.body, 'archive 2');
      expect(await stage.readMarker(), isNull);
      final backups = await stage.readBackups(result.operationId);
      expect(backups?[id1]?['body'], 'reviewed device version');
      final recon = await stage.readReconciliations(result.operationId);
      expect(recon?[id1]?['outcome'], 'preservedNewerEdit');
      expect((recon?[id1]?['staged'] as Map)['body'], 'archive version');
    } finally {
      stage.close();
      first.close();
      second.close();
    }
  });

  test(
      'row created under reviewed-as-absent id is preserved or refused as stale',
      () async {
    final owner = 'c34-test-preimage-new-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final first = await ProfileStore.open(ctx);
    final second = await ProfileStore.open(ctx);
    final stage = await BrowserRestoreStageStore.open(
      profileStore: first,
      expectedOwner: owner,
    );
    final idAbsent = _uuid(801);
    final idControl = _uuid(802);
    ProfileNote note(String id, String body) => ProfileNote(
          id: id,
          createdAt: _ts,
          updatedAt: _ts,
          body: body,
          dirty: true,
        );
    try {
      final target = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target,
        [
          ArchiveSource(
            PortableNote(
              id: idAbsent,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'archive new 1',
            ),
          ),
          ArchiveSource(
            PortableNote(
              id: idControl,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'archive new 2',
            ),
          ),
        ],
      );
      final bytes = target.committed!;
      // Case 1: created after stage() before backup capture -> preserved.
      final adapter = BrowserBackupAdapter(
        store: first,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stage,
          onStage: (id) async {
            if (id == idAbsent) {
              await second.commit(
                await second.read(),
                [note(idAbsent, 'created concurrently')],
              );
            }
          },
        ),
      );
      final approved = await adapter.inspect(ArchiveByteSource.bytes(bytes));
      expect(approved.added, unorderedEquals([idAbsent, idControl]));
      final result = await adapter.restore(
        () => ArchiveByteSource.bytes(bytes),
        approved: approved,
      );
      expect(result.written, [idControl]);
      expect(result.preserved, [idAbsent]);
      final notes = (await second.read()).notes;
      expect(notes[idAbsent]?.body, 'created concurrently');
      expect(notes[idAbsent]?.dirty, isTrue);
      expect(notes[idControl]?.body, 'archive new 2');
      final backups = await stage.readBackups(result.operationId);
      expect(
          backups!.containsKey(idAbsent) && backups[idAbsent] == null, isTrue);
      expect(
        (await stage.readReconciliations(result.operationId))?[idAbsent]
            ?['outcome'],
        'preservedNewerEdit',
      );
      expect(await stage.readMarker(), isNull);

      // Case 2: created between inspect() and restore() -> refused as stale.
      final idStale = _uuid(803);
      final staleTarget = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        staleTarget,
        [
          ArchiveSource(
            PortableNote(
              id: idStale,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'archive stale',
            ),
          ),
        ],
      );
      final staleBytes = staleTarget.committed!;
      final staleAdapter = BrowserBackupAdapter(
        store: first,
        expectedOwner: owner,
        stageStore: stage,
      );
      final staleApproved =
          await staleAdapter.inspect(ArchiveByteSource.bytes(staleBytes));
      expect(staleApproved.added, [idStale]);
      await second.commit(
        await second.read(),
        [note(idStale, 'created before restore')],
      );
      await expectLater(
        staleAdapter.restore(
          () => ArchiveByteSource.bytes(staleBytes),
          approved: staleApproved,
        ),
        throwsA(isA<RestoreRefused>()),
      );
      expect(
        (await second.read()).notes[idStale]?.body,
        'created before restore',
      );
      expect(await stage.readMarker(), isNull);
    } finally {
      stage.close();
      first.close();
      second.close();
    }
  });

  test(
      'delayed commit keeps exclusive authority and preserves later explicit restore',
      () async {
    final owner = 'c34-test-late-commit-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final first = await ProfileStore.open(ctx);
    final second = await ProfileStore.open(ctx);
    final stage = await BrowserRestoreStageStore.open(
      profileStore: first,
      expectedOwner: owner,
    );
    final id = _uuid(901);
    final reachedWrite = Completer<void>();
    final releaseWrite = Completer<void>();

    Future<List<int>> makeArchive(String body) async {
      final target = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target,
        [
          ArchiveSource(
            PortableNote(id: id, createdAt: _ts, updatedAt: _ts, body: body),
          ),
        ],
      );
      return target.committed!;
    }

    try {
      final previous = await makeArchive('previous archive');
      final replacement = await makeArchive('replacement archive');
      final adapterA = BrowserBackupAdapter(
        store: first,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stage,
          beforePut: (noteId) async {
            if (noteId == id && !reachedWrite.isCompleted) {
              reachedWrite.complete();
              await releaseWrite.future.timeout(const Duration(seconds: 10));
            }
          },
        ),
      );
      final adapterB = BrowserBackupAdapter(
        store: second,
        expectedOwner: owner,
      );

      final seed = await adapterB.inspect(ArchiveByteSource.bytes(previous));
      expect(seed.added.single, id);
      await adapterB.restore(
        () => ArchiveByteSource.bytes(previous),
        approved: seed,
      );
      final original = await stage.current(id);
      expect(original?['body'], 'previous archive');

      final review =
          await adapterA.inspect(ArchiveByteSource.bytes(replacement));
      expect(review.conflicts.single, id);
      final activeRestore = adapterA.restore(
        () => ArchiveByteSource.bytes(replacement),
        approved: review,
        choices: {id: ConflictChoice.useArchive},
      );
      await reachedWrite.future.timeout(const Duration(seconds: 10));

      // Competing resume must refuse without disturbing the live operation.
      final activeMarker = await stage.readMarker();
      expect(activeMarker?.phase, RestorePhase.committing);
      await expectLater(
        adapterB.resume().timeout(const Duration(seconds: 10)),
        throwsA(isA<RestoreRefused>()),
      );
      expect(
        (await stage.readMarker())?.operationId,
        activeMarker!.operationId,
      );
      expect(await stage.staged(activeMarker.operationId, id), isNotNull);
      expect((await stage.current(id))?['body'], 'previous archive');

      // Let the first restore finish, then explicitly restore previous archive.
      releaseWrite.complete();
      final finished = await activeRestore.timeout(const Duration(seconds: 10));
      expect(finished.operationId, activeMarker.operationId);
      expect(await stage.readMarker(), isNull);
      expect((await stage.current(id))?['body'], 'replacement archive');

      final undo = await adapterB.inspect(ArchiveByteSource.bytes(previous));
      expect(undo.conflicts.single, id);
      final undoResult = await adapterB.restore(
        () => ArchiveByteSource.bytes(previous),
        approved: undo,
        choices: {id: ConflictChoice.useArchive},
      );
      expect(await stage.readMarker(), isNull);
      final backups = await stage.readBackups(undoResult.operationId);
      expect(backups?[id]?['body'], 'replacement archive');

      // Reopen profile and confirm the latest explicitly approved result stays.
      final reopened = await ProfileStore.open(ctx);
      try {
        final reopenedStage = await BrowserRestoreStageStore.open(
          profileStore: reopened,
          expectedOwner: owner,
        );
        try {
          expect(
            RestoreCoordinator.restoreRecordsEqual(
              original,
              await reopenedStage.current(id),
            ),
            isTrue,
          );
          expect(await reopenedStage.readMarker(), isNull);
        } finally {
          reopenedStage.close();
        }
      } finally {
        reopened.close();
      }
    } finally {
      if (!releaseWrite.isCompleted) releaseWrite.complete();
      stage.close();
      first.close();
      second.close();
    }
  });

  test('interrupted committing restore recovers once original lock releases',
      () async {
    final owner = 'c34-test-intcommit-${Random.secure().nextInt(1 << 30)}';
    owners.add(owner);
    final ctx = BrowserOwnerContext(owner: owner, epoch: 1);
    final first = await ProfileStore.open(ctx);
    final second = await ProfileStore.open(ctx);
    final stage = await BrowserRestoreStageStore.open(
      profileStore: first,
      expectedOwner: owner,
    );
    final id = _uuid(902);
    try {
      final target = MemoryExportTarget();
      await ExportWriter(clock: () => DateTime.utc(2026, 11, 2)).write(
        target,
        [
          ArchiveSource(
            PortableNote(
              id: id,
              createdAt: _ts,
              updatedAt: _ts,
              body: 'recovered commit',
            ),
          ),
        ],
      );
      final bytes = target.committed!;
      final crashed = BrowserBackupAdapter(
        store: first,
        expectedOwner: owner,
        stageStore: _ObservedStage(
          stage,
          beforePut: (_) async => throw StateError('tab crashed mid-commit'),
        ),
      );
      await expectLater(
        crashed.restore(
          () => ArchiveByteSource.bytes(bytes),
          approved: await crashed.inspect(ArchiveByteSource.bytes(bytes)),
        ),
        throwsStateError,
      );
      final pending = await stage.readMarker();
      expect(pending?.phase, RestorePhase.committing);
      final recovery =
          BrowserBackupAdapter(store: second, expectedOwner: owner);
      expect(await recovery.resume(), pending!.operationId);
      expect(await stage.readMarker(), isNull);
      expect((await second.read()).notes[id]?.body, 'recovered commit');
      expect((await second.read()).notes[id]?.dirty, isTrue);
    } finally {
      stage.close();
      first.close();
      second.close();
    }
  });
}

final class _ObservedStage implements RestoreStore {
  _ObservedStage(
    this.inner, {
    this.onRead,
    this.afterClaim,
    this.onStage,
    this.beforePut,
  });
  final RestoreStore inner;
  final Future<void> Function(RestoreMarker?)? onRead;
  final Future<void> Function(RestoreMarker)? afterClaim;
  final Future<void> Function(String id)? onStage;
  final Future<void> Function(String id)? beforePut;

  @override
  Future<RestoreMarker?> readMarker() async {
    final observed = await inner.readMarker();
    await onRead?.call(observed);
    return observed;
  }

  @override
  Future<bool> claimMarker(RestoreMarker marker) async {
    final claimed = await inner.claimMarker(marker);
    if (claimed) await afterClaim?.call(marker);
    return claimed;
  }

  @override
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next) =>
      inner.transitionMarker(expected, next);
  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) =>
      inner.clearMarkerIfMatches(expected);
  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
    String op,
    Future<T> Function() action,
  ) =>
      inner.withStagingLock(op, action);
  @override
  Future<Map<String, Object?>?> current(String id) => inner.current(id);
  @override
  Future<void> stage(String op, String id, Map<String, Object?> row) async {
    await inner.stage(op, id, row);
    await onStage?.call(id);
  }

  @override
  Future<Map<String, Object?>?> staged(String op, String id) =>
      inner.staged(op, id);
  @override
  Future<void> discardStaged(String op) => inner.discardStaged(op);
  @override
  Future<void> discardBackups(String op) => inner.discardBackups(op);
  @override
  Future<BackupEntry?> readBackup(String op, String id) =>
      inner.readBackup(op, id);
  @override
  Future<void> backup(String op, String id, Map<String, Object?>? row) =>
      inner.backup(op, id, row);
  @override
  Future<void> recordReconciliation(
    String op,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  }) =>
      inner.recordReconciliation(
        op,
        id,
        stagedRecord,
        observedRecord,
        outcome: outcome,
      );
  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) async {
    await beforePut?.call(id);
    return inner.putIfMatches(id, expected: expected, record: record);
  }
}
