import '../database/profile_store.dart';
import '../platform/browser_record_boundary.dart';
import '../platform/browser_tab_lease.dart';
import 'gateway_client.dart';
import 'sync_envelope.dart';

export '../platform/browser_tab_lease.dart'
    show BrowserTabLease, SyncOwnershipFailure, SyncOwnershipLost;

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
/// Every run acquires a fenced cross-tab lease verified inside IndexedDB.
final class BrowserSync {
  BrowserSync(this.gateway, this.store, {BrowserTabLease? lease})
      : _lease = lease ?? BrowserTabLease(store);

  final GatewayClient gateway;
  final ProfileStore store;
  final BrowserTabLease _lease;

  /// Each user action can dispatch at most one standard upload. A slot hint
  /// applies only to a manually requested smaller batch, never to a replay.
  Future<SyncResult> run({bool keepBoth = false, int? availableSlots}) =>
      _lease.runExclusive((session) => _runWithLease(session,
          keepBoth: keepBoth, availableSlots: availableSlots));

  Future<SyncResult> _runWithLease(SyncLeaseSession session,
      {required bool keepBoth, required int? availableSlots}) async {
    // Always re-read after acquiring leadership so takeover reconciles against
    // the latest persisted outbox envelope, receipt, and cursor.
    var profile = await store.read();
    final replay = profile.push != null && !profile.push!.acknowledged;
    if (replay) profile = await _send(profile, session);
    if (profile.push case final push?) {
      final hasConflict = push.failures.containsValue('note_conflict');
      if (hasConflict && !keepBoth) return SyncResult.conflict;
      profile = await store.settlePush(profile,
          retainConflictsForPull: keepBoth,
          lease: session.token,
          leaseNowMs: session.nowMs());
      if (_hasRetryableRows(push) && !hasConflict) return SyncResult.rejected;
    }

    final pull = await _pull(profile, session, keepBoth: keepBoth);
    profile = pull.profile;
    if (pull.stop case final reason?) return reason;
    if (replay) return _remaining(profile, false);
    final retryId = pull.retryId;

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
    final prepared = await _prepare(profile, pending, session);
    profile = await _send(prepared, session);
    final push = profile.push!;
    if (push.failures.containsValue('note_conflict')) {
      return SyncResult.conflict;
    }
    profile = await store.settlePush(profile,
        lease: session.token, leaseNowMs: session.nowMs());
    if (_hasRetryableRows(push)) return SyncResult.rejected;
    if (retryId != null) {
      final checked = await _pull(profile, session, keepBoth: keepBoth);
      if (checked.stop case final reason?) return reason;
      if (checked.retryId != null) return SyncResult.morePending;
      profile = checked.profile;
    }
    return _remaining(profile, availableSlots != null);
  }

  Future<({ProfileSnapshot profile, SyncResult? stop, String? retryId})> _pull(
      ProfileSnapshot profile, SyncLeaseSession session,
      {required bool keepBoth}) async {
    for (var page = 0; page < 64; page++) {
      await session.assertActive();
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
      final applied = await store.applyPull(profile, response,
          keepBoth: keepBoth,
          lease: session.token,
          leaseNowMs: session.nowMs());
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

  Future<ProfileSnapshot> _prepare(ProfileSnapshot profile,
      List<ProfileNote> pending, SyncLeaseSession session) async {
    var size = pending.take(SyncEnvelope.maxRows).length;
    while (true) {
      final ids = pending.take(size).map((note) => note.id).toList();
      try {
        return await store.preparePush(profile, ids,
            mode: SyncEnvelopeMode.standard,
            lease: session.token,
            leaseNowMs: session.nowMs());
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.limit || size <= 1) rethrow;
        size = (size + 1) ~/ 2;
      }
    }
  }

  Future<ProfileSnapshot> _send(
      ProfileSnapshot profile, SyncLeaseSession session) async {
    final envelope = profile.push!.envelope;
    await session.assertActive();
    final PushReceipt receipt;
    try {
      receipt = await gateway.push(store.context.owner, envelope.wireJson);
    } on GatewayFailure catch (error) {
      if (error.status == 409 &&
          error.code == 'note_limit_reached' &&
          error.noRowsCommitted) {
        await store.releaseUncommittedPush(profile, envelope.requestId,
            lease: session.token, leaseNowMs: session.nowMs());
      }
      rethrow;
    }
    return store.acknowledgePush(profile,
        requestId: envelope.requestId,
        status: receipt.status,
        response: receipt.data,
        lease: session.token,
        leaseNowMs: session.nowMs());
  }
}
