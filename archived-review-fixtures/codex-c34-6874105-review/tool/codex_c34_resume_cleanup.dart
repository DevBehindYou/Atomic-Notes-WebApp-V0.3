import 'dart:async';
import 'dart:js_interop';

import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/recovery/browser_backup_adapter.dart';
import 'package:atomic_notes_webapp/recovery/restore_coordinator.dart';

import 'codex_c34_restore_review.dart'
    show ObservedStage, archiveRow, bound, firstId, require, visit;

class HoldCleanup extends ObservedStage {
  HoldCleanup(super.inner);

  final ready = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> discardStaged(String op) async {
    ready.complete();
    await release.future.timeout(bound);
    await super.discardStaged(op);
  }
}

Future<void> main() async {
  const context = BrowserOwnerContext(owner: 'c34-codex-cleanup', epoch: 1);
  final first = await ProfileStore.open(context);
  final second = await ProfileStore.open(context);
  final stage = await BrowserRestoreStageStore.open(
    profileStore: first,
    expectedOwner: context.owner,
  );
  final held = HoldCleanup(stage);
  try {
    const op = 'interrupted-commit';
    const marker = RestoreMarker(
      operationId: op,
      phase: RestorePhase.staging,
      ids: [firstId],
    );
    require(await stage.claimMarker(marker));
    await stage.stage(op, firstId, archiveRow(firstId, 'resume me'));
    await stage.backup(op, firstId, null);
    require(await stage.transitionMarker(
      marker, marker.withProgress(phase: RestorePhase.committing),
    ));

    final other = BrowserBackupAdapter(store: second, expectedOwner: context.owner);
    final action = RestoreCoordinator(held).resume();
    await held.ready.future.timeout(bound);
    require((await stage.readMarker())?.phase == RestorePhase.cleanup);
    try {
      await other.resume().timeout(bound);
      throw StateError('Competing cleanup admitted');
    } on RestoreRefused {
      require((await stage.readMarker())?.operationId == op);
      require(await stage.staged(op, firstId) != null);
      require((await second.read()).notes[firstId]?.dirty == true);
    }
    held.release.complete();
    require(await action.timeout(bound) == op);
    require(await other.resume() == null);
    require(await stage.readMarker() == null);
    require(await stage.staged(op, firstId) == null);
    require((await second.read()).notes[firstId]?.body == 'resume me');
    visit('/result-resume-owns-cleanup-and-settles-once'.toJS);
  } catch (error) {
    visit('/fail-${error.runtimeType}'.toJS);
  } finally {
    if (!held.release.isCompleted) held.release.complete();
    stage.close();
    first.close();
    second.close();
  }
}
