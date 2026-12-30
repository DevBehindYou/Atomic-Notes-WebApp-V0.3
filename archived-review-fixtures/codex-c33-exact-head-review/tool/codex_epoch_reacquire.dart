import 'dart:js_interop';

import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';

@JS('location.replace')
external void visit(JSString path);

const noteId = '12345678-abcd-4321-aaaa-abcdef123456';
const stamp = '2026-01-02T03:04:05.678901Z';

Future<String> verifyRecovery({required bool releaseBeforeTransition}) async {
  final owner = 'codex-epoch-${releaseBeforeTransition ? 'released' : 'active'}';
  final original = await ProfileStore.open(BrowserOwnerContext(owner: owner, epoch: 1));
  try {
    await original.commit(await original.read(), [
      ProfileNote(id: noteId, createdAt: stamp, updatedAt: stamp, body: 'synthetic unsynced edit', dirty: true),
    ]);
    final oldLease = await original.acquireSyncLease(holder: 'tab-a', nowMs: 1000, ttlMs: 5000);
    if (releaseBeforeTransition && !await original.releaseSyncLease(token: oldLease)) {
      throw StateError('expected release to clear the holder');
    }
    await original.advanceEpoch();
    final reopened = await ProfileStore.open(BrowserOwnerContext(owner: owner, epoch: 2));
    try {
      final saved = (await reopened.read()).notes[noteId];
      if (saved?.body != 'synthetic unsynced edit' || saved?.dirty != true) {
        throw StateError('expected preserved draft');
      }
      try {
        await original.verifySyncLease(token: oldLease, nowMs: 1001);
        throw StateError('expected stale handle rejection');
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.contextMismatch) rethrow;
      }
      try {
        final nextLease = await reopened.acquireSyncLease(holder: 'tab-b', nowMs: 10000, ttlMs: 5000);
        if (nextLease.epoch != 2) throw StateError('expected new epoch');
        return 'ok';
      } on BrowserRecordException catch (error) {
        return error.code.name;
      }
    } finally {
      reopened.close();
    }
  } finally {
    original.close();
  }
}

Future<void> main() async {
  try {
    final live = await verifyRecovery(releaseBeforeTransition: false);
    final released = await verifyRecovery(releaseBeforeTransition: true);
    visit((live == 'ok' && released == 'ok' ? '/pass' : '/fail-$live-$released').toJS);
  } catch (_) {
    visit('/fail-unexpected'.toJS);
  }
}
