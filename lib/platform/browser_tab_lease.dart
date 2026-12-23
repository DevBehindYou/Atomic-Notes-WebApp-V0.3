import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import '../database/note.dart' show newId;
import '../database/profile_store.dart';
import 'browser_record_boundary.dart';

enum SyncOwnershipFailure { held, lost, closed }

/// Raised when another tab owns sync leadership or this tab's lease term is
/// no longer authoritative. Callers preserve drafts and retry safely later.
final class SyncOwnershipLost implements Exception {
  const SyncOwnershipLost(this.reason);
  final SyncOwnershipFailure reason;

  @override
  String toString() => 'SyncOwnershipLost(${reason.name})';
}

@JS('navigator')
external JSObject? get _navigator;

extension type _LockOptions._(JSObject _) implements JSObject {
  external factory _LockOptions({
    String mode,
    bool ifAvailable,
  });
}

extension type _LockManager(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(
    JSString name,
    _LockOptions options,
    JSFunction callback,
  );
}

_LockManager? _availableLockManager() {
  final nav = _navigator;
  if (nav == null || !nav.has('locks')) return null;
  final locks = nav.getProperty('locks'.toJS);
  if (locks == null || !locks.isA<JSObject>()) return null;
  final obj = locks as JSObject;
  if (!obj.has('request')) return null;
  return _LockManager(obj);
}

/// Active fenced sync lease for a single [BrowserTabLease.runExclusive] call.
final class SyncLeaseSession {
  SyncLeaseSession._({
    required this.store,
    required this.holder,
    required SyncLeaseToken token,
    required int Function() clock,
    required bool Function() isCancelled,
  })  : _token = token,
        _clock = clock,
        _isCancelled = isCancelled;

  final ProfileStore store;
  final String holder;
  final int Function() _clock;
  final bool Function() _isCancelled;
  SyncLeaseToken _token;
  bool _released = false;

  SyncLeaseToken get token => _token;
  int nowMs() => _clock();

  Future<void> assertActive() async {
    if (_released || _isCancelled()) {
      throw const SyncOwnershipLost(SyncOwnershipFailure.lost);
    }
    try {
      await store.verifySyncLease(token: _token, nowMs: _clock());
    } on BrowserRecordException catch (error) {
      if (error.code == BrowserRecordFailure.leaseLost ||
          error.code == BrowserRecordFailure.leaseHeld ||
          error.code == BrowserRecordFailure.contextMismatch ||
          error.code == BrowserRecordFailure.closed) {
        throw const SyncOwnershipLost(SyncOwnershipFailure.lost);
      }
      rethrow;
    }
  }

  Future<void> renew(int ttlMs) async {
    if (_released || _isCancelled()) {
      throw const SyncOwnershipLost(SyncOwnershipFailure.lost);
    }
    try {
      _token = await store.renewSyncLease(
          token: _token, nowMs: _clock(), ttlMs: ttlMs);
    } on BrowserRecordException catch (error) {
      if (error.code == BrowserRecordFailure.leaseLost ||
          error.code == BrowserRecordFailure.leaseHeld ||
          error.code == BrowserRecordFailure.contextMismatch ||
          error.code == BrowserRecordFailure.closed) {
        throw const SyncOwnershipLost(SyncOwnershipFailure.lost);
      }
      rethrow;
    }
  }

  void _markReleased() {
    _released = true;
  }
}

/// Cross-tab sync authority backed by a monotonic IndexedDB lease term inside
/// the profile store, optionally accelerated by the browser Web Locks API.
///
/// Timer-only leadership is never trusted: every sync write checks `(holder,
/// term, expiresAtMs)` inside the same native IndexedDB `readwrite` transaction
/// as `compareAndCommit` on `profile/notes/v1`.
final class BrowserTabLease {
  BrowserTabLease(
    this.store, {
    String? holder,
    this.ttlMs = 30000,
    Duration? heartbeatInterval,
    int Function()? clock,
    this.useWebLocks = true,
  })  : holder = holder ?? newId(),
        _heartbeatInterval = heartbeatInterval,
        _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  final ProfileStore store;
  final String holder;
  final int ttlMs;
  final Duration? _heartbeatInterval;
  final int Function() _clock;
  final bool useWebLocks;
  bool _disposed = false;
  bool _localBusy = false;

  static String lockNameForOwner(String owner) =>
      'atomic.sync.v1.${ProfileStore.databaseName(owner)}';

  void dispose() {
    _disposed = true;
  }

  Future<T> runExclusive<T>(
      Future<T> Function(SyncLeaseSession session) action) async {
    if (_disposed) {
      throw const SyncOwnershipLost(SyncOwnershipFailure.closed);
    }
    if (_localBusy) {
      throw const SyncOwnershipLost(SyncOwnershipFailure.held);
    }
    _localBusy = true;
    try {
      final locks = useWebLocks ? _availableLockManager() : null;
      if (locks != null) {
        return await _withWebLock(locks, action);
      }
      return await _withDurableLease(false, action);
    } finally {
      _localBusy = false;
    }
  }

  Future<T> _withWebLock<T>(
    _LockManager locks,
    Future<T> Function(SyncLeaseSession session) action,
  ) async {
    final callerZone = Zone.current;
    final completer = Completer<T>();
    final name = lockNameForOwner(store.context.owner);
    JSPromise<JSAny?>? lockPromise;
    try {
      lockPromise = locks.request(
        name.toJS,
        _LockOptions(mode: 'exclusive', ifAvailable: true),
        ((JSAny? lock) {
          if (lock == null) {
            if (!completer.isCompleted) {
              completer.completeError(
                  const SyncOwnershipLost(SyncOwnershipFailure.held));
            }
            return Future<void>.value().toJS;
          }
          // Returning a JSPromise keeps the exclusive Web Lock alive until
          // action + durable lease release both finish (or tab crashes/closes).
          // Attach .then inside callerZone: Dart never forwards errors across
          // a Zone boundary into a listener registered in Zone.root.
          return callerZone
              .run(() => _withDurableLease(true, action).then<JSAny?>(
                    (value) {
                      if (!completer.isCompleted) completer.complete(value);
                      return null;
                    },
                    onError: (Object error, StackTrace stack) {
                      if (!completer.isCompleted) {
                        completer.completeError(error, stack);
                      }
                      return null;
                    },
                  ))
              .toJS;
        }).toJS,
      );
    } catch (_) {
      return _withDurableLease(false, action);
    }
    // Observe the outer lock promise so rejections never leak unhandled.
    unawaited(lockPromise.toDart.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    ));
    return completer.future;
  }

  Future<T> _withDurableLease<T>(
    bool webLockHeld,
    Future<T> Function(SyncLeaseSession session) action,
  ) async {
    if (_disposed) {
      throw const SyncOwnershipLost(SyncOwnershipFailure.closed);
    }
    final SyncLeaseToken initial;
    try {
      initial = await store.acquireSyncLease(
        holder: holder,
        nowMs: _clock(),
        ttlMs: ttlMs,
        forceSupersede: webLockHeld,
      );
    } on BrowserRecordException catch (error) {
      if (error.code == BrowserRecordFailure.leaseHeld) {
        throw const SyncOwnershipLost(SyncOwnershipFailure.held);
      }
      if (error.code == BrowserRecordFailure.leaseLost ||
          error.code == BrowserRecordFailure.contextMismatch ||
          error.code == BrowserRecordFailure.closed) {
        throw const SyncOwnershipLost(SyncOwnershipFailure.lost);
      }
      rethrow;
    }

    final session = SyncLeaseSession._(
      store: store,
      holder: holder,
      token: initial,
      clock: _clock,
      isCancelled: () => _disposed,
    );
    final renewDuration = _heartbeatInterval ??
        Duration(milliseconds: ttlMs >= 300 ? ttlMs ~/ 3 : ttlMs);
    var renewing = false;
    final heartbeat = renewDuration > Duration.zero
        ? Timer.periodic(renewDuration, (_) {
            if (renewing || _disposed) return;
            renewing = true;
            unawaited(session.renew(ttlMs).then<void>(
              (_) {},
              onError: (_) {
                // Next assertActive() or atomic IDB write surfaces SyncOwnershipLost.
              },
            ).whenComplete(() => renewing = false));
          })
        : null;
    try {
      return await action(session);
    } on BrowserRecordException catch (error) {
      if (error.code == BrowserRecordFailure.leaseHeld) {
        throw const SyncOwnershipLost(SyncOwnershipFailure.held);
      }
      if (error.code == BrowserRecordFailure.leaseLost ||
          error.code == BrowserRecordFailure.contextMismatch) {
        throw const SyncOwnershipLost(SyncOwnershipFailure.lost);
      }
      rethrow;
    } finally {
      heartbeat?.cancel();
      session._markReleased();
      try {
        await store.releaseSyncLease(token: session.token);
      } catch (_) {
        // Closed store, epoch change, or lost lease: do not overwrite caller error.
      }
    }
  }
}
