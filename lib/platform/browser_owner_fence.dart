part of 'browser_record_boundary.dart';

/// Local consistency token only. An owner hint is not an authenticated identity.
class BrowserOwnerContext {
  final String owner;
  final int epoch;
  const BrowserOwnerContext({required this.owner, required this.epoch});
  static const maxEpoch = 9007199254740991;

  void _validate() {
    if (owner.isEmpty ||
        owner.length > 128 ||
        utf8.encode(owner).length > 128 ||
        epoch < 1 ||
        epoch > maxEpoch) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
  }

  String _encode() => jsonEncode({'schema': 1, 'owner': owner, 'epoch': epoch});
  bool _matches(BrowserOwnerContext other) =>
      owner == other.owner && epoch == other.epoch;

  static BrowserOwnerContext _decode(JSAny? raw) {
    if (raw == null) {
      throw const BrowserRecordException(BrowserRecordFailure.missingContext);
    }
    try {
      if (!raw.isA<JSString>()) throw const FormatException();
      final text = (raw as JSString).toDart;
      if (text.length > 1024) throw const FormatException();
      final value = jsonDecode(text);
      if (value is! Map<String, dynamic> ||
          value.length != 3 ||
          value['schema'] is! int ||
          value['schema'] != 1 ||
          value['owner'] is! String ||
          value['epoch'] is! int) {
        throw const FormatException();
      }
      final context = BrowserOwnerContext(
        owner: value['owner'] as String,
        epoch: value['epoch'] as int,
      );
      context._validate();
      if (context._encode() != text) throw const FormatException();
      return context;
    } catch (_) {
      throw const BrowserRecordException(BrowserRecordFailure.malformedContext);
    }
  }
}

/// Immutable cross-tab fencing token verified inside native IndexedDB writes.
final class SyncLeaseToken {
  final String owner;
  final int epoch;
  final String holder;
  final int term;
  final int expiresAtMs;
  const SyncLeaseToken({
    required this.owner,
    required this.epoch,
    required this.holder,
    required this.term,
    required this.expiresAtMs,
  });

  bool _matchesOwner(BrowserOwnerContext expected) =>
      owner == expected.owner && epoch == expected.epoch;

  SyncLeaseToken _withExpiry(int nextExpiresAtMs) => SyncLeaseToken(
        owner: owner,
        epoch: epoch,
        holder: holder,
        term: term,
        expiresAtMs: nextExpiresAtMs,
      );
}

final class _StoredLease {
  final String owner;
  final int epoch;
  final String? holder;
  final int term;
  final int expiresAtMs;
  const _StoredLease({
    required this.owner,
    required this.epoch,
    required this.holder,
    required this.term,
    required this.expiresAtMs,
  });

  String encode() => jsonEncode({
        'schema': 1,
        'owner': owner,
        'epoch': epoch,
        'holder': holder,
        'term': term,
        'expiresAtMs': expiresAtMs,
      });

  static _StoredLease decode(JSAny? raw, BrowserOwnerContext expected) {
    if (raw == null || !raw.isA<JSString>()) {
      throw const BrowserRecordException(BrowserRecordFailure.leaseLost);
    }
    try {
      final text = (raw as JSString).toDart;
      if (text.length > 1024) throw const FormatException();
      final value = jsonDecode(text);
      if (value is! Map<String, dynamic> ||
          value.length != 6 ||
          value['schema'] != 1 ||
          value['owner'] is! String ||
          value['epoch'] is! int ||
          (value['holder'] != null && value['holder'] is! String) ||
          value['term'] is! int ||
          value['expiresAtMs'] is! int) {
        throw const FormatException();
      }
      final holder = value['holder'] as String?;
      final term = value['term'] as int;
      final expiresAtMs = value['expiresAtMs'] as int;
      if (value['owner'] != expected.owner ||
          value['epoch'] != expected.epoch ||
          term < 1 ||
          term > BrowserOwnerContext.maxEpoch ||
          expiresAtMs < 0 ||
          expiresAtMs > BrowserOwnerContext.maxEpoch ||
          (holder != null && (holder.isEmpty || holder.length > 128))) {
        throw const FormatException();
      }
      final parsed = _StoredLease(
        owner: value['owner'] as String,
        epoch: value['epoch'] as int,
        holder: holder,
        term: term,
        expiresAtMs: expiresAtMs,
      );
      if (parsed.encode() != text) throw const FormatException();
      return parsed;
    } catch (_) {
      throw const BrowserRecordException(BrowserRecordFailure.leaseLost);
    }
  }

  bool matchesToken(SyncLeaseToken token, int nowMs) =>
      owner == token.owner &&
      epoch == token.epoch &&
      holder == token.holder &&
      term == token.term &&
      expiresAtMs > nowMs;
}

/// INACTIVE facade. Guards local consistency in one native transaction.
/// Generic boundary/raw same-origin access can bypass it: not authentication,
/// a production adapter or account-switch orchestration. Cross-tab sync
/// writers serialize through [acquireLease]/[renewLease]/[releaseLease] and
/// check their token atomically inside [compareAndCommit].
class BrowserOwnerFence {
  static const contextKey = '@atomic/context/v1';
  static const leaseKey = '@atomic/lease/v1';
  static const _reservedPrefix = '@atomic/';
  final BrowserRecordBoundary _boundary;
  const BrowserOwnerFence(this._boundary);

  /// Acquire or supersede a monotonic sync lease inside one write transaction.
  /// Passing [forceSupersede] is reserved for callers holding an exclusive
  /// browser Web Lock for this owner, proving no live tab still owns the lock.
  Future<SyncLeaseToken> acquireLease({
    required BrowserOwnerContext expected,
    required String holder,
    required int nowMs,
    required int ttlMs,
    bool forceSupersede = false,
  }) async {
    _boundary._checkOpen();
    expected._validate();
    if (holder.isEmpty ||
        holder.length > 128 ||
        nowMs < 0 ||
        ttlMs < 1 ||
        nowMs > BrowserOwnerContext.maxEpoch - ttlMs) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
    SyncLeaseToken? acquired;
    await _guarded(expected, 'readwrite', (store, settled) {
      final request = store.get(leaseKey.toJS);
      settled.observe(request);
      request.onsuccess = ((JSAny? _) {
        try {
          int nextTerm = 1;
          final raw = request.result;
          if (raw != null) {
            final current = _StoredLease.decode(raw, expected);
            final heldByOther = current.holder != null &&
                current.holder != holder &&
                current.expiresAtMs > nowMs;
            if (heldByOther && !forceSupersede) {
              settled.abortWith(BrowserRecordFailure.leaseHeld);
              return;
            }
            if (current.term >= BrowserOwnerContext.maxEpoch) {
              settled.abortWith(BrowserRecordFailure.transitionRefused);
              return;
            }
            nextTerm = current.term + 1;
          }
          final expiresAtMs = nowMs + ttlMs;
          final stored = _StoredLease(
            owner: expected.owner,
            epoch: expected.epoch,
            holder: holder,
            term: nextTerm,
            expiresAtMs: expiresAtMs,
          );
          acquired = SyncLeaseToken(
            owner: expected.owner,
            epoch: expected.epoch,
            holder: holder,
            term: nextTerm,
            expiresAtMs: expiresAtMs,
          );
          settled.observe(store.put(stored.encode().toJS, leaseKey.toJS));
        } on BrowserRecordException catch (error) {
          settled.abortWith(error.code);
        } catch (_) {
          settled.abortWith(BrowserRecordFailure.enqueue);
        }
      }).toJS;
    });
    return acquired!;
  }

  Future<SyncLeaseToken> renewLease({
    required SyncLeaseToken token,
    required int nowMs,
    required int ttlMs,
  }) async {
    _boundary._checkOpen();
    final expected =
        BrowserOwnerContext(owner: token.owner, epoch: token.epoch);
    expected._validate();
    if (nowMs < 0 ||
        ttlMs < 1 ||
        nowMs > BrowserOwnerContext.maxEpoch - ttlMs) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
    SyncLeaseToken? renewed;
    await _guarded(expected, 'readwrite', (store, settled) {
      final request = store.get(leaseKey.toJS);
      settled.observe(request);
      request.onsuccess = ((JSAny? _) {
        try {
          final current = _StoredLease.decode(request.result, expected);
          if (!current.matchesToken(token, nowMs)) {
            settled.abortWith(BrowserRecordFailure.leaseLost);
            return;
          }
          final nextExpiry = nowMs + ttlMs > current.expiresAtMs
              ? nowMs + ttlMs
              : current.expiresAtMs;
          final stored = _StoredLease(
            owner: expected.owner,
            epoch: expected.epoch,
            holder: token.holder,
            term: token.term,
            expiresAtMs: nextExpiry,
          );
          renewed = token._withExpiry(nextExpiry);
          settled.observe(store.put(stored.encode().toJS, leaseKey.toJS));
        } on BrowserRecordException catch (error) {
          settled.abortWith(error.code);
        } catch (_) {
          settled.abortWith(BrowserRecordFailure.enqueue);
        }
      }).toJS;
    });
    return renewed!;
  }

  Future<void> verifyLease({
    required SyncLeaseToken token,
    required int nowMs,
  }) async {
    _boundary._checkOpen();
    final expected =
        BrowserOwnerContext(owner: token.owner, epoch: token.epoch);
    expected._validate();
    await _guarded(expected, 'readonly', (store, settled) {
      final request = store.get(leaseKey.toJS);
      settled.observe(request);
      request.onsuccess = ((JSAny? _) {
        try {
          final current = _StoredLease.decode(request.result, expected);
          if (!current.matchesToken(token, nowMs)) {
            settled.abortWith(BrowserRecordFailure.leaseLost);
          }
        } on BrowserRecordException catch (error) {
          settled.abortWith(error.code);
        } catch (_) {
          settled.abortWith(BrowserRecordFailure.enqueue);
        }
      }).toJS;
    });
  }

  /// Clears holder while keeping [term] so delayed requests with this token
  /// stay permanently rejected. Never clears a newer leader's lease.
  Future<bool> releaseLease({required SyncLeaseToken token}) async {
    _boundary._checkOpen();
    final expected =
        BrowserOwnerContext(owner: token.owner, epoch: token.epoch);
    expected._validate();
    var released = false;
    await _guarded(expected, 'readwrite', (store, settled) {
      final request = store.get(leaseKey.toJS);
      settled.observe(request);
      request.onsuccess = ((JSAny? _) {
        try {
          if (request.result == null) return;
          final current = _StoredLease.decode(request.result, expected);
          if (current.holder != token.holder || current.term != token.term) {
            return;
          }
          released = true;
          final cleared = _StoredLease(
            owner: expected.owner,
            epoch: expected.epoch,
            holder: null,
            term: current.term,
            expiresAtMs: 0,
          );
          settled.observe(store.put(cleared.encode().toJS, leaseKey.toJS));
        } on BrowserRecordException {
          // Leave malformed lease untouched on release; next acquire fails closed.
        } catch (_) {
          settled.abortWith(BrowserRecordFailure.enqueue);
        }
      }).toJS;
    });
    return released;
  }

  /// Only an entirely empty store can receive an initial owner. Existing rows
  /// without a context are retained and refused, never assigned or cleared.
  Future<void> bootstrap(BrowserOwnerContext context) async {
    _boundary._checkOpen();
    context._validate();
    final encoded = context._encode();
    final transaction = _boundary._begin('readwrite');
    final settled = _Settlement(transaction);
    try {
      final store = transaction.objectStore(
        BrowserRecordBoundary._storeName.toJS,
      );
      final request = store.openCursor();
      settled.observe(request);
      request.onsuccess = ((JSAny? _) {
        try {
          if (request.result != null) {
            settled.abortWith(BrowserRecordFailure.bootstrapRefused);
          } else {
            settled.observe(store.add(encoded.toJS, contextKey.toJS));
          }
        } catch (_) {
          settled.abortWith(BrowserRecordFailure.enqueue);
        }
      }).toJS;
    } catch (_) {
      settled.abortWith(BrowserRecordFailure.enqueue);
    }
    await settled.future;
  }

  /// Advance the same owner's epoch exactly once. No data row is touched.
  /// Any valid lease row from [expected] is atomically cleared and moved to
  /// [next] while preserving monotonic [term], so old tokens stay permanently
  /// fenced and the successor epoch can acquire immediately. Cross-owner
  /// transitions are refused until a dedicated-account DB design.
  Future<void> transition({
    required BrowserOwnerContext expected,
    required BrowserOwnerContext next,
  }) async {
    _boundary._checkOpen();
    expected._validate();
    next._validate();
    if (expected.owner != next.owner ||
        expected.epoch == BrowserOwnerContext.maxEpoch ||
        next.epoch != expected.epoch + 1) {
      throw const BrowserRecordException(
        BrowserRecordFailure.transitionRefused,
      );
    }
    final encoded = next._encode();
    await _guarded(expected, 'readwrite', (store, settled) {
      final leaseRequest = store.get(leaseKey.toJS);
      settled.observe(leaseRequest);
      leaseRequest.onsuccess = ((JSAny? _) {
        try {
          final rawLease = leaseRequest.result;
          if (rawLease != null) {
            final current = _StoredLease.decode(rawLease, expected);
            final advanced = _StoredLease(
              owner: next.owner,
              epoch: next.epoch,
              holder: null,
              term: current.term,
              expiresAtMs: 0,
            );
            settled.observe(store.put(advanced.encode().toJS, leaseKey.toJS));
          }
          settled.observe(store.put(encoded.toJS, contextKey.toJS));
        } on BrowserRecordException catch (error) {
          settled.abortWith(error.code);
        } catch (_) {
          settled.abortWith(BrowserRecordFailure.enqueue);
        }
      }).toJS;
    });
  }

  Future<void> commitBatch({
    required BrowserOwnerContext expected,
    Map<String, String> puts = const {},
    Map<String, String> inserts = const {},
    Set<String> deletes = const {},
  }) async {
    _boundary._checkOpen();
    expected._validate();
    final batch = BrowserRecordBoundary._prepareBatch(puts, inserts, deletes);
    if (batch.keys.any((key) => key.startsWith(_reservedPrefix))) {
      throw const BrowserRecordException(BrowserRecordFailure.reservedKey);
    }
    await _guarded(expected, 'readwrite', batch.enqueue);
  }

  /// Verify the context before collecting rows in the same readonly snapshot.
  /// Internal context is excluded from the existing 256-domain-row/4MiB bounds.
  Future<Map<String, String>> readSnapshot(BrowserOwnerContext expected) async {
    _boundary._checkOpen();
    expected._validate();
    final records = <String, String>{};
    await _guarded(expected, 'readonly', (store, settled) {
      BrowserRecordBoundary._collectRecords(
        store,
        settled,
        records,
        omitContext: true,
      );
    });
    return Map<String, String>.unmodifiable(records);
  }

  Future<void> _guarded(
    BrowserOwnerContext expected,
    String mode,
    void Function(_Store, _Settlement) enqueue,
  ) async {
    final transaction = _boundary._begin(mode);
    final settled = _Settlement(transaction);
    try {
      final store = transaction.objectStore(
        BrowserRecordBoundary._storeName.toJS,
      );
      final request = store.get(contextKey.toJS);
      settled.observe(request);
      request.onsuccess = ((JSAny? _) {
        try {
          final current = BrowserOwnerContext._decode(request.result);
          if (!current._matches(expected)) {
            settled.abortWith(BrowserRecordFailure.contextMismatch);
            return;
          }
          // No await, crypto or network: admission remains in this transaction.
          enqueue(store, settled);
        } on BrowserRecordException catch (error) {
          settled.abortWith(error.code);
        } catch (_) {
          settled.abortWith(BrowserRecordFailure.enqueue);
        }
      }).toJS;
    } catch (_) {
      settled.abortWith(BrowserRecordFailure.enqueue);
    }
    await settled.future;
  }
}
