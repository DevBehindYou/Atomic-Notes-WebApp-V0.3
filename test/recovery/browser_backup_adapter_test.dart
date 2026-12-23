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
}
