import 'dart:async';
import 'dart:js_interop';

import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/recovery/browser_backup_adapter.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:atomic_notes_webapp/recovery/restore_coordinator.dart';

import 'codex_c34_restore_review.dart'
    show ObservedStage, archived, bound, firstId, require, visit;

class PausedWrite extends ObservedStage {
  PausedWrite(super.inner);

  final reachedWrite = Completer<void>();
  final releaseWrite = Completer<void>();

  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) async {
    reachedWrite.complete();
    await releaseWrite.future.timeout(bound);
    return super.putIfMatches(id, expected: expected, record: record);
  }
}

Future<String> check() async {
  const context = BrowserOwnerContext(owner: 'c34-codex-finished-writer', epoch: 1);
  final first = await ProfileStore.open(context);
  final second = await ProfileStore.open(context);
  final stage = await BrowserRestoreStageStore.open(
    profileStore: first,
    expectedOwner: context.owner,
  );
  final paused = PausedWrite(stage);
  final adapterA = BrowserBackupAdapter(
    store: first,
    expectedOwner: context.owner,
    stageStore: paused,
  );
  final adapterB = BrowserBackupAdapter(store: second, expectedOwner: context.owner);

  try {
    final previous = await archived(firstId, 'previous archive');
    final replacement = await archived(firstId, 'replacement archive');
    final seed = await adapterB.inspect(ArchiveByteSource.bytes(previous));
    require(seed.added.single == firstId);
    await adapterB.restore(() => ArchiveByteSource.bytes(previous), approved: seed);
    final original = await stage.current(firstId);
    require(original?['body'] == 'previous archive');

    final review = await adapterA.inspect(ArchiveByteSource.bytes(replacement));
    require(review.conflicts.single == firstId);
    final originalRestore = adapterA.restore(
      () => ArchiveByteSource.bytes(replacement),
      approved: review,
      choices: {firstId: ConflictChoice.useArchive},
    );
    await paused.reachedWrite.future.timeout(bound);
    final active = await stage.readMarker();
    require(active?.phase == RestorePhase.committing);
    final op = active!.operationId;
    final staged = await stage.staged(op, firstId);
    require(staged?['body'] == 'replacement archive');
    final backup = await stage.readBackup(op, firstId);
    require(RestoreCoordinator.restoreRecordsEqual(backup?.previous, original));
    try {
      await adapterB.resume().timeout(bound);
      throw StateError('Second writer admitted');
    } on RestoreRefused {
      final retained = await stage.readMarker();
      require(retained?.operationId == op && retained?.phase == RestorePhase.committing);
      require(RestoreCoordinator.restoreRecordsEqual(staged, await stage.staged(op, firstId)));
      require(RestoreCoordinator.restoreRecordsEqual(original, await stage.current(firstId)));
      require(RestoreCoordinator.restoreRecordsEqual(original, (await stage.readBackup(op, firstId))?.previous));
    }
    paused.releaseWrite.complete();
    final finished = await originalRestore.timeout(bound);
    require(finished.written.single == firstId && finished.operationId == op);
    require(await adapterB.resume() == null);
    require(await stage.readMarker() == null);
    require((await stage.current(firstId))?['body'] == 'replacement archive');

    // A new, explicitly approved restore legitimately puts the original
    // complete record back, including its archive timestamp and sync metadata.
    final undo = await adapterB.inspect(ArchiveByteSource.bytes(previous));
    require(undo.conflicts.single == firstId);
    final later = await adapterB.restore(
      () => ArchiveByteSource.bytes(previous),
      approved: undo,
      choices: {firstId: ConflictChoice.useArchive},
    );
    require(RestoreCoordinator.restoreRecordsEqual(original, await stage.current(firstId)));
    require(await stage.readMarker() == null);

    require((await stage.readBackup(later.operationId, firstId))?.previous?['body'] == 'replacement archive');
    final reopened = await ProfileStore.open(context);
    final freshStage = await BrowserRestoreStageStore.open(profileStore: reopened, expectedOwner: context.owner);
    try {
      require(await RestoreCoordinator(freshStage).resume() == null);
      require(RestoreCoordinator.restoreRecordsEqual(original, await freshStage.current(firstId)));
      require(await freshStage.readMarker() == null);
      return 'busy-refused-backup-intact-latest-restore-retained-after-reopen';
    } finally {
      freshStage.close();
      reopened.close();
    }
  } finally {
    if (!paused.releaseWrite.isCompleted) paused.releaseWrite.complete();
    stage.close();
    first.close();
    second.close();
  }
}

Future<void> main() async {
  try {
    visit('/result-${await check()}'.toJS);
  } catch (error) {
    visit('/fail-setup-${Uri.encodeComponent(error.runtimeType.toString())}'.toJS);
  }
}
