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

/// The durable record of a restore in progress. It is written before the first
/// change to the target, so a restart/reload can finish or undo the restore.
class RestoreMarker {
  const RestoreMarker({
    required this.operationId,
    required this.phase,
    required this.ids,
  });

  final String operationId;
  final RestorePhase phase;

  /// The notes this restore writes, in order.
  final List<String> ids;

  Map<String, Object> toJson() => {
        'operationId': operationId,
        'phase': phase.name,
        'ids': ids,
      };

  static RestoreMarker fromJson(Map<String, Object?> json) {
    if (json.length != 3 ||
        json['operationId'] is! String ||
        json['phase'] is! String ||
        json['ids'] is! List ||
        (json['ids'] as List).any((id) => id is! String)) {
      throw const FormatException('Invalid restore marker');
    }
    return RestoreMarker(
      operationId: json['operationId'] as String,
      phase: RestorePhase.values.byName(json['phase'] as String),
      ids: List<String>.unmodifiable((json['ids'] as List).cast<String>()),
    );
  }
}

/// The isolated persistence a restore runs against. Every method is one
/// persistence boundary: a crash or page reload may happen before or after any
/// of them.
abstract class RestoreStore {
  /// The note currently in the target, as the device stores it.
  Future<Map<String, Object?>?> current(String id);

  Future<RestoreMarker?> readMarker();
  Future<void> writeMarker(RestoreMarker marker);
  Future<void> clearMarker();

  /// Staged copies live apart from the target until commit.
  Future<void> stage(
    String operationId,
    String id,
    Map<String, Object?> record,
  );
  Future<Map<String, Object?>?> staged(String operationId, String id);
  Future<void> discardStaged(String operationId);

  /// Keeps the target's previous version of [id] before it is replaced.
  /// [previous] is null when the note did not exist here.
  Future<bool> hasBackup(String operationId, String id);
  Future<void> backup(
    String operationId,
    String id,
    Map<String, Object?>? previous,
  );

  /// Replaces the target's record for [id].
  Future<void> put(String id, Map<String, Object?> record);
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
  const RestoreResult(this.operationId, this.written, this.kept);
  final String operationId;

  /// Ids written from the archive. Their previous versions are kept in the
  /// store's backup for [operationId].
  final List<String> written;

  /// Conflicting ids left as they are on this device.
  final List<String> kept;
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
  /// Optional [preflight] runs after the archive is verified against
  /// [approved] and before the `staging` marker is written, so target-specific
  /// checks (owner binding, pending outbox, capacity) refuse without writing.
  /// Optional [cancel] is honored only before `RestorePhase.committing` is
  /// written; any staged copies created before cancellation are discarded.
  Future<RestoreResult> restore(
    ArchiveByteSource Function() open, {
    required ImportPreview approved,
    required LocalNotesView local,
    Map<String, ConflictChoice> choices = const {},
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
    // Staging: the target is not touched.
    await store.writeMarker(
      RestoreMarker(
        operationId: operationId,
        phase: RestorePhase.staging,
        ids: ids,
      ),
    );
    try {
      for (final id in ids) {
        if (cancel?.isCancelled ?? false) throw const RestoreCancelled();
        await store.stage(operationId, id, restoreRecord(plannedById[id]!));
      }
      if (cancel?.isCancelled ?? false) throw const RestoreCancelled();
    } on RestoreCancelled {
      await _cleanup(operationId);
      rethrow;
    }

    await store.writeMarker(
      RestoreMarker(
        operationId: operationId,
        phase: RestorePhase.committing,
        ids: ids,
      ),
    );
    await _commit(operationId, ids);
    return RestoreResult(operationId, ids, kept);
  }

  /// Finishes or undoes a restore a crash or reload interrupted. Returns the
  /// finished operation id, or null when nothing was pending or it was undone.
  Future<String?> resume() async {
    final marker = await store.readMarker();
    if (marker == null) return null;
    switch (marker.phase) {
      case RestorePhase.staging:
        await _cleanup(marker.operationId);
        return null;
      case RestorePhase.committing:
        await _commit(marker.operationId, marker.ids);
      case RestorePhase.cleanup:
        await _cleanup(marker.operationId);
    }
    return marker.operationId;
  }

  Future<void> _commit(String operationId, List<String> ids) async {
    for (final id in ids) {
      final record = await store.staged(operationId, id);
      if (record == null) {
        // A committing marker is only written after every copy was staged.
        throw const RestoreRefused(
          'The restore copy is incomplete. Your notes are unchanged by it.',
        );
      }
      if (!await store.hasBackup(operationId, id)) {
        await store.backup(operationId, id, await store.current(id));
      }
      await store.put(id, record);
    }
    await store.writeMarker(
      RestoreMarker(
        operationId: operationId,
        phase: RestorePhase.cleanup,
        ids: ids,
      ),
    );
    await _cleanup(operationId);
  }

  Future<void> _cleanup(String operationId) async {
    await store.discardStaged(operationId);
    await store.clearMarker();
  }

  static const _changed =
      'This archive changed after it was reviewed. Review it again.';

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
