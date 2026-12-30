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

Future<bool> resumeOverwritesNewerEdit() async {
  const ctx = BrowserOwnerContext(owner: 'c34-review-resume-synthetic', epoch: 1);
  final writer = await ProfileStore.open(ctx);
  final otherTab = await ProfileStore.open(ctx);
  final staging = await BrowserRestoreStageStore.open(profileStore: writer, expectedOwner: ctx.owner);
  const operation = 'interrupted-at-second-note';
  try {
    await writer.commit(await writer.read(), [note(firstId, 'before restore')]);
    // Recreate a durable checkpoint after the first put, before the second.
    await staging.writeMarker(const RestoreMarker(
        operationId: operation, phase: RestorePhase.staging, ids: [firstId, secondId]));
    final first = archiveRow(firstId, 'archive first');
    await staging.stage(operation, firstId, first);
    await staging.stage(operation, secondId, archiveRow(secondId, 'archive second'));
    await staging.writeMarker(const RestoreMarker(
        operationId: operation, phase: RestorePhase.committing, ids: [firstId, secondId]));
    await staging.backup(operation, firstId, await staging.current(firstId));
    await staging.put(firstId, first);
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
      return finalNotes[firstId]?.body == 'archive first' &&
          backups?[firstId]?['body'] == 'before restore';
    } finally {
      review.close();
    }
  } finally {
    otherTab.close();
  }
}

class ObservedStage implements RestoreStore {
  ObservedStage(this.inner, {this.onRead, this.afterStaging});
  final RestoreStore inner;
  final Future<void> Function(RestoreMarker?)? onRead;
  final Future<void> Function(RestoreMarker)? afterStaging;
  @override
  Future<RestoreMarker?> readMarker() async {
    final observed = await inner.readMarker();
    await onRead?.call(observed);
    return observed;
  }
  @override
  Future<void> writeMarker(RestoreMarker marker) async {
    await inner.writeMarker(marker);
    if (marker.phase == RestorePhase.staging) await afterStaging?.call(marker);
  }
  @override
  Future<Map<String, Object?>?> current(String id) => inner.current(id);
  @override
  Future<void> clearMarker() => inner.clearMarker();
  @override
  Future<void> stage(String op, String id, Map<String, Object?> row) => inner.stage(op, id, row);
  @override
  Future<Map<String, Object?>?> staged(String op, String id) => inner.staged(op, id);
  @override
  Future<void> discardStaged(String op) => inner.discardStaged(op);
  @override
  Future<bool> hasBackup(String op, String id) => inner.hasBackup(op, id);
  @override
  Future<void> backup(String op, String id, Map<String, Object?>? row) => inner.backup(op, id, row);
  @override
  Future<void> put(String id, Map<String, Object?> row) => inner.put(id, row);
}

Future<Uint8List> archived(String id, String body) async {
  final target = MemoryExportTarget();
  await ExportWriter(clock: () => DateTime.utc(2026, 1, 2)).write(
    target, [ArchiveSource(PortableNote(id: id, createdAt: stamp, updatedAt: stamp, body: body))]);
  return Uint8List.fromList(target.committed!);
}

Future<bool> restoreClearsAnotherOperationsMarker() async {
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
      stageStore: ObservedStage(stageA, afterStaging: (_) async {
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
    final resultB = await b.timeout(bound);
    final aMarkerDisappeared = await stageA.readMarker() == null;
    require(resultB.written.single == secondId);
    allowA.complete();
    final resultA = await a.timeout(bound);
    require(resultA.operationId == markerA?.operationId && resultA.written.single == firstId);
    return aMarkerDisappeared;
  } finally {
    if (!allowA.isCompleted) allowA.complete();
    if (!allowB.isCompleted) allowB.complete();
    stageA.close();
    stageB.close();
    writerA.close();
    writerB.close();
  }
}

Future<void> main() async {
  try {
    final replayed = await resumeOverwritesNewerEdit();
    final overlap = await restoreClearsAnotherOperationsMarker();
    if (!replayed && !overlap) {
      visit('/pass'.toJS);
      return;
    }
    visit('/fail-${replayed ? 'newer-edit-overwritten' : 'newer-edit-retained'}-${overlap ? 'overlapping-marker-cleared' : 'marker-retained'}'.toJS);
  } catch (error) {
    visit('/fail-unexpected-${Uri.encodeComponent(error.runtimeType.toString())}'.toJS);
  }
}
