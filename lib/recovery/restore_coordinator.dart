import 'dart:convert';
import 'dart:math';

import 'archive_manifest.dart';
import 'export_writer.dart';
import 'import_validator.dart';

/// What to do with a note that exists here with different content. There is
/// no merge choice: one whole version is kept, the other is preserved.
enum ConflictChoice { keepDevice, useArchive }

/// `staging`: copies are being prepared; the target is untouched.
/// `committing`: staged copies are being written; finish on resume.
/// `cleanup`: every copy is written; only staged data remains to discard.
enum RestorePhase { staging, committing, cleanup }

/// Distinguishes an unrecorded backup (`null` from `readBackup`) from a backup
/// recorded for a note that did not exist before restore (`BackupEntry(null)`).
class BackupEntry {
  const BackupEntry(this.previous);
  final Map<String, Object?>? previous;
}

/// Outcome of attempting to acquire an exclusive non-blocking staging lock.
/// Uses an explicit [acquired] bit so nullable `T` results remain unambiguous.
class StagingLockResult<T> {
  const StagingLockResult.acquired(this.value) : acquired = true;
  const StagingLockResult.busy()
      : acquired = false,
        value = null;

  final bool acquired;
  final T? value;
}

/// The durable record of a restore in progress. It is written before the first
/// change to the target, so a restart/reload can finish or undo the restore.
///
/// [appliedIds] and [preservedIds] track per-item completion inside
/// `committing` so a repeat resume never replays an already-applied record
/// over a later edit. Empty lists are omitted from JSON so legacy 3-field
/// markers stay valid.
class RestoreMarker {
  const RestoreMarker({
    required this.operationId,
    required this.phase,
    required this.ids,
    this.appliedIds = const [],
    this.preservedIds = const [],
  });

  final String operationId;
  final RestorePhase phase;

  /// The notes this restore writes, in order.
  final List<String> ids;

  /// Ids whose archive record has already been applied (or matched).
  final List<String> appliedIds;

  /// Ids whose newer device edit was preserved instead of overwritten.
  final List<String> preservedIds;

  RestoreMarker withProgress({
    RestorePhase? phase,
    List<String>? appliedIds,
    List<String>? preservedIds,
  }) =>
      RestoreMarker(
        operationId: operationId,
        phase: phase ?? this.phase,
        ids: ids,
        appliedIds: List<String>.unmodifiable(appliedIds ?? this.appliedIds),
        preservedIds:
            List<String>.unmodifiable(preservedIds ?? this.preservedIds),
      );

  Map<String, Object> toJson() => {
        'operationId': operationId,
        'phase': phase.name,
        'ids': ids,
        if (appliedIds.isNotEmpty) 'appliedIds': appliedIds,
        if (preservedIds.isNotEmpty) 'preservedIds': preservedIds,
      };

  static const _allowedKeys = {
    'operationId',
    'phase',
    'ids',
    'appliedIds',
    'preservedIds',
  };

  static List<String> _parseSubset(
    Object? raw,
    Set<String> allowed,
    String label,
  ) {
    if (raw == null) return const [];
    if (raw is! List || raw.any((id) => id is! String)) {
      throw FormatException('Invalid restore marker $label');
    }
    final list = raw.cast<String>();
    final seen = <String>{};
    for (final id in list) {
      if (!allowed.contains(id) || !seen.add(id)) {
        throw FormatException('Invalid restore marker $label');
      }
    }
    return List<String>.unmodifiable(list);
  }

  static RestoreMarker fromJson(Map<String, Object?> json) {
    if (!json.keys.every(_allowedKeys.contains) ||
        json['operationId'] is! String ||
        json['phase'] is! String ||
        json['ids'] is! List ||
        (json['ids'] as List).any((id) => id is! String)) {
      throw const FormatException('Invalid restore marker');
    }
    final ids = List<String>.unmodifiable((json['ids'] as List).cast<String>());
    final idSet = ids.toSet();
    final appliedIds = _parseSubset(json['appliedIds'], idSet, 'appliedIds');
    final preservedIds =
        _parseSubset(json['preservedIds'], idSet, 'preservedIds');
    if (appliedIds.any(preservedIds.contains)) {
      throw const FormatException('Invalid restore marker progress');
    }
    return RestoreMarker(
      operationId: json['operationId'] as String,
      phase: RestorePhase.values.byName(json['phase'] as String),
      ids: ids,
      appliedIds: appliedIds,
      preservedIds: preservedIds,
    );
  }
}

/// The isolated persistence a restore runs against. Every method is one
/// persistence boundary: a crash or page reload may happen before or after any
/// of them. Marker admission, phase transitions, progress recording, and
/// cleanup are atomic compare-and-set operations scoped to one marker value.
abstract class RestoreStore {
  /// The note currently in the target, as the device stores it.
  Future<Map<String, Object?>?> current(String id);

  Future<RestoreMarker?> readMarker();

  /// Atomically writes [marker] only if no marker currently exists.
  /// Returns `true` when claimed, `false` if another operation owns it.
  Future<bool> claimMarker(RestoreMarker marker);

  /// Atomically replaces the marker with [next] only if it matches [expected].
  /// Returns `true` when transitioned, `false` on mismatch.
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next);

  /// Atomically deletes the marker only if it matches [expected].
  /// Returns `true` when cleared, `false` on mismatch.
  Future<bool> clearMarkerIfMatches(RestoreMarker expected);

  /// Acquires an exclusive non-blocking lock scoped to [operationId] covering
  /// staging, marker transitions, normal and resumed commits, and cleanup.
  /// Returns `StagingLockResult.busy()` without running [action] when another
  /// live owner holds the lock.
  Future<StagingLockResult<T>> withStagingLock<T>(
    String operationId,
    Future<T> Function() action,
  );

  /// Staged copies live apart from the target until commit.
  Future<void> stage(
    String operationId,
    String id,
    Map<String, Object?> record,
  );
  Future<Map<String, Object?>?> staged(String operationId, String id);
  Future<void> discardStaged(String operationId);

  /// Removes pre-commit backup entries written for an aborted `staging` op.
  Future<void> discardBackups(String operationId);

  /// Returns `null` when no backup was recorded yet for ([operationId], [id]),
  /// `BackupEntry(null)` when the note did not exist prior to restore, or
  /// `BackupEntry(record)` holding the pre-restore target record.
  Future<BackupEntry?> readBackup(String operationId, String id);

  /// Keeps the target's previous version of [id] before it is replaced.
  /// Write-once per ([operationId], [id]): an existing backup is never
  /// overwritten. [previous] is null when the note did not exist here.
  Future<void> backup(
    String operationId,
    String id,
    Map<String, Object?>? previous,
  );

  /// Records durable reconciliation evidence when resume detects a newer
  /// target edit or missing baseline and preserves the device record instead
  /// of overwriting with [stagedRecord].
  Future<void> recordReconciliation(
    String operationId,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  });

  /// Atomically replaces the target's record for [id] with [record] only if
  /// the current target record matches [expected] (`null` means absent).
  /// Returns `true` when written, `false` if the target changed concurrently.
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  });
}

class RestoreRefused implements Exception {
  const RestoreRefused(this.message);
  final String message;
  @override
  String toString() => message;
}

class RestoreCancelled implements Exception {
  const RestoreCancelled();
  @override
  String toString() => 'Restore cancelled';
}

class RestoreResult {
  const RestoreResult(
    this.operationId,
    this.written,
    this.kept, {
    this.preserved = const [],
  });
  final String operationId;

  /// Ids written from the archive. Their previous versions are kept in the
  /// store's backup for [operationId].
  final List<String> written;

  /// Conflicting ids left as they are on this device by user choice.
  final List<String> kept;

  /// Ids preserved untouched because a newer device edit appeared after the
  /// pre-restore backup was taken.
  final List<String> preserved;
}

/// Restores a validated archive in two durable phases, with no silent merge
/// (matching App C14).
class RestoreCoordinator {
  RestoreCoordinator(this.store, {Random? random})
      : _random = random ?? Random.secure();

  final RestoreStore store;
  final Random _random;

  /// [approved] is the preview the user reviewed. The archive [open] yields
  /// must be exactly that archive, on every read; a changed or replaced
  /// archive is refused before anything is written.
  ///
  /// Optional [reviewedRecords] supplies the exact immutable local device
  /// records (including sync metadata; `null` means expected absent) captured
  /// when [local] was reviewed for conflict decisions. When supplied, restore
  /// binds its write-once backup and conditional commit preimage directly to
  /// [reviewedRecords] without re-sampling live storage during staging.
  /// Optional [preflight] runs after the archive is verified against
  /// [approved] and before the `staging` marker is claimed, so target-specific
  /// checks (owner binding, pending outbox, capacity) refuse without writing.
  /// Optional [cancel] is honored only before `RestorePhase.committing` is
  /// committed; any staged copies created before cancellation are discarded.
  Future<RestoreResult> restore(
    ArchiveByteSource Function() open, {
    required ImportPreview approved,
    required LocalNotesView local,
    Map<String, ConflictChoice> choices = const {},
    Map<String, Map<String, Object?>?>? reviewedRecords,
    ArchiveKey? key,
    ExportCancel? cancel,
    Future<void> Function(List<PortableNote> planned)? preflight,
  }) async {
    if (await store.readMarker() != null) {
      throw const RestoreRefused(
        'An earlier restore has not finished. Finish it before starting another.',
      );
    }
    final approvedDigest = approved.digest;
    if (!approved.canRestore || approvedDigest == null) {
      throw const RestoreRefused('This archive cannot be restored as it is.');
    }
    if (cancel?.isCancelled ?? false) throw const RestoreCancelled();
    final preview = await ImportValidator.inspect(
      open(),
      local: local,
      unlock: key == null ? null : (_) async => key,
    );
    if (preview.digest != approvedDigest) throw const RestoreRefused(_changed);
    if (!preview.canRestore) {
      throw const RestoreRefused('This archive cannot be restored as it is.');
    }
    if (!_preimagesMatch(approved, preview)) {
      throw const RestoreRefused(_localChanged);
    }
    final missing = preview.conflicts.where((id) => !choices.containsKey(id));
    if (missing.isNotEmpty) {
      throw RestoreRefused(
        'Choose what to keep for ${missing.length} note(s) that differ.',
      );
    }
    final kept = [
      for (final id in preview.conflicts)
        if (choices[id] == ConflictChoice.keepDevice) id,
    ];
    final ids = [
      ...preview.added,
      for (final id in preview.conflicts)
        if (choices[id] == ConflictChoice.useArchive) id,
    ];
    if (cancel?.isCancelled ?? false) throw const RestoreCancelled();

    // The archive read for staging must be the approved one. Entries are
    // checked against this manifest's checksums as they are read.
    final reader = ArchiveReader(open());
    final header = await reader.readHeader();
    if (header.encrypted) {
      if (key == null) {
        throw const ArchiveFormatException(
          'key_required',
          'Enter the export password',
        );
      }
      reader.useKey(key);
    }
    final manifest = await reader.readManifest();
    if (archiveDigest(reader) != approvedDigest) {
      throw const RestoreRefused(_changed);
    }
    if (manifest.entries.any((entry) => entry.sealed)) {
      throw const RestoreRefused(
        'Encrypted vault notes cannot be restored from an archive yet.',
      );
    }

    final wanted = ids.toSet();
    final plannedById = <String, ArchivedNote>{};
    for (final entry in manifest.entries) {
      final archived = await reader.readEntry(entry);
      if (archived.sealed) {
        throw const RestoreRefused(
          'Encrypted vault notes cannot be restored from an archive yet.',
        );
      }
      if (wanted.contains(entry.id)) {
        plannedById[entry.id] = archived;
      }
      if (cancel?.isCancelled ?? false) throw const RestoreCancelled();
    }
    await reader.readTrailer(manifest);
    if (preflight != null) {
      await preflight([for (final id in ids) plannedById[id]!.note]);
    }
    if (cancel?.isCancelled ?? false) throw const RestoreCancelled();

    final operationId = _operationId();
    final stagingMarker = RestoreMarker(
      operationId: operationId,
      phase: RestorePhase.staging,
      ids: ids,
    );
    // Hold exclusive operation authority continuously from `claimMarker`
    // through staging, backup capture, committing, progress recording, and
    // cleanup so a delayed writer can never race with another tab's resume or
    // outlive its cleared marker.
    final locked = await store.withStagingLock<RestoreResult>(
      operationId,
      () async {
        // Atomic admission: only one operation may claim the marker.
        if (!await store.claimMarker(stagingMarker)) {
          throw const RestoreRefused(
            'An earlier restore has not finished. Finish it before starting another.',
          );
        }
        try {
          for (final id in ids) {
            if (cancel?.isCancelled ?? false) throw const RestoreCancelled();
            await store.stage(
              operationId,
              id,
              restoreRecord(plannedById[id]!),
            );
            // Bind the write-once backup and conditional commit preimage to the
            // immutable record covered by the conflict review — never accept a
            // fresh live read during staging as a new authorized baseline.
            final Map<String, Object?>? expectedBaseline;
            if (reviewedRecords != null) {
              if (!reviewedRecords.containsKey(id)) {
                await _abortStaging(stagingMarker);
                throw const RestoreRefused(_localChanged);
              }
              expectedBaseline = reviewedRecords[id];
            } else {
              final reviewedPortable = local.byId(id);
              if (reviewedPortable == null) {
                expectedBaseline = null;
              } else {
                final live = await store.current(id);
                if (live == null || !_portableMatches(live, reviewedPortable)) {
                  await _abortStaging(stagingMarker);
                  throw const RestoreRefused(_localChanged);
                }
                expectedBaseline = live;
              }
            }
            await store.backup(operationId, id, expectedBaseline);
          }
          if (cancel?.isCancelled ?? false) throw const RestoreCancelled();
        } on RestoreCancelled {
          await _abortStaging(stagingMarker);
          rethrow;
        }

        final committingMarker =
            stagingMarker.withProgress(phase: RestorePhase.committing);
        if (!await store.transitionMarker(stagingMarker, committingMarker)) {
          // Another operation cleared or superseded this staging marker before
          // commit. Never modify the marker; discard only our own staging
          // artifacts if this operation is no longer active.
          if ((await store.readMarker())?.operationId != operationId) {
            await store.discardStaged(operationId);
            await store.discardBackups(operationId);
          }
          throw const RestoreRefused(
            'This restore was interrupted before commit. Review and try again.',
          );
        }
        final outcome = await _commit(committingMarker);
        return RestoreResult(
          operationId,
          outcome.applied,
          kept,
          preserved: outcome.preserved,
        );
      },
    );
    if (!locked.acquired || locked.value == null) {
      throw const RestoreRefused(
        'An earlier restore has not finished. Finish it before starting another.',
      );
    }
    return locked.value!;
  }

  /// Finishes or undoes a restore a crash or reload interrupted. Returns the
  /// finished operation id, or null when nothing was pending or it was undone.
  Future<String?> resume() async {
    for (var attempt = 0; attempt < 8; attempt++) {
      final marker = await store.readMarker();
      if (marker == null) return null;
      // Acquire exclusive operation authority BEFORE acting on any phase and
      // re-read the marker while holding the lock.
      final locked = await store.withStagingLock<({bool done, String? op})>(
        marker.operationId,
        () async {
          final current = await store.readMarker();
          if (current == null || current.operationId != marker.operationId) {
            return (done: true, op: null);
          }
          switch (current.phase) {
            case RestorePhase.staging:
              final cleared = await _abortStaging(current);
              if (cleared) return (done: true, op: null);
              return (done: false, op: null);
            case RestorePhase.committing:
              await _commit(current);
              return (done: true, op: current.operationId);
            case RestorePhase.cleanup:
              await _cleanupAfterCommit(current);
              return (done: true, op: current.operationId);
          }
        },
      );
      if (!locked.acquired) {
        throw const RestoreRefused(
          'Another tab is currently running this restore. Wait for it to finish or close that tab before resuming.',
        );
      }
      if (locked.value!.done) return locked.value!.op;
    }
    throw const RestoreRefused(
      'The active restore changed repeatedly. Retry resume.',
    );
  }

  Future<({List<String> applied, List<String> preserved})> _commit(
    RestoreMarker initial,
  ) async {
    var marker = initial;
    final op = initial.operationId;

    Future<bool> advance({
      RestorePhase? phase,
      String? addApplied,
      String? addPreserved,
    }) async {
      for (var attempt = 0; attempt < 8; attempt++) {
        final applied = List<String>.of(marker.appliedIds);
        final preserved = List<String>.of(marker.preservedIds);
        if (addApplied != null &&
            !applied.contains(addApplied) &&
            !preserved.contains(addApplied)) {
          applied.add(addApplied);
        }
        if (addPreserved != null &&
            !preserved.contains(addPreserved) &&
            !applied.contains(addPreserved)) {
          preserved.add(addPreserved);
        }
        final next = marker.withProgress(
          phase: phase,
          appliedIds: applied,
          preservedIds: preserved,
        );
        if (next.phase == marker.phase &&
            _sameList(next.appliedIds, marker.appliedIds) &&
            _sameList(next.preservedIds, marker.preservedIds)) {
          return true;
        }
        if (await store.transitionMarker(marker, next)) {
          marker = next;
          return true;
        }
        final fresh = await store.readMarker();
        if (fresh == null || fresh.operationId != op) {
          return false;
        }
        marker = fresh;
        if (fresh.phase == RestorePhase.cleanup) {
          return false;
        }
      }
      throw const RestoreRefused(
        'The active restore changed repeatedly. Retry resume.',
      );
    }

    Future<void> preserveNewerEdit(
      String id,
      Map<String, Object?> stagedRecord,
      Map<String, Object?> observed, {
      String outcome = 'preservedNewerEdit',
    }) async {
      await store.recordReconciliation(
        op,
        id,
        stagedRecord,
        observed,
        outcome: outcome,
      );
      await advance(addPreserved: id);
    }

    for (final id in initial.ids) {
      if (marker.phase != RestorePhase.committing) break;
      if (marker.appliedIds.contains(id) || marker.preservedIds.contains(id)) {
        continue;
      }
      final record = await store.staged(op, id);
      if (record == null) {
        final fresh = await store.readMarker();
        if (fresh == null || fresh.operationId != op) {
          return (
            applied: marker.appliedIds,
            preserved: marker.preservedIds,
          );
        }
        if (fresh.phase == RestorePhase.cleanup) {
          await _cleanupAfterCommit(fresh);
          return (
            applied: fresh.appliedIds,
            preserved: fresh.preservedIds,
          );
        }
        // A committing marker is only written after every copy was staged.
        throw const RestoreRefused(
          'The restore copy is incomplete. Your notes are unchanged by it.',
        );
      }

      var savedBackup = await store.readBackup(op, id);
      if (savedBackup == null) {
        // Legacy or incomplete `committing` marker without a pre-commit backup:
        // only an absent target can be created safely. Never treat an existing
        // differing note as the backup baseline and overwrite it.
        final current = await store.current(id);
        if (current != null) {
          if (restoreRecordsEqual(current, record)) {
            final active = await advance(addApplied: id);
            if (!active) break;
            continue;
          }
          await preserveNewerEdit(
            id,
            record,
            current,
            outcome: 'preservedMissingBaseline',
          );
          if (marker.phase != RestorePhase.committing) break;
          continue;
        }
        await store.backup(op, id, null);
        savedBackup = await store.readBackup(op, id);
        savedBackup ??= const BackupEntry(null);
      }

      final current = await store.current(id);
      if (restoreRecordsEqual(current, record)) {
        // Already durably applied (e.g., crash occurred before progress write).
        final active = await advance(addApplied: id);
        if (!active) break;
        continue;
      }

      if (restoreRecordsEqual(current, savedBackup.previous)) {
        final wrote = await store.putIfMatches(
          id,
          expected: savedBackup.previous,
          record: record,
        );
        if (wrote) {
          final active = await advance(addApplied: id);
          if (!active) break;
          continue;
        }
        // Concurrent edit landed between read and conditional commit.
        final latest = await store.current(id);
        if (restoreRecordsEqual(latest, record)) {
          final active = await advance(addApplied: id);
          if (!active) break;
          continue;
        }
        if (latest != null) {
          await preserveNewerEdit(id, record, latest);
        } else {
          await preserveNewerEdit(id, record, const <String, Object?>{});
        }
        if (marker.phase != RestorePhase.committing) break;
        continue;
      }

      // Target differs from both the immutable pre-restore backup and the
      // staged archive copy: a newer edit happened after backup. Preserve it
      // and retain durable reconciliation evidence.
      await preserveNewerEdit(id, record, current ?? const <String, Object?>{});
      if (marker.phase != RestorePhase.committing) break;
    }

    if (marker.phase == RestorePhase.committing) {
      await advance(phase: RestorePhase.cleanup);
    }
    if (marker.phase == RestorePhase.cleanup && marker.operationId == op) {
      await _cleanupAfterCommit(marker);
    } else {
      final fresh = await store.readMarker();
      if (fresh != null &&
          fresh.operationId == op &&
          fresh.phase == RestorePhase.cleanup) {
        await _cleanupAfterCommit(fresh);
      }
    }
    return (
      applied: marker.appliedIds,
      preserved: marker.preservedIds,
    );
  }

  /// Clears a `staging` marker FIRST before discarding staged records and
  /// pre-commit backups so a concurrent transition into `committing` can never
  /// run with missing items.
  Future<bool> _abortStaging(RestoreMarker expected) async {
    final cleared = await store.clearMarkerIfMatches(expected);
    if (cleared) {
      await store.discardStaged(expected.operationId);
      await store.discardBackups(expected.operationId);
      return true;
    }
    final fresh = await store.readMarker();
    if (fresh == null || fresh.operationId != expected.operationId) {
      await store.discardStaged(expected.operationId);
      await store.discardBackups(expected.operationId);
    }
    return false;
  }

  Future<void> _cleanupAfterCommit(RestoreMarker cleanupMarker) async {
    await store.discardStaged(cleanupMarker.operationId);
    await store.clearMarkerIfMatches(cleanupMarker);
  }

  static bool _sameList(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static Object? _canonicalize(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      return {for (final k in keys) k: _canonicalize(value[k])};
    }
    if (value is List) {
      return [for (final item in value) _canonicalize(item)];
    }
    return value;
  }

  /// Deterministic JSON serialization used for record equality and digests.
  static String canonicalRecordJson(Map<String, Object?>? record) =>
      jsonEncode(_canonicalize(record));

  /// Deep structural equality for persisted note records (treating `null` as
  /// absence).
  static bool restoreRecordsEqual(
    Map<String, Object?>? a,
    Map<String, Object?>? b,
  ) {
    if (a == null || b == null) return a == b;
    return canonicalRecordJson(a) == canonicalRecordJson(b);
  }

  static bool _preimagesMatch(ImportPreview approved, ImportPreview current) {
    if (!_sameList(approved.added, current.added) ||
        !_sameList(approved.conflicts, current.conflicts)) {
      return false;
    }
    if (approved.localPreimages.length != current.localPreimages.length) {
      return false;
    }
    for (final entry in approved.localPreimages.entries) {
      if (!current.localPreimages.containsKey(entry.key) ||
          current.localPreimages[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  static bool _portableMatches(
    Map<String, Object?> live,
    PortableNote reviewed,
  ) {
    final sealed = live.containsKey('payload') || live.containsKey('encV');
    final livePortable = <String, Object?>{
      'id': live['id'],
      'kind': live['kind'],
      'title': live['title'],
      'body': live['body'],
      'items': live['items'],
      'pinned': live['pinned'],
      'important': live['important'],
      'deleted': live['deleted'],
      'createdAt': live['createdAt'],
      'updatedAt': live['updatedAt'],
      if (sealed) 'encV': live['encV'],
      if (sealed) 'payload': live['payload'],
    };
    return canonicalRecordJson(livePortable) ==
        canonicalRecordJson(reviewed.toPortable());
  }

  static const _changed =
      'This archive changed after it was reviewed. Review it again.';
  static const _localChanged =
      'A note changed after this archive was reviewed. Review it again.';

  String _operationId() => List.generate(
        16,
        (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();

  /// The device record for an archived note: a clean local change for the next
  /// sync (`dirty: true`, `serverVersion: 0`, `syncedSig: ''`).
  static Map<String, Object?> restoreRecord(ArchivedNote archived) => {
        ...archived.note.toPortable(),
        'dirty': true,
        'remoteProtected': false,
        'writeRetry': false,
        'serverVersion': 0,
        'syncedSig': '',
      };
}
