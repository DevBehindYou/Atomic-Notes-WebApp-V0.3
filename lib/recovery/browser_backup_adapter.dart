import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';

import 'package:cryptography/dart.dart';

import '../database/profile_store.dart';
import '../platform/browser_record_boundary.dart';
import 'archive_manifest.dart';
import 'export_writer.dart';
import 'import_validator.dart';
import 'restore_coordinator.dart';

@JS('navigator.locks')
external _WebLocks? get _webLocks;

extension type _WebLocks(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(
    JSString name,
    _WebLockOptions options,
    JSFunction callback,
  );
}

extension type _WebLockOptions._(JSObject _) implements JSObject {
  external factory _WebLockOptions({
    JSString mode,
    JSBoolean ifAvailable,
  });
}

/// Converts a Web [ProfileNote] into the portable archive representation.
PortableNote portableNoteFromProfile(ProfileNote note) => PortableNote(
      id: note.id,
      kind: note.kind,
      title: note.title,
      body: note.body,
      items: note.items,
      pinned: note.pinned,
      important: note.important,
      deleted: note.deleted,
      createdAt: note.createdAt,
      updatedAt: note.updatedAt,
      payload: note.payload,
    );

/// Converts a [PortableNote] back into a [ProfileNote]. Restored notes default
/// to unsynced local changes so the next sync uploads them safely.
ProfileNote profileNoteFromPortable(
  PortableNote note, {
  bool dirty = true,
  bool remoteProtected = false,
  bool writeRetry = false,
  int serverVersion = 0,
  String syncedSig = '',
}) =>
    ProfileNote(
      id: note.id,
      kind: note.kind,
      title: note.title,
      body: note.body,
      items: note.items,
      pinned: note.pinned,
      important: note.important,
      deleted: note.deleted,
      createdAt: note.createdAt,
      updatedAt: note.updatedAt,
      payload: note.payload,
      dirty: dirty,
      remoteProtected: remoteProtected,
      writeRetry: writeRetry,
      serverVersion: serverVersion,
      syncedSig: syncedSig,
    );

/// Read-only view over a [ProfileSnapshot] for [ImportValidator.inspect].
final class ProfileLocalNotesView implements LocalNotesView {
  ProfileLocalNotesView(this.snapshot);
  final ProfileSnapshot snapshot;

  @override
  PortableNote? byId(String id) {
    final note = snapshot.notes[id];
    return note == null ? null : portableNoteFromProfile(note);
  }
}

/// Browser-only isolated staging and backup store backed by its own IndexedDB
/// database (`atomic.restore-stage.v1.<sha256(owner)>`), keeping
/// `atomic.profile.v1.<sha256(owner)>` and `profile/notes/v1` untouched until
/// commit.
///
/// The staging store binds to the owner using `BrowserOwnerFence` at epoch 1
/// so same-owner `resume()` still works if the profile epoch advances after an
/// interruption, while cross-owner access is refused.
final class BrowserRestoreStageStore implements RestoreStore {
  static const _markerKey = 'restore/marker/v1';
  static String _stageKey(String op) => 'restore/stage/$op';
  static String _backupKey(String op) => 'restore/backup/$op';
  static String _reconcileKey(String op) => 'restore/reconcile/$op';
  static const _maxCasRetries = 5;

  final ProfileStore profileStore;
  final BrowserRecordBoundary _boundary;
  final BrowserOwnerFence _fence;
  final BrowserOwnerContext _stageContext;
  final String expectedOwner;

  BrowserRestoreStageStore._(
    this.profileStore,
    this._boundary,
    this._stageContext,
    this.expectedOwner,
  ) : _fence = BrowserOwnerFence(_boundary);

  static String databaseName(String owner) {
    if (owner.isEmpty || owner.length > 128) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
    final bytes = utf8.encode(owner);
    if (bytes.length > 128 ||
        utf8.decode(bytes, allowMalformed: false) != owner) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
    return 'atomic.restore-stage.v1.${base64Url.encode(const DartSha256().hashSync(bytes).bytes)}';
  }

  static Future<BrowserRestoreStageStore> open({
    required ProfileStore profileStore,
    required String expectedOwner,
  }) async {
    if (expectedOwner != profileStore.context.owner) {
      throw const RestoreRefused(
        'The active profile does not match the requested account.',
      );
    }
    final stageContext = BrowserOwnerContext(owner: expectedOwner, epoch: 1);
    final boundary =
        await BrowserRecordBoundary.open(databaseName(expectedOwner));
    final stage = BrowserRestoreStageStore._(
      profileStore,
      boundary,
      stageContext,
      expectedOwner,
    );
    try {
      try {
        await stage._fence.readSnapshot(stageContext);
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.missingContext) rethrow;
        try {
          await stage._fence.bootstrap(stageContext);
        } on BrowserRecordException catch (race) {
          if (race.code != BrowserRecordFailure.bootstrapRefused) rethrow;
          await stage._fence.readSnapshot(stageContext);
        }
      }
      return stage;
    } catch (_) {
      boundary.close();
      rethrow;
    }
  }

  void _checkOwner() {
    if (expectedOwner != profileStore.context.owner) {
      throw const RestoreRefused(
        'The active profile changed during backup/restore.',
      );
    }
  }

  static Map<String, Object?> _decodeMap(String? raw) {
    if (raw == null) return <String, Object?>{};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidRecord);
    }
    return decoded.cast<String, Object?>();
  }

  static Map<String, Object?> _profileLocalRecord(ProfileNote note) => {
        ...note.toPortable(),
        'dirty': note.dirty,
        'remoteProtected': note.remoteProtected,
        'writeRetry': note.writeRetry,
        'serverVersion': note.serverVersion,
        'syncedSig': note.syncedSig,
      };

  static ProfileNote _profileNoteFromRecord(Map<String, Object?> record) {
    final sealed = record.containsKey('payload') || record.containsKey('encV');
    final portable = <String, dynamic>{
      'id': record['id'],
      'kind': record['kind'],
      'title': record['title'],
      'body': record['body'],
      'items': record['items'],
      'pinned': record['pinned'],
      'important': record['important'],
      'deleted': record['deleted'],
      'createdAt': record['createdAt'],
      'updatedAt': record['updatedAt'],
      if (sealed) 'encV': record['encV'],
      if (sealed) 'payload': record['payload'],
    };
    return ProfileNote.fromPortable(
      portable,
      dirty: (record['dirty'] as bool?) ?? true,
      remoteProtected: (record['remoteProtected'] as bool?) ?? false,
      writeRetry: (record['writeRetry'] as bool?) ?? false,
      serverVersion: (record['serverVersion'] as int?) ?? 0,
      syncedSig: (record['syncedSig'] as String?) ?? '',
    );
  }

  @override
  Future<Map<String, Object?>?> current(String id) async {
    _checkOwner();
    final snapshot = await profileStore.read();
    final note = snapshot.notes[id];
    return note == null ? null : _profileLocalRecord(note);
  }

  @override
  Future<RestoreMarker?> readMarker() async {
    _checkOwner();
    final records = await _fence.readSnapshot(_stageContext);
    final raw = records[_markerKey];
    if (raw == null) return null;
    return RestoreMarker.fromJson(_decodeMap(raw));
  }

  @override
  Future<bool> claimMarker(RestoreMarker marker) async {
    _checkOwner();
    try {
      await _fence.compareAndCommit(
        expected: _stageContext,
        expectedRecords: const {_markerKey: null},
        puts: {_markerKey: jsonEncode(marker.toJson())},
      );
      return true;
    } on BrowserRecordException catch (error) {
      if (error.code == BrowserRecordFailure.preimageMismatch) return false;
      rethrow;
    }
  }

  @override
  Future<bool> transitionMarker(
    RestoreMarker expected,
    RestoreMarker next,
  ) async {
    _checkOwner();
    try {
      await _fence.compareAndCommit(
        expected: _stageContext,
        expectedRecords: {_markerKey: jsonEncode(expected.toJson())},
        puts: {_markerKey: jsonEncode(next.toJson())},
      );
      return true;
    } on BrowserRecordException catch (error) {
      if (error.code == BrowserRecordFailure.preimageMismatch) return false;
      rethrow;
    }
  }

  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) async {
    _checkOwner();
    try {
      await _fence.compareAndCommit(
        expected: _stageContext,
        expectedRecords: {_markerKey: jsonEncode(expected.toJson())},
        deletes: const {_markerKey},
      );
      return true;
    } on BrowserRecordException catch (error) {
      if (error.code == BrowserRecordFailure.preimageMismatch) return false;
      rethrow;
    }
  }

  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
    String operationId,
    Future<T> Function() action,
  ) async {
    _checkOwner();
    final locks = _webLocks;
    if (locks == null) {
      throw const RestoreRefused(
        'Staging lock is unavailable in this browser context.',
      );
    }
    final lockName = '${databaseName(expectedOwner)}:staging:$operationId';
    final done = Completer<StagingLockResult<T>>();
    final promise = locks.request(
      lockName.toJS,
      _WebLockOptions(mode: 'exclusive'.toJS, ifAvailable: true.toJS),
      ((JSAny? lock) {
        if (lock == null) {
          if (!done.isCompleted) {
            done.complete(StagingLockResult<T>.busy());
          }
          return Future<void>.value().toJS;
        }
        final hold = Completer<void>();
        () async {
          try {
            final value = await action();
            if (!done.isCompleted) {
              done.complete(StagingLockResult<T>.acquired(value));
            }
          } catch (error, stackTrace) {
            if (!done.isCompleted) {
              done.completeError(error, stackTrace);
            }
          } finally {
            if (!hold.isCompleted) hold.complete();
          }
        }();
        return hold.future.toJS;
      }).toJS,
    );
    promise.toDart.catchError((Object error, StackTrace stackTrace) {
      if (!done.isCompleted) {
        done.completeError(error, stackTrace);
      }
      return null;
    });
    try {
      final result = await done.future;
      await promise.toDart;
      return result;
    } catch (_) {
      try {
        await promise.toDart;
      } catch (_) {}
      rethrow;
    }
  }

  @override
  Future<void> discardBackups(String operationId) => deleteBackups(operationId);

  @override
  Future<void> stage(
    String operationId,
    String id,
    Map<String, Object?> record,
  ) async {
    _checkOwner();
    final key = _stageKey(operationId);
    for (var attempt = 0; attempt < _maxCasRetries; attempt++) {
      final records = await _fence.readSnapshot(_stageContext);
      final before = records[key];
      final map = _decodeMap(before);
      map[id] = record;
      try {
        await _fence.compareAndCommit(
          expected: _stageContext,
          expectedRecords: {key: before},
          puts: {key: jsonEncode(map)},
        );
        return;
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.preimageMismatch ||
            attempt == _maxCasRetries - 1) {
          rethrow;
        }
      }
    }
  }

  @override
  Future<Map<String, Object?>?> staged(String operationId, String id) async {
    _checkOwner();
    final records = await _fence.readSnapshot(_stageContext);
    final raw = records[_stageKey(operationId)];
    if (raw == null) return null;
    final entry = _decodeMap(raw)[id];
    if (entry == null) return null;
    if (entry is! Map) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidRecord);
    }
    return entry.cast<String, Object?>();
  }

  @override
  Future<void> discardStaged(String operationId) async {
    _checkOwner();
    await _fence.commitBatch(
      expected: _stageContext,
      deletes: {_stageKey(operationId)},
    );
  }

  @override
  Future<BackupEntry?> readBackup(String operationId, String id) async {
    _checkOwner();
    final records = await _fence.readSnapshot(_stageContext);
    final raw = records[_backupKey(operationId)];
    if (raw == null) return null;
    final map = _decodeMap(raw);
    if (!map.containsKey(id)) return null;
    final value = map[id];
    if (value == null) return const BackupEntry(null);
    if (value is! Map) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidRecord);
    }
    return BackupEntry(value.cast<String, Object?>());
  }

  @override
  Future<void> backup(
    String operationId,
    String id,
    Map<String, Object?>? previous,
  ) async {
    _checkOwner();
    final key = _backupKey(operationId);
    for (var attempt = 0; attempt < _maxCasRetries; attempt++) {
      final records = await _fence.readSnapshot(_stageContext);
      final before = records[key];
      final map = _decodeMap(before);
      // Write-once per (operationId, id): preserve the original snapshot.
      if (map.containsKey(id)) return;
      map[id] = previous;
      try {
        await _fence.compareAndCommit(
          expected: _stageContext,
          expectedRecords: {key: before},
          puts: {key: jsonEncode(map)},
        );
        return;
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.preimageMismatch ||
            attempt == _maxCasRetries - 1) {
          rethrow;
        }
      }
    }
  }

  @override
  Future<void> recordReconciliation(
    String operationId,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  }) async {
    _checkOwner();
    final key = _reconcileKey(operationId);
    final observedBytes =
        utf8.encode(RestoreCoordinator.canonicalRecordJson(observedRecord));
    final observedSha256 = const DartSha256()
        .hashSync(observedBytes)
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    for (var attempt = 0; attempt < _maxCasRetries; attempt++) {
      final records = await _fence.readSnapshot(_stageContext);
      final before = records[key];
      final map = _decodeMap(before);
      if (map.containsKey(id)) return;
      map[id] = {
        'outcome': outcome,
        'staged': stagedRecord,
        'observedSha256': observedSha256,
      };
      try {
        await _fence.compareAndCommit(
          expected: _stageContext,
          expectedRecords: {key: before},
          puts: {key: jsonEncode(map)},
        );
        return;
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.preimageMismatch ||
            attempt == _maxCasRetries - 1) {
          rethrow;
        }
      }
    }
  }

  /// Reads reconciliation records saved when resume preserved newer edits.
  Future<Map<String, Map<String, Object?>>?> readReconciliations(
    String operationId,
  ) async {
    _checkOwner();
    final records = await _fence.readSnapshot(_stageContext);
    final raw = records[_reconcileKey(operationId)];
    if (raw == null) return null;
    final map = _decodeMap(raw);
    return {
      for (final entry in map.entries)
        entry.key: (entry.value as Map).cast<String, Object?>(),
    };
  }

  /// Reads the backed-up previous records kept for [operationId].
  Future<Map<String, Map<String, Object?>?>?> readBackups(
    String operationId,
  ) async {
    _checkOwner();
    final records = await _fence.readSnapshot(_stageContext);
    final raw = records[_backupKey(operationId)];
    if (raw == null) return null;
    final map = _decodeMap(raw);
    return {
      for (final entry in map.entries)
        entry.key: entry.value == null
            ? null
            : (entry.value as Map).cast<String, Object?>(),
    };
  }

  /// Removes stored backups and reconciliation entries for [operationId] once
  /// the caller confirms recovery.
  Future<void> deleteBackups(String operationId) async {
    _checkOwner();
    await _fence.commitBatch(
      expected: _stageContext,
      deletes: {_backupKey(operationId), _reconcileKey(operationId)},
    );
  }

  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) async {
    _checkOwner();
    final note = _profileNoteFromRecord(record);
    if (note.id != id) {
      throw const RestoreRefused('Restore record id mismatch.');
    }
    for (var attempt = 0; attempt < _maxCasRetries; attempt++) {
      final before = await profileStore.read();
      if (before.push != null) {
        throw const RestoreRefused(
          'Pending cloud edits exist. Settle them before restoring.',
        );
      }
      final existing = before.notes[id];
      final existingRecord =
          existing == null ? null : _profileLocalRecord(existing);
      if (!RestoreCoordinator.restoreRecordsEqual(existingRecord, expected)) {
        return false;
      }
      try {
        await profileStore.commit(before, [note]);
        return true;
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.preimageMismatch ||
            attempt == _maxCasRetries - 1) {
          rethrow;
        }
      }
    }
    return false;
  }

  void close() => _boundary.close();
}

/// High-level browser adapter combining [ProfileStore], `ExportWriter`,
/// `ImportValidator`, and `RestoreCoordinator` with isolated IndexedDB staging.
///
/// Safety guarantees:
/// - Requires exact owner binding (`expectedOwner == store.context.owner`).
/// - Refuses `restore` while `before.push != null` (pending outbox edits must
///   never be clobbered or interleaved with restore).
/// - Preflights `BrowserRecordBoundary.maxRecords` and `maxBytes` (including
///   `ProfileStore`'s 410,000-byte dirty reserve) before writing any marker.
/// - Leaves `before.notes` and `before.push` completely untouched on refused,
///   canceled, or pre-commit failed imports.
final class BrowserBackupAdapter {
  BrowserBackupAdapter({
    required this.store,
    required this.expectedOwner,
    this.stageStore,
    DateTime Function()? clock,
    Random? random,
  })  : _clock = clock ?? DateTime.now,
        _random = random ?? Random.secure();

  final ProfileStore store;
  final String expectedOwner;

  /// Optional caller-owned staging store (for example, to inject failures in
  /// tests or reuse a single connection across `resume()`). When omitted, a
  /// `BrowserRestoreStageStore` is opened and closed per operation.
  final RestoreStore? stageStore;
  final DateTime Function() _clock;
  final Random _random;

  void _checkOwner() {
    if (expectedOwner != store.context.owner) {
      throw const RestoreRefused(
        'The active profile does not match the requested account.',
      );
    }
  }

  Future<T> _withStage<T>(Future<T> Function(RestoreStore stage) action) async {
    _checkOwner();
    final supplied = stageStore;
    if (supplied != null) return action(supplied);
    final opened = await BrowserRestoreStageStore.open(
      profileStore: store,
      expectedOwner: expectedOwner,
    );
    try {
      return await action(opened);
    } finally {
      opened.close();
    }
  }

  /// Exports all notes (including tombstones and sealed rows) from [store].
  Future<ExportResult> exportArchive(
    ExportTarget target, {
    ArchiveKey? key,
    ArchiveVault? vault,
    ExportCancel? cancel,
    void Function(int written, int total)? onProgress,
    Future<List<int>> Function()? nonceGenerator,
  }) async {
    _checkOwner();
    final snapshot = await store.read();
    final ids = snapshot.notes.keys.toList()..sort();
    final sources = [
      for (final id in ids)
        ArchiveSource(portableNoteFromProfile(snapshot.notes[id]!)),
    ];
    return ExportWriter(clock: _clock).write(
      target,
      sources,
      key: key,
      vault: vault,
      cancel: cancel,
      onProgress: onProgress,
      nonceGenerator: nonceGenerator,
    );
  }

  /// Inspects an archive against the current [ProfileStore] snapshot without
  /// writing anything to either database.
  Future<ImportPreview> inspect(
    ArchiveByteSource source, {
    Future<ArchiveKey> Function(ArchiveHeader header)? unlock,
  }) async {
    _checkOwner();
    final snapshot = await store.read();
    return ImportValidator.inspect(
      source,
      local: ProfileLocalNotesView(snapshot),
      unlock: unlock,
    );
  }

  /// Restores an approved archive into [store] through isolated staging.
  Future<RestoreResult> restore(
    ArchiveByteSource Function() open, {
    required ImportPreview approved,
    Map<String, ConflictChoice> choices = const {},
    ArchiveKey? key,
    ExportCancel? cancel,
  }) async {
    _checkOwner();
    final before = await store.read();
    if (before.push != null) {
      throw const RestoreRefused(
        'Pending cloud edits exist. Settle them before restoring.',
      );
    }
    final reviewedRecords = Map<String, Map<String, Object?>?>.unmodifiable({
      for (final id in {...approved.added, ...approved.conflicts})
        id: before.notes[id] == null
            ? null
            : BrowserRestoreStageStore._profileLocalRecord(before.notes[id]!),
    });
    return _withStage((stage) {
      final coordinator = RestoreCoordinator(stage, random: _random);
      return coordinator.restore(
        open,
        approved: approved,
        local: ProfileLocalNotesView(before),
        choices: choices,
        reviewedRecords: reviewedRecords,
        key: key,
        cancel: cancel,
        preflight: (planned) => _preflightCapacity(before, planned),
      );
    });
  }

  /// Finishes (`committing` / `cleanup`) or rolls back (`staging`) an
  /// interrupted restore for [expectedOwner].
  Future<String?> resume() => _withStage(
        (stage) => RestoreCoordinator(stage, random: _random).resume(),
      );

  /// Mirrors `ProfileSnapshot._encode` and `ProfileStore._write` bounds so an
  /// over-capacity restore is refused before any staging marker is written.
  static Future<void> _preflightCapacity(
    ProfileSnapshot before,
    List<PortableNote> planned,
  ) async {
    if (before.push != null) {
      throw const RestoreRefused(
        'Pending cloud edits exist. Settle them before restoring.',
      );
    }
    final rows = Map<String, ProfileNote>.of(before.notes);
    for (final note in planned) {
      rows[note.id] = profileNoteFromPortable(note, dirty: true);
    }
    if (rows.length > BrowserRecordBoundary.maxRecords) {
      throw const RestoreRefused(
        'This archive exceeds the browser note count limit.',
      );
    }
    final encodedBytes = _estimateProfileBytes(rows, before.pullCursor);
    final priorBytes = _estimateProfileBytes(before.notes, before.pullCursor);
    const reserved = 410000;
    final hasDirtyUnlocked =
        rows.values.any((note) => note.dirty && !note.locked);
    final priorHasDirtyUnlocked =
        before.notes.values.any((note) => note.dirty && !note.locked);
    if (encodedBytes > BrowserRecordBoundary.maxBytes) {
      throw const RestoreRefused(
        'This archive exceeds the browser storage limit.',
      );
    }
    if (hasDirtyUnlocked &&
        encodedBytes > BrowserRecordBoundary.maxBytes - reserved &&
        (encodedBytes > priorBytes || !priorHasDirtyUnlocked)) {
      throw const RestoreRefused(
        'This archive exceeds the browser storage limit with sync headroom.',
      );
    }
  }

  static int _estimateProfileBytes(
    Map<String, ProfileNote> rows,
    int pullCursor,
  ) {
    final ids = rows.keys.toList()..sort();
    final cursor = pullCursor == 0 ? '' : ',"pullCursor":$pullCursor';
    var bytes = utf8.encode('profile/notes/v1').length +
        '{"schema":1,"notes":['.length +
        cursor.length +
        2;
    for (final id in ids) {
      final note = rows[id]!;
      final row = jsonEncode({
        'note': note.toPortable(),
        'dirty': note.dirty,
        if (note.remoteProtected) 'remoteProtected': true,
        if (note.writeRetry) 'writeRetry': true,
        'serverVersion': note.serverVersion,
        'syncedSig': note.syncedSig,
      });
      bytes += utf8.encode(row).length + (id == ids.first ? 0 : 1);
    }
    return bytes;
  }
}
