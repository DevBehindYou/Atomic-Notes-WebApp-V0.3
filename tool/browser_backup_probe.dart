import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:atomic_notes_webapp/recovery/browser_backup_adapter.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:atomic_notes_webapp/recovery/import_validator.dart';
import 'package:atomic_notes_webapp/recovery/restore_coordinator.dart';
import 'package:cryptography/cryptography.dart';

@JS('location.pathname')
external JSString get _path;

@JS('location.replace')
external void _visit(JSString path);

@JS('window.name')
external JSString get _oracle;
@JS('window.name')
external set _oracle(JSString value);

@JS('fetch')
external JSPromise<_Response> _fetch(JSString url, _FetchInit init);

extension type _FetchInit._(JSObject _) implements JSObject {
  external factory _FetchInit({JSString method, JSString body});
}

extension type _Response(JSObject _) implements JSObject {
  external bool get ok;
}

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

const _seedOwner = 'c34-backup-seed-synthetic';
const _targetOwner = 'c34-backup-target-synthetic';
const _guardOwner = 'c34-backup-guard-synthetic';
const _abortOwner = 'c34-backup-abort-synthetic';
const _capOwner = 'c34-backup-cap-synthetic';
const _sealedOwner = 'c34-backup-sealed-synthetic';

const _idText = '11111111-1111-4111-8111-111111111111';
const _idTodo = '22222222-2222-4222-8222-222222222222';
const _idRich = '33333333-3333-4333-8333-333333333333';
const _idTask = '44444444-4444-4444-8444-444444444444';
const _idDead = '55555555-5555-4555-8555-555555555555';
const _idKeep = '77777777-7777-4777-8777-777777777777';
const _created = '2026-11-01T09:30:00.000123Z';
const _updated = '2026-11-02T18:05:07.123456Z';
const _vault = ArchiveVault(
  encVersion: 1,
  kdfMemory: 65536,
  kdfIterations: 3,
  kdfParallelism: 1,
);
const _tinyJpeg =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBD/wAALCAAIAAgBAREA/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/9oACAEBAAA/ACv/2Q==';
const _testKey = <int>[
  0,
  1,
  2,
  3,
  4,
  5,
  6,
  7,
  8,
  9,
  10,
  11,
  12,
  13,
  14,
  15,
  16,
  17,
  18,
  19,
  20,
  21,
  22,
  23,
  24,
  25,
  26,
  27,
  28,
  29,
  30,
  31,
];
const _testSalt = <int>[
  100,
  101,
  102,
  103,
  104,
  105,
  106,
  107,
  108,
  109,
  110,
  111,
  112,
  113,
  114,
  115,
];

void _require(bool condition, String reason) {
  if (!condition) throw StateError(reason);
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

class _SimulatedCrash implements Exception {
  const _SimulatedCrash();
}

final class _CrashableStage implements RestoreStore {
  _CrashableStage(
    this.inner, {
    this.crashOnStageAt,
    this.crashAfterPutAt,
  });

  final BrowserRestoreStageStore inner;
  final int? crashOnStageAt;
  final int? crashAfterPutAt;
  int _stages = 0;
  int _puts = 0;

  @override
  Future<Map<String, Object?>?> current(String id) => inner.current(id);
  @override
  Future<RestoreMarker?> readMarker() => inner.readMarker();
  @override
  Future<bool> claimMarker(RestoreMarker marker) => inner.claimMarker(marker);
  @override
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next) =>
      inner.transitionMarker(expected, next);
  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) =>
      inner.clearMarkerIfMatches(expected);
  @override
  Future<Map<String, Object?>?> staged(String op, String id) =>
      inner.staged(op, id);
  @override
  Future<void> discardStaged(String op) => inner.discardStaged(op);
  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
    String op,
    Future<T> Function() action,
  ) =>
      inner.withStagingLock(op, action);
  @override
  Future<void> discardBackups(String op) => inner.discardBackups(op);
  @override
  Future<BackupEntry?> readBackup(String op, String id) =>
      inner.readBackup(op, id);
  @override
  Future<void> backup(String op, String id, Map<String, Object?>? prev) =>
      inner.backup(op, id, prev);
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
  Future<void> stage(String op, String id, Map<String, Object?> record) async {
    _stages++;
    if (crashOnStageAt != null && _stages == crashOnStageAt) {
      throw const _SimulatedCrash();
    }
    await inner.stage(op, id, record);
  }

  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) async {
    final wrote =
        await inner.putIfMatches(id, expected: expected, record: record);
    if (wrote) {
      _puts++;
      if (crashAfterPutAt != null && _puts == crashAfterPutAt) {
        throw const _SimulatedCrash();
      }
    }
    return wrote;
  }
}

Map<String, Object?> _snapShape(ProfileSnapshot snap) => {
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

Map<String, dynamic> _readOracle() =>
    jsonDecode(_oracle.toDart) as Map<String, dynamic>;

void _writeOracle(Map<String, dynamic> data) => _oracle = jsonEncode(data).toJS;

Future<String> _runStep(String path) async {
  switch (path) {
    case '/seed':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _seedOwner, epoch: 1),
      );
      try {
        final empty = await db.read();
        _require(empty.notes.isEmpty && empty.push == null, 'seed not empty');
        final richBody = jsonEncode({
          'v': 2,
          'tags': ['work', '\u{1F468}\u{200D}\u{1F469}'],
          'blocks': [
            {
              'text': 'Text then image',
              'checklist': false,
              'done': false,
              'styles': [
                [0, 4, 1],
              ],
            },
            {
              'text': '',
              'checklist': false,
              'done': false,
              'styles': const [],
              'image': _tinyJpeg,
            },
          ],
        });
        await db.commit(empty, [
          ProfileNote(
            id: _idText,
            title: 'Plan',
            body: 'First line',
            createdAt: _created,
            updatedAt: _updated,
            dirty: true,
          ),
          ProfileNote(
            id: _idTodo,
            kind: NoteKind.todo,
            title: 'Checklist',
            items: const [
              (text: 'Buy milk', done: false),
              (text: 'Ship', done: true),
              (text: 'Verify', done: false),
            ],
            pinned: true,
            important: true,
            createdAt: _created,
            updatedAt: _updated,
            dirty: true,
          ),
          ProfileNote(
            id: _idRich,
            title: 'Rich',
            body: richBody,
            items: const [
              (text: 'atomic-notes:rich-document:v2', done: false),
            ],
            createdAt: _created,
            updatedAt: _updated,
            dirty: true,
          ),
          ProfileNote(
            id: _idTask,
            title: 'Task lines',
            body: 'Header\n- [ ] Open\n  continued\n- [x] Done',
            items: const [(text: 'atomic-notes:task-lines:v1', done: false)],
            createdAt: _created,
            updatedAt: _updated,
            dirty: true,
          ),
          ProfileNote(
            id: _idDead,
            title: 'Removed',
            body: 'Tombstone',
            deleted: true,
            createdAt: _created,
            updatedAt: _updated,
            dirty: true,
          ),
        ]);
      } finally {
        db.close();
      }
      return '/export';

    case '/export':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _seedOwner, epoch: 1),
      );
      try {
        final adapter =
            BrowserBackupAdapter(store: db, expectedOwner: _seedOwner);
        final plainTarget = MemoryExportTarget();
        await adapter.exportArchive(plainTarget, vault: _vault);
        final key = ArchiveKey.forTesting(SecretKey(_testKey), _testSalt);
        final encTarget = MemoryExportTarget();
        await adapter.exportArchive(encTarget, key: key, vault: _vault);
        final plainB64 = base64Encode(plainTarget.committed!);
        final encB64 = base64Encode(encTarget.committed!);

        final response = await _fetch(
          '/verify-atna'.toJS,
          _FetchInit(
            method: 'POST'.toJS,
            body: jsonEncode({
              'plain': plainB64,
              'encrypted': encB64,
            }).toJS,
          ),
        ).toDart;
        _require(response.ok, 'python cross-verify failed');
        _writeOracle({'plain': plainB64, 'encrypted': encB64});
      } finally {
        db.close();
      }
      return '/stage-crash';

    case '/stage-crash':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _targetOwner, epoch: 1),
      );
      final stage = await BrowserRestoreStageStore.open(
        profileStore: db,
        expectedOwner: _targetOwner,
      );
      try {
        final empty = await db.read();
        await db.commit(empty, [
          ProfileNote(
            id: _idKeep,
            title: 'Device only',
            body: 'Stay intact',
            createdAt: _created,
            updatedAt: _updated,
          ),
          ProfileNote(
            id: _idText,
            title: 'Device conflict',
            body: 'Will keep device',
            createdAt: _created,
            updatedAt: _updated,
          ),
        ]);
        final plain = base64Decode(_readOracle()['plain'] as String);
        final adapter = BrowserBackupAdapter(
          store: db,
          expectedOwner: _targetOwner,
          stageStore: _CrashableStage(stage, crashOnStageAt: 2),
        );
        final preview = await adapter.inspect(ArchiveByteSource.bytes(plain));
        _require(preview.canRestore, 'preview not restorable');
        _require(preview.conflicts.single == _idText, 'expected conflict');
        var crashed = false;
        try {
          await adapter.restore(
            () => ArchiveByteSource.bytes(plain),
            approved: preview,
            choices: {_idText: ConflictChoice.keepDevice},
          );
        } on _SimulatedCrash {
          crashed = true;
        }
        _require(crashed, 'did not crash during staging');
        final marker = await stage.readMarker();
        _require(marker?.phase == RestorePhase.staging, 'marker not staging');
      } finally {
        stage.close();
        db.close();
      }
      return '/after-stage-crash';

    case '/after-stage-crash':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _targetOwner, epoch: 1),
      );
      final stage = await BrowserRestoreStageStore.open(
        profileStore: db,
        expectedOwner: _targetOwner,
      );
      try {
        final snap = await db.read();
        _require(snap.notes.length == 2, 'target modified during staging');
        _require(snap.notes[_idText]!.title == 'Device conflict',
            'conflict mutated');
        final adapter = BrowserBackupAdapter(
          store: db,
          expectedOwner: _targetOwner,
          stageStore: stage,
        );
        final resumed = await adapter.resume();
        _require(resumed == null, 'staging resume should return null');
        _require(await stage.readMarker() == null, 'marker not cleared');
      } finally {
        stage.close();
        db.close();
      }
      return '/commit-crash';

    case '/commit-crash':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _targetOwner, epoch: 1),
      );
      final stage = await BrowserRestoreStageStore.open(
        profileStore: db,
        expectedOwner: _targetOwner,
      );
      try {
        final plain = base64Decode(_readOracle()['plain'] as String);
        final adapter = BrowserBackupAdapter(
          store: db,
          expectedOwner: _targetOwner,
          stageStore: _CrashableStage(stage, crashAfterPutAt: 1),
        );
        final preview = await adapter.inspect(ArchiveByteSource.bytes(plain));
        var crashed = false;
        try {
          await adapter.restore(
            () => ArchiveByteSource.bytes(plain),
            approved: preview,
            choices: {_idText: ConflictChoice.keepDevice},
          );
        } on _SimulatedCrash {
          crashed = true;
        }
        _require(crashed, 'did not crash during commit');
        final marker = await stage.readMarker();
        _require(
          marker?.phase == RestorePhase.committing,
          'marker not committing',
        );
      } finally {
        stage.close();
        db.close();
      }
      return '/after-commit-crash';

    case '/after-commit-crash':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _targetOwner, epoch: 1),
      );
      final stage = await BrowserRestoreStageStore.open(
        profileStore: db,
        expectedOwner: _targetOwner,
      );
      try {
        final beforeResume = await stage.readMarker();
        _require(
          beforeResume?.phase == RestorePhase.committing,
          'committing marker lost on reload',
        );
        final adapter = BrowserBackupAdapter(
          store: db,
          expectedOwner: _targetOwner,
          stageStore: stage,
        );
        final finishedOp = await adapter.resume();
        _require(
          finishedOp == beforeResume!.operationId,
          'resume did not finish op',
        );
        _require(await stage.readMarker() == null, 'marker still present');
        final backups = await stage.readBackups(finishedOp!);
        _require(
            backups != null && backups.containsKey(_idTodo), 'missing backup');
        _require(backups![_idTodo] == null, 'new note backup should be null');
      } finally {
        stage.close();
        db.close();
      }
      return '/verify-reload';

    case '/verify-reload':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _targetOwner, epoch: 1),
      );
      final stage = await BrowserRestoreStageStore.open(
        profileStore: db,
        expectedOwner: _targetOwner,
      );
      try {
        _require(await stage.readMarker() == null, 'marker reappeared');
        final snap = await db.read();
        _require(snap.push == null, 'unexpected push');
        _require(snap.notes.length == 6, 'expected 6 notes after reload');
        _require(
          snap.notes[_idText]!.title == 'Device conflict',
          'keepDevice note overwritten',
        );
        _require(
          snap.notes[_idKeep]!.title == 'Device only',
          'device-only note lost',
        );
        final todo = snap.notes[_idTodo]!;
        _require(
            todo.pinned && todo.important && todo.dirty, 'todo flags lost');
        _require(
          portableNoteFromProfile(todo).contentSig == todo.contentSig,
          'contentSig mismatch',
        );
        _require(todo.updatedAt == _updated, 'microseconds truncated');
        _require(
            todo.items.length == 3 && todo.items[1].done, 'todo order lost');
        _require(snap.notes[_idDead]!.deleted, 'tombstone lost');
        final rich = snap.notes[_idRich]!;
        final summary = ArchiveNoteContentValidator.inspectContent(
          portableNoteFromProfile(rich),
        );
        _require(!summary.isReadOnly && summary.imageCount == 1, 'rich lost');
        _require(
          summary.tags.length == 2 &&
              summary.tags[1] == '\u{1F468}\u{200D}\u{1F469}',
          'emoji tag lost',
        );
      } finally {
        stage.close();
        db.close();
      }
      return '/outbox-guard';

    case '/outbox-guard':
      final db = await ProfileStore.open(
        const BrowserOwnerContext(owner: _guardOwner, epoch: 1),
      );
      try {
        final empty = await db.read();
        final seeded = await db.commit(empty, [
          ProfileNote(
            id: _idKeep,
            title: 'Pending edit',
            body: 'Must stay queued',
            createdAt: _created,
            updatedAt: _updated,
            dirty: true,
          ),
        ]);
        final queued = await db.preparePush(
          seeded,
          [_idKeep],
          mode: SyncEnvelopeMode.instant,
        );
        final expectedJson = jsonEncode(_snapShape(queued));
        final adapter =
            BrowserBackupAdapter(store: db, expectedOwner: _guardOwner);
        final plain = base64Decode(_readOracle()['plain'] as String);
        final preview = await adapter.inspect(ArchiveByteSource.bytes(plain));

        var refusedValid = false;
        try {
          await adapter.restore(
            () => ArchiveByteSource.bytes(plain),
            approved: preview,
          );
        } on RestoreRefused {
          refusedValid = true;
        }
        _require(refusedValid, 'valid restore allowed with pending push');

        var refusedBad = false;
        try {
          await adapter.inspect(
            ArchiveByteSource.bytes(utf8.encode('NOT-AN-ARCHIVE')),
          );
        } on ArchiveFormatException {
          refusedBad = true;
        }
        _require(refusedBad, 'bad archive not refused');

        final cancel = ExportCancel()..cancel();
        var refusedCancel = false;
        try {
          await adapter.restore(
            () => ArchiveByteSource.bytes(plain),
            approved: preview,
            cancel: cancel,
          );
        } on Exception {
          refusedCancel = true;
        }
        _require(refusedCancel, 'canceled restore not refused');

        final after = await db.read();
        _require(
          jsonEncode(_snapShape(after)) == expectedJson,
          'queued push or notes changed after refused imports',
        );

        // Wrong owner refused without touching store.
        final wrongOwner =
            BrowserBackupAdapter(store: db, expectedOwner: 'wrong-owner');
        var refusedOwner = false;
        try {
          await wrongOwner.inspect(ArchiveByteSource.bytes(plain));
        } on RestoreRefused {
          refusedOwner = true;
        }
        _require(refusedOwner, 'owner mismatch not refused');
      } finally {
        db.close();
      }
      return '/adapter-guards';

    case '/adapter-guards':
      final plain = base64Decode(_readOracle()['plain'] as String);

      // Capacity denial at maxRecords (256).
      final capDb = await ProfileStore.open(
        const BrowserOwnerContext(owner: _capOwner, epoch: 1),
      );
      try {
        final empty = await capDb.read();
        final full = await capDb.commit(empty, [
          for (var i = 1; i <= BrowserRecordBoundary.maxRecords; i++)
            ProfileNote(
              id: '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
              body: 'n$i',
              createdAt: _created,
              updatedAt: _updated,
            ),
        ]);
        final fullJson = jsonEncode(_snapShape(full));
        final adapter =
            BrowserBackupAdapter(store: capDb, expectedOwner: _capOwner);
        final preview = await adapter.inspect(ArchiveByteSource.bytes(plain));
        var refusedCap = false;
        try {
          await adapter.restore(
            () => ArchiveByteSource.bytes(plain),
            approved: preview,
          );
        } on RestoreRefused {
          refusedCap = true;
        }
        _require(refusedCap, 'capacity overflow not refused');
        _require(
          jsonEncode(_snapShape(await capDb.read())) == fullJson,
          'notes mutated on capacity refusal',
        );
      } finally {
        capDb.close();
      }

      // Injected IndexedDB transaction abort rolls back cleanly and resumes.
      final abortDb = await ProfileStore.open(
        const BrowserOwnerContext(owner: _abortOwner, epoch: 1),
      );
      final abortStage = await BrowserRestoreStageStore.open(
        profileStore: abortDb,
        expectedOwner: _abortOwner,
      );
      globalContext.callMethod<JSAny?>('eval'.toJS, _abortHook.toJS);
      try {
        final empty = await abortDb.read();
        final seeded = await abortDb.commit(empty, [
          ProfileNote(
            id: _idKeep,
            title: 'Sentinel',
            body: 'Keep intact',
            createdAt: _created,
            updatedAt: _updated,
          ),
        ]);
        final beforeJson = jsonEncode(_snapShape(seeded));
        final adapter = BrowserBackupAdapter(
          store: abortDb,
          expectedOwner: _abortOwner,
          stageStore: abortStage,
        );
        final preview = await adapter.inspect(ArchiveByteSource.bytes(plain));
        _abortNextPut(ProfileStore.databaseName(_abortOwner).toJS);
        var aborted = false;
        try {
          await adapter.restore(
            () => ArchiveByteSource.bytes(plain),
            approved: preview,
          );
        } on BrowserRecordException catch (e) {
          aborted = e.code == BrowserRecordFailure.aborted;
        }
        _require(aborted, 'transaction abort did not surface');
        _require(
          jsonEncode(_snapShape(await abortDb.read())) == beforeJson,
          'profile mutated after aborted transaction',
        );
        _require(
          (await abortStage.readMarker())?.phase == RestorePhase.committing,
          'committing marker missing after abort',
        );
        final op = await adapter.resume();
        _require(op != null, 'resume after abort returned null');
        _require((await abortDb.read()).notes.length == 6, 'resume incomplete');
      } finally {
        _restorePut();
        abortStage.close();
        abortDb.close();
      }

      // Sealed row exports safely and restore is refused (sealed_unsupported).
      final sealedDb = await ProfileStore.open(
        const BrowserOwnerContext(owner: _sealedOwner, epoch: 1),
      );
      try {
        final empty = await sealedDb.read();
        final seeded = await sealedDb.commit(empty, [
          ProfileNote(
            id: _idKeep,
            createdAt: _created,
            updatedAt: _updated,
            payload: 'synthetic-sealed-vault-payload',
            dirty: true,
          ),
        ]);
        final beforeJson = jsonEncode(_snapShape(seeded));
        final adapter =
            BrowserBackupAdapter(store: sealedDb, expectedOwner: _sealedOwner);
        final target = MemoryExportTarget();
        await adapter.exportArchive(target, vault: _vault);
        final preview =
            await adapter.inspect(ArchiveByteSource.bytes(target.committed!));
        _require(
          preview.sealed == 1 &&
              preview.issues.single.code == 'sealed_unsupported' &&
              !preview.canRestore,
          'sealed preview not refused',
        );
        var refusedSealed = false;
        try {
          await adapter.restore(
            () => ArchiveByteSource.bytes(target.committed!),
            approved: preview,
          );
        } on RestoreRefused {
          refusedSealed = true;
        }
        _require(refusedSealed, 'sealed restore not refused');
        _require(
          jsonEncode(_snapShape(await sealedDb.read())) == beforeJson,
          'sealed profile mutated',
        );
      } finally {
        sealedDb.close();
      }

      for (final owner in [
        _seedOwner,
        _targetOwner,
        _guardOwner,
        _capOwner,
        _abortOwner,
        _sealedOwner,
      ]) {
        await _deleteDatabase(ProfileStore.databaseName(owner));
        await _deleteDatabase(BrowserRestoreStageStore.databaseName(owner));
      }
      return '/pass';

    default:
      throw StateError('Unknown step');
  }
}

Future<void> main() async {
  try {
    final next = await _runStep(_path.toDart);
    _visit(next.toJS);
  } catch (_) {
    _visit('/fail'.toJS);
  }
}
