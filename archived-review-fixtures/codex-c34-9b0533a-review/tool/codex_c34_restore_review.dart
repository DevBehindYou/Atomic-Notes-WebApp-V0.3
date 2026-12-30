import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:atomic_notes_webapp/recovery/browser_backup_adapter.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:atomic_notes_webapp/recovery/restore_coordinator.dart';

@JS('location.replace')
external void visit(JSString path);

const firstId = '11111111-1111-4111-8111-111111111111';
const secondId = '22222222-2222-4222-8222-222222222222';
const stamp = '2026-01-02T03:04:05.678Z';
const bound = Duration(seconds: 12);

void require(bool ok) {
  if (!ok) throw StateError('Unexpected fixture setup state');
}

ProfileNote note(String id, String body) =>
    ProfileNote(id: id, createdAt: stamp, updatedAt: stamp, body: body, dirty: true);

Map<String, Object?> archiveRow(String id, String body) =>
    RestoreCoordinator.restoreRecord(ArchivedNote(
        PortableNote(id: id, createdAt: stamp, updatedAt: stamp, body: body), null));

Future<bool> resumePreservesNewerEdit() async {
  const ctx = BrowserOwnerContext(owner: 'c34-review-resume-synthetic', epoch: 1);
  final writer = await ProfileStore.open(ctx);
  final otherTab = await ProfileStore.open(ctx);
  final staging = await BrowserRestoreStageStore.open(profileStore: writer, expectedOwner: ctx.owner);
  const operation = 'interrupted-at-second-note';
  try {
    await writer.commit(await writer.read(), [note(firstId, 'before restore')]);
    // Recreate a durable checkpoint after the first put, before the second.
    const marker = RestoreMarker(
        operationId: operation, phase: RestorePhase.staging, ids: [firstId, secondId]);
    require(await staging.claimMarker(marker));
    final first = archiveRow(firstId, 'archive first');
    await staging.stage(operation, firstId, first);
    await staging.stage(operation, secondId, archiveRow(secondId, 'archive second'));
    require(await staging.transitionMarker(
      marker, marker.withProgress(phase: RestorePhase.committing)));
    final previous = await staging.current(firstId);
    await staging.backup(operation, firstId, previous);
    require(await staging.putIfMatches(firstId, expected: previous, record: first));
    require((await staging.current(secondId)) == null);
    staging.close();
    writer.close();

    await otherTab.commit(await otherTab.read(), [note(firstId, 'newer unsynced edit')]);
    require((await otherTab.read()).notes[firstId]?.body == 'newer unsynced edit');
    final recovered = await BrowserBackupAdapter(store: otherTab, expectedOwner: ctx.owner).resume();
    final finalNotes = (await otherTab.read()).notes;
    final review = await BrowserRestoreStageStore.open(profileStore: otherTab, expectedOwner: ctx.owner);
    try {
      final backups = await review.readBackups(operation);
      require(recovered == operation && finalNotes[secondId]?.body == 'archive second');
      require(await review.readMarker() == null);
      final reconciliation = await review.readReconciliations(operation);
      return finalNotes[firstId]?.body == 'newer unsynced edit' &&
          finalNotes[firstId]?.dirty == true &&
          backups?[firstId]?['body'] == 'before restore' &&
          reconciliation?[firstId]?['outcome'] == 'preservedNewerEdit';
    } finally {
      review.close();
    }
  } finally {
    otherTab.close();
  }
}

class ObservedStage implements RestoreStore {
  ObservedStage(this.inner, {this.onRead, this.afterClaim, this.afterStage, this.afterCommit});
  final RestoreStore inner;
  final Future<void> Function(RestoreMarker?)? onRead;
  final Future<void> Function(RestoreMarker)? afterClaim;
  final Future<void> Function(String)? afterStage;
  final Future<void> Function(RestoreMarker)? afterCommit;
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
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next) async {
    final transitioned = await inner.transitionMarker(expected, next);
    if (transitioned && next.phase == RestorePhase.committing) {
      await afterCommit?.call(next);
    }
    return transitioned;
  }

  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker marker) =>
      inner.clearMarkerIfMatches(marker);

  @override
  Future<Map<String, Object?>?> current(String id) => inner.current(id);

  @override
  Future<void> stage(String op, String id, Map<String, Object?> row) async {
    await inner.stage(op, id, row);
    await afterStage?.call(id);
  }

  @override
  Future<Map<String, Object?>?> staged(String op, String id) => inner.staged(op, id);

  @override
  Future<void> discardStaged(String op) => inner.discardStaged(op);

  @override
  Future<BackupEntry?> readBackup(String op, String id) => inner.readBackup(op, id);

  @override
  Future<void> backup(String op, String id, Map<String, Object?>? row) =>
      inner.backup(op, id, row);

  @override
  Future<void> recordReconciliation(String op, String id, Map<String, Object?> staged,
      Map<String, Object?> observed, {String outcome = 'preservedNewerEdit'}) =>
      inner.recordReconciliation(op, id, staged, observed, outcome: outcome);

  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
          String operationId, Future<T> Function() action) =>
      inner.withStagingLock(operationId, action);

  @override
  Future<void> discardBackups(String operationId) => inner.discardBackups(operationId);

  @override
  Future<bool> putIfMatches(String id,
          {required Map<String, Object?>? expected, required Map<String, Object?> record}) =>
      inner.putIfMatches(id, expected: expected, record: record);
}

Future<Uint8List> archived(String id, String body) async {
  final target = MemoryExportTarget();
  await ExportWriter(clock: () => DateTime.utc(2026, 1, 2)).write(
    target, [ArchiveSource(PortableNote(id: id, createdAt: stamp, updatedAt: stamp, body: body))]);
  return Uint8List.fromList(target.committed!);
}

Future<bool> restoreAdmissionKeepsOwner() async {
  const ctx = BrowserOwnerContext(owner: 'c34-review-race-synthetic', epoch: 1);
  final writerA = await ProfileStore.open(ctx);
  final writerB = await ProfileStore.open(ctx);
  final stageA = await BrowserRestoreStageStore.open(profileStore: writerA, expectedOwner: ctx.owner);
  final stageB = await BrowserRestoreStageStore.open(profileStore: writerB, expectedOwner: ctx.owner);
  final bSawEmpty = Completer<void>();
  final allowB = Completer<void>();
  final aClaimed = Completer<void>();
  final allowA = Completer<void>();
  try {
    final archiveA = await archived(firstId, 'archive A');
    final archiveB = await archived(secondId, 'archive B');
    final adapterA = BrowserBackupAdapter(store: writerA, expectedOwner: ctx.owner,
      stageStore: ObservedStage(stageA, afterClaim: (_) async {
        aClaimed.complete();
        await allowA.future;
      }));
    final adapterB = BrowserBackupAdapter(store: writerB, expectedOwner: ctx.owner,
      stageStore: ObservedStage(stageB, onRead: (marker) async {
        require(marker == null);
        bSawEmpty.complete();
        await allowB.future;
      }));
    final approvedA = await adapterA.inspect(ArchiveByteSource.bytes(archiveA));
    final approvedB = await adapterB.inspect(ArchiveByteSource.bytes(archiveB));
    final b = adapterB.restore(() => ArchiveByteSource.bytes(archiveB), approved: approvedB);
    await bSawEmpty.future.timeout(bound);
    final a = adapterA.restore(() => ArchiveByteSource.bytes(archiveA), approved: approvedA);
    await aClaimed.future.timeout(bound);
    final markerA = await stageA.readMarker();
    require(markerA?.phase == RestorePhase.staging && markerA?.ids.single == firstId);

    allowB.complete();
    final refused = await refusedRestore(b.timeout(bound));
    final retained = (await stageA.readMarker())?.operationId == markerA?.operationId;
    final untouched = (await writerB.read()).notes[secondId] == null;
    allowA.complete();
    final resultA = await a.timeout(bound);
    require(resultA.operationId == markerA?.operationId && resultA.written.single == firstId);
    return refused && retained && untouched && await stageA.readMarker() == null;
  } finally {
    if (!allowA.isCompleted) allowA.complete();
    if (!allowB.isCompleted) allowB.complete();
    stageA.close();
    stageB.close();
    writerA.close();
    writerB.close();
  }
}

Future<bool> refusedRestore(Future<Object?> action) async {
  try {
    await action;
    return false;
  } on RestoreRefused {
    return true;
  }
}

class Interrupted implements Exception {}

Future<bool> preservesEditAcrossWindow({required bool duringStaging}) async {
  final suffix = duringStaging ? 'during-staging' : 'after-transition';
  final ctx = BrowserOwnerContext(owner: 'c34-codex-$suffix', epoch: 1);
  final first = await ProfileStore.open(ctx);
  final second = await ProfileStore.open(ctx);
  final stage = await BrowserRestoreStageStore.open(profileStore: first, expectedOwner: ctx.owner);
  try {
    await first.commit(await first.read(), [note(firstId, 'reviewed device version')]);
    final bytes = await archived(firstId, 'archive version');
    final adapter = BrowserBackupAdapter(
      store: first,
      expectedOwner: ctx.owner,
      stageStore: ObservedStage(
        stage,
        afterStage: duringStaging ? (_) async {
          await second.commit(await second.read(), [note(firstId, 'newer dirty edit')]);
        } : null,
        afterCommit: duringStaging ? null : (_) async {
          await second.commit(await second.read(), [note(firstId, 'newer dirty edit')]);
          throw Interrupted();
        },
      ),
    );
    final approved = await adapter.inspect(ArchiveByteSource.bytes(bytes));
    require(approved.conflicts.single == firstId);
    Future<RestoreResult> restore() => adapter.restore(
      () => ArchiveByteSource.bytes(bytes),
      approved: approved,
      choices: {firstId: ConflictChoice.useArchive},
    );
    if (duringStaging) {
      try {
        await restore();
      } on RestoreRefused {
        return (await second.read()).notes[firstId]?.body == 'newer dirty edit';
      }
    } else {
      try {
        await restore();
        throw StateError('Checkpoint was not interrupted');
      } on Interrupted {
        final marker = await stage.readMarker();
        require(marker?.phase == RestorePhase.committing);
        final recovery = BrowserBackupAdapter(store: second, expectedOwner: ctx.owner);
        require(await recovery.resume() == marker!.operationId);
      }
    }
    final result = (await second.read()).notes[firstId];
    return result?.body == 'newer dirty edit' && result?.dirty == true;
  } finally {
    stage.close();
    first.close();
    second.close();
  }
}

Future<(bool, bool)> stagingSurvivesConcurrentResume() async {
  const ctx = BrowserOwnerContext(owner: 'c34-codex-active-staging', epoch: 1);
  final first = await ProfileStore.open(ctx);
  final second = await ProfileStore.open(ctx);
  final stage = await BrowserRestoreStageStore.open(profileStore: first, expectedOwner: ctx.owner);
  final staged = Completer<void>();
  final continueStage = Completer<void>();
  try {
    final bytes = await archived(firstId, 'staged value');
    final adapter = BrowserBackupAdapter(
      store: first,
      expectedOwner: ctx.owner,
      stageStore: ObservedStage(stage, afterStage: (_) async {
        staged.complete();
        await continueStage.future;
        throw Interrupted();
      }),
    );
    final approved = await adapter.inspect(ArchiveByteSource.bytes(bytes));
    final action = adapter.restore(
      () => ArchiveByteSource.bytes(bytes), approved: approved,
    ).then((_) => false, onError: (Object err, StackTrace stack) {
      if (err is Interrupted || err is RestoreRefused) return true;
      Error.throwWithStackTrace(err, stack);
    });
    await staged.future.timeout(bound);
    final marker = (await stage.readMarker())!;
    final recovery = BrowserBackupAdapter(store: second, expectedOwner: ctx.owner);
    final refused = await refusedRestore(recovery.resume().timeout(bound));
    final active = refused &&
      (await stage.readMarker())?.operationId == marker.operationId &&
      await stage.staged(marker.operationId, firstId) != null;
    continueStage.complete();
    require(await action.timeout(bound));
    final pendingAfterInterrupt = (await stage.readMarker())?.operationId == marker.operationId;
    final resumed = await recovery.resume();
    final abandoned = pendingAfterInterrupt && resumed == null &&
      await stage.readMarker() == null &&
      await stage.staged(marker.operationId, firstId) == null &&
      (await second.read()).notes[firstId] == null;
    return (active, abandoned);
  } finally {
    if (!continueStage.isCompleted) continueStage.complete();
    stage.close();
    first.close();
    second.close();
  }
}

Future<void> main() async {
  final results = <String, bool>{};
  Future<void> check(String name, Future<bool> Function() fixture) async {
    try {
      results[name] = await fixture().timeout(bound);
    } catch (error) {
      visit('/fail-setup-$name-${Uri.encodeComponent(error.runtimeType.toString())}'.toJS);
      rethrow;
    }
  }
  await check('resume', resumePreservesNewerEdit);
  await check('admission', restoreAdmissionKeepsOwner);
  await check('after-transition', () => preservesEditAcrossWindow(duringStaging: false));
  await check('during-staging', () => preservesEditAcrossWindow(duringStaging: true));
  final staging = await stagingSurvivesConcurrentResume().timeout(bound);
  results['active'] = staging.$1;
  results['abandoned'] = staging.$2;
  final result = results.entries.map((item) =>
      '${item.key}_${item.value ? 'pass' : 'fail'}').join('-');
  visit('/result-$result'.toJS);
}
