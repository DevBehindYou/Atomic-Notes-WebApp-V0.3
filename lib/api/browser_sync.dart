import '../database/profile_store.dart';
import '../platform/browser_record_boundary.dart';
import 'gateway_client.dart';
import 'sync_envelope.dart';

enum SyncResult {
  current,
  morePending,
  conflict,
  rejected,
  atLimit,
  lockedPending
}

/// Replays frozen uploads before pulling. A definitive limit rejection retires
/// only that envelope, leaving local edits available for a smaller update.
final class BrowserSync {
  BrowserSync(this.gateway, this.store);

  final GatewayClient gateway;
  final ProfileStore store;

  Future<SyncResult> run({bool keepBoth = false}) async {
    var profile = await store.read();
    int? availableSlots;
    if (profile.push != null && !profile.push!.acknowledged) {
      final sent = await _send(profile);
      profile = sent.profile;
      availableSlots = sent.availableSlots;
    }
    if (profile.push case final push?) {
      final hasConflict = push.failures.containsValue('note_conflict');
      if (hasConflict && !keepBoth) return SyncResult.conflict;
      profile =
          await store.settlePush(profile, retainConflictsForPull: keepBoth);
      if (_hasRetryableRows(push) && !hasConflict) return SyncResult.rejected;
    }

    final pull = await _pull(profile, keepBoth: keepBoth);
    profile = pull.profile;
    if (pull.stop case final reason?) return reason;
    final retryId = pull.retryId;

    for (var attempt = 0; attempt < 2; attempt++) {
      final dirty = profile.notes.values
          .where((note) =>
              note.dirty &&
              !note.locked &&
              (retryId == null || retryId == note.id))
          .toList();
      final pending = [
        ...dirty.where((note) => note.serverVersion > 0),
        ...dirty
            .where((note) => note.serverVersion == 0)
            .take(availableSlots ?? dirty.length),
      ];
      if (pending.isEmpty) return _remaining(profile, availableSlots != null);
      final prepared = await _prepare(profile, pending);
      final sent = await _send(prepared);
      profile = sent.profile;
      if (sent.availableSlots != null) {
        if (availableSlots != null) return SyncResult.atLimit;
        availableSlots = sent.availableSlots;
        continue;
      }
      final push = profile.push!;
      if (push.failures.containsValue('note_conflict')) {
        return SyncResult.conflict;
      }
      profile = await store.settlePush(profile);
      if (_hasRetryableRows(push)) return SyncResult.rejected;
      if (retryId != null) {
        final checked = await _pull(profile, keepBoth: keepBoth);
        if (checked.stop case final reason?) return reason;
        if (checked.retryId != null) return SyncResult.morePending;
        profile = checked.profile;
      }
      return _remaining(profile, availableSlots != null);
    }
    return SyncResult.atLimit;
  }

  Future<({ProfileSnapshot profile, SyncResult? stop, String? retryId})> _pull(
      ProfileSnapshot profile,
      {required bool keepBoth}) async {
    for (var page = 0; page < 64; page++) {
      Map<String, dynamic> response;
      try {
        response = await gateway.pull(store.context.owner, profile.pullCursor);
      } on GatewayFailure catch (error) {
        final retry = profile.notes[error.noteId];
        if (error.status == 409 &&
            error.code == 'note_content_mismatch' &&
            retry != null &&
            retry.writeRetry &&
            retry.serverVersion == error.version) {
          // Only the previously failed row can bypass this pull. The Server
          // still checks its version and protection state before writing.
          return (profile: profile, stop: null, retryId: retry.id);
        }
        rethrow;
      }
      final applied =
          await store.applyPull(profile, response, keepBoth: keepBoth);
      if (applied == null) {
        return (profile: profile, stop: SyncResult.conflict, retryId: null);
      }
      profile = applied;
      if (response['hasMore'] == false) {
        return (profile: profile, stop: null, retryId: null);
      }
    }
    return (profile: profile, stop: SyncResult.morePending, retryId: null);
  }

  bool _hasRetryableRows(BrowserPush push) => push.failures.values
      .any((code) => code != 'note_protected' && code != 'note_conflict');

  SyncResult _remaining(ProfileSnapshot profile, bool limitReached) {
    if (profile.notes.values.any((note) => note.dirty && !note.locked)) {
      if (limitReached) return SyncResult.atLimit;
      return SyncResult.morePending;
    }
    if (profile.notes.values.any((note) => note.dirty)) {
      return SyncResult.lockedPending;
    }
    return SyncResult.current;
  }

  Future<ProfileSnapshot> _prepare(
      ProfileSnapshot profile, List<ProfileNote> pending) async {
    var size = pending.take(SyncEnvelope.maxRows).length;
    while (true) {
      final ids = pending.take(size).map((note) => note.id).toList();
      try {
        return await store.preparePush(profile, ids,
            mode: SyncEnvelopeMode.standard);
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.limit || size <= 1) rethrow;
        size = (size + 1) ~/ 2;
      }
    }
  }

  Future<({ProfileSnapshot profile, int? availableSlots})> _send(
      ProfileSnapshot profile) async {
    final envelope = profile.push!.envelope;
    try {
      final receipt =
          await gateway.push(store.context.owner, envelope.wireJson);
      return (
        profile: await store.acknowledgePush(profile,
            requestId: envelope.requestId,
            status: receipt.status,
            response: receipt.data),
        availableSlots: null
      );
    } on GatewayFailure catch (error) {
      if (!error.noRowsCommitted) rethrow;
      return (
        profile:
            await store.releaseUncommittedPush(profile, envelope.requestId),
        availableSlots: error.availableSlots ?? 0
      );
    }
  }
}
