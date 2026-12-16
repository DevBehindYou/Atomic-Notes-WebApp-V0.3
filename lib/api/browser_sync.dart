import '../database/profile_store.dart';
import 'gateway_client.dart';
import 'sync_envelope.dart';

enum SyncResult { current, morePending, conflict, rejected }

/// Uploads an immutable envelope before reading cloud changes. A lost response
/// can be retried with the same business request ID after reload.
final class BrowserSync {
  BrowserSync(this.gateway, this.store);

  final GatewayClient gateway;
  final ProfileStore store;

  Future<SyncResult> run({bool keepBoth = false}) async {
    var profile = await store.read();
    final owner = store.context.owner;
    if (profile.push != null && !profile.push!.acknowledged) {
      final envelope = profile.push!.envelope;
      final receipt = await gateway.push(owner, envelope.wireJson);
      profile = await store.acknowledgePush(
        profile,
        requestId: envelope.requestId,
        status: receipt.status,
        response: receipt.data,
      );
    }
    if (profile.push case final push?) {
      final hasConflict = push.failures.containsValue('note_conflict');
      if (hasConflict && !keepBoth) return SyncResult.conflict;
      profile =
          await store.settlePush(profile, retainConflictsForPull: keepBoth);
      if (push.failures.isNotEmpty && !hasConflict) return SyncResult.rejected;
    }

    for (var page = 0; page < 64; page++) {
      final response = await gateway.pull(owner, profile.pullCursor);
      final applied =
          await store.applyPull(profile, response, keepBoth: keepBoth);
      if (applied == null) return SyncResult.conflict;
      profile = applied;
      if (response['hasMore'] == false) break;
      if (page == 63) return SyncResult.morePending;
    }

    final pending = profile.notes.values.where((note) => note.dirty).toList();
    if (pending.isEmpty) return SyncResult.current;
    // Keep a batch comfortably within the server and IndexedDB receipt limits.
    final next = pending.take(6).map((note) => note.id).toList();
    final prepared = await store.preparePush(
      profile,
      next,
      mode: SyncEnvelopeMode.standard,
    );
    final envelope = prepared.push!.envelope;
    final receipt = await gateway.push(owner, envelope.wireJson);
    final acknowledged = await store.acknowledgePush(
      prepared,
      requestId: envelope.requestId,
      status: receipt.status,
      response: receipt.data,
    );
    final push = acknowledged.push!;
    if (push.failures.containsValue('note_conflict')) {
      return SyncResult.conflict;
    }
    final settled = await store.settlePush(acknowledged);
    if (push.failures.isNotEmpty) return SyncResult.rejected;
    return settled.notes.values.any((note) => note.dirty)
        ? SyncResult.morePending
        : SyncResult.current;
  }
}
