part of 'profile_store.dart';

/// One frozen push per profile. New edits may commit while its result is
/// uncertain. Only a complete, correlated reply can advance the journal.
final class BrowserPush {
  final SyncEnvelope envelope;
  final Map<String, int>? accepted;
  final Map<String, String> failures;
  final Map<String, String> _times;
  final Map<String, int> conflictVersions;
  final Set<String> _unchanged;

  BrowserPush._(this.envelope,
      [this.accepted,
      this.failures = const {},
      this._times = const {},
      this.conflictVersions = const {},
      this._unchanged = const <String>{}]);

  bool get acknowledged => accepted != null;

  static Map<String, dynamic> _row(ProfileNote note) => {
        'id': note.id,
        'kind': note.kind.name,
        'title': note.title,
        'body': note.body,
        'items': [
          for (final item in note.items) {'text': item.text, 'done': item.done}
        ],
        'pinned': note.pinned,
        'important': note.important,
        'deleted': note.deleted,
        'created_at': note.createdAt,
        'updated_at': note.updatedAt,
        'enc_v': note.payload == null ? 0 : 1,
        'payload': note.payload,
        'base_version': note.serverVersion,
      };

  static String _contentSig(Map<String, dynamic> row) => _digest([
        row['kind'],
        row['title'],
        row['body'],
        row['items'],
        row['pinned'],
        row['important'],
        row['deleted'],
        row['enc_v'],
        row['payload'],
      ]);

  static void _checkContent(Map<String, dynamic> row) {
    // Matches the Server note validator's full row with normalized encV.
    final content = {...row, 'encV': row['enc_v']};
    if ((row['title'] as String).length > 300 ||
        (row['body'] as String).length > 262144 ||
        utf8.encode(jsonEncode(content)).length > 400000) {
      _limit();
    }
  }

  Map<String, Object> _encode(BrowserOwnerContext owner) {
    final data = <String, Object>{
      'wire': envelope.toWire(),
      'fingerprint': envelope.fingerprint,
      if (acknowledged)
        'results': [
          for (final row in envelope.rows)
            if (accepted!.containsKey(row['id']))
              {
                'id': row['id'],
                'ok': true,
                'version': accepted![row['id']],
                'updated_at': _times[row['id']],
                if (_unchanged.contains(row['id'])) 'unchanged': true,
              }
            else
              {
                'id': row['id'],
                'ok': false,
                'error': failures[row['id']],
                if (conflictVersions.containsKey(row['id']))
                  'version': conflictVersions[row['id']]
              },
        ],
    };

    // The protocol fingerprint omits requestId and the receipt. Bind those
    // locally to this profile across epoch changes. This detects corruption,
    // not malicious modification by a writer with access to IndexedDB.
    return {
      ...data,
      'checksum': _digest([owner.owner, data])
    };
  }

  static Future<BrowserPush> _read(
      Map value, Map<String, ProfileNote> notes) async {
    final wire = value['wire'] as Map;
    final envelope = await SyncEnvelope.prepare(
      requestId: wire['requestId'] as String,
      mode: SyncEnvelopeMode.values.byName(wire['mode'] as String),
      rows: (wire['rows'] as List).cast<Map<String, dynamic>>(),
    );
    for (final row in envelope.rows) {
      final note = notes[row['id']];
      if (note == null ||
          !note.dirty ||
          note.serverVersion != row['base_version'] ||
          row['important'] is! bool ||
          !ProfileNote._validTime(row['updated_at'] as String) ||
          !ProfileNote._validTime(row['created_at'] as String)) {
        _invalid();
      }
      _checkContent(row);
      if (row['enc_v'] == 1) {
        if (row['payload'] is! String ||
            (row['payload'] as String).isEmpty ||
            (row['payload'] as String).length > 393216 ||
            row['title'] != '' ||
            row['body'] != '' ||
            (row['items'] as List).isNotEmpty) {
          _invalid();
        }
      } else if (row['payload'] != null) {
        _invalid();
      }
    }
    final pending = BrowserPush._(envelope);
    return value.containsKey('results')
        ? pending._withResults(value['results'])
        : pending;
  }

  BrowserPush _withResults(Object? results) {
    if (results is! List || results.length != envelope.rows.length) _invalid();
    final remaining = {
      for (final row in envelope.rows)
        row['id'] as String: row['base_version'] as int
    };
    final versions = <String, int>{};
    final times = <String, String>{};
    final errors = <String, String>{};
    final conflicts = <String, int>{};
    final unchanged = <String>{};
    for (final result in results) {
      if (result is! Map || result['id'] is! String) _invalid();
      final id = result['id'] as String;
      final base = remaining.remove(id);
      if (base == null) _invalid();
      if (result['ok'] == false) {
        final error = result['error'];
        const errorsAllowed = {
          'note_write_failed',
          'note_write_interrupted',
          'note_conflict',
          'note_protected',
        };
        if (!errorsAllowed.contains(error)) {
          _invalid();
        }
        if (result.containsKey('version')) {
          final version = result['version'];
          if ((error != 'note_conflict' && error != 'note_protected') ||
              version is! int ||
              version < 0 ||
              version > BrowserOwnerContext.maxEpoch) {
            _invalid();
          }
          if (error == 'note_conflict') conflicts[id] = version;
        }
        if (result.containsKey('updated_at') ||
            result.containsKey('unchanged')) {
          _invalid();
        }
        errors[id] = error as String;
      } else {
        final version = result['version'];
        final updated = result['updated_at'];
        if (result['ok'] != true ||
            result.containsKey('error') ||
            version is! int ||
            version < 1 ||
            version < base ||
            version > BrowserOwnerContext.maxEpoch ||
            updated is! String ||
            !ProfileNote._validTime(updated)) {
          _invalid();
        }
        if (result.containsKey('unchanged')) {
          if (result['unchanged'] != true || version != base) _invalid();
          unchanged.add(id);
        }
        versions[id] = version;
        times[id] = updated;
      }
    }
    return BrowserPush._(
        envelope,
        Map.unmodifiable(versions),
        Map.unmodifiable(errors),
        Map.unmodifiable(times),
        Map.unmodifiable(conflicts),
        Set.unmodifiable(unchanged));
  }
}

extension ProfileOutbox on ProfileStore {
  /// The caller chooses the dirty rows after enforcing vault policy.
  /// Return the actual persisted envelope before dispatching any bytes.
  Future<ProfileSnapshot> preparePush(ProfileSnapshot before, List<String> ids,
      {required SyncEnvelopeMode mode,
      SyncLeaseToken? lease,
      int? leaseNowMs}) async {
    _checkOwner(before);
    if (before.push != null ||
        ids.isEmpty ||
        ids.length > SyncEnvelope.maxRows ||
        ids.toSet().length != ids.length) {
      _invalid();
    }
    final rows = <Map<String, dynamic>>[];
    for (final id in ids) {
      final note = before.notes[id];
      if (note == null || !note.dirty || note.remoteProtected) _invalid();
      final row = BrowserPush._row(note);
      BrowserPush._checkContent(row);
      rows.add(row);
    }
    // IDs, row types and versions have already been validated above. The
    // projector also bounds the complete UTF-8 wire, independently of storage.
    final SyncEnvelope envelope;
    try {
      envelope = await SyncEnvelope.prepare(
          requestId: newId(), mode: mode, rows: rows);
    } on FormatException {
      _limit();
    }
    return _write(before, before.notes, BrowserPush._(envelope),
        lease: lease, leaseNowMs: leaseNowMs);
  }

  /// requestId comes from the dispatched request. The Server does not echo it.
  Future<ProfileSnapshot> acknowledgePush(ProfileSnapshot before,
      {required String requestId,
      required int status,
      required Map<String, dynamic> response,
      SyncLeaseToken? lease,
      int? leaseNowMs}) async {
    _checkOwner(before);
    final push = before.push;
    if (push == null ||
        push.acknowledged ||
        push.envelope.requestId != requestId) {
      _invalid();
    }
    if (response.containsKey('requestId') &&
        response['requestId'] != requestId) {
      _invalid();
    }
    final receipt = push._withResults(response['results']);
    if (receipt.failures.isEmpty) {
      if (status != 200 ||
          response['ok'] != true ||
          response.containsKey('error')) {
        _invalid();
      }
    } else if (status != 502 ||
        response['ok'] != false ||
        response['error'] != 'note_sync_failed') {
      _invalid();
    }
    final notes = Map.of(before.notes);
    for (final id in receipt.failures.keys) {
      if (receipt.failures[id] != 'note_protected') continue;
      final local = notes[id]!;
      // Apply protection with the receipt even when a sibling conflict
      // prevents settlement of the rest of this batch.
      notes[id] = ProfileNote.fromPortable(local.toPortable(),
          dirty: true,
          remoteProtected: true,
          serverVersion: local.serverVersion,
          syncedSig: local.syncedSig);
    }
    return _write(before, notes, receipt, lease: lease, leaseNowMs: leaseNowMs);
  }

  /// Release only an envelope the Server explicitly rejected before any writes.
  Future<ProfileSnapshot> releaseUncommittedPush(
      ProfileSnapshot before, String requestId,
      {SyncLeaseToken? lease, int? leaseNowMs}) {
    _checkOwner(before);
    final push = before.push;
    if (push == null ||
        push.acknowledged ||
        push.envelope.requestId != requestId) {
      _invalid();
    }
    return _write(before, before.notes, null,
        lease: lease, leaseNowMs: leaseNowMs);
  }

  /// Conflicts require a pull and version preservation in the transport layer.
  /// Leave the receipt intact until that work can be performed.
  Future<ProfileSnapshot> settlePush(ProfileSnapshot before,
      {bool retainConflictsForPull = false,
      SyncLeaseToken? lease,
      int? leaseNowMs}) async {
    _checkOwner(before);
    final push = before.push;
    if (push == null ||
        !push.acknowledged ||
        (!retainConflictsForPull &&
            push.failures.containsValue('note_conflict'))) {
      _invalid();
    }
    // A failed row keeps its original version and dirty state. The next
    // pull must observe the newer server version before that row can change.
    final notes = Map.of(before.notes);
    for (final sent in push.envelope.rows) {
      final id = sent['id'] as String;
      final version = push.accepted![id];
      final local = notes[id]!;
      if (push.failures[id] == 'note_protected') {
        notes[id] = ProfileNote.fromPortable(local.toPortable(),
            dirty: true,
            remoteProtected: true,
            serverVersion: local.serverVersion,
            syncedSig: local.syncedSig);
      }
      if (version == null) {
        final failure = push.failures[id];
        if (!local.locked &&
            local.serverVersion > 0 &&
            (failure == 'note_write_failed' ||
                failure == 'note_write_interrupted')) {
          notes[id] = ProfileNote.fromPortable(local.toPortable(),
              dirty: true,
              writeRetry: true,
              serverVersion: local.serverVersion,
              syncedSig: local.syncedSig);
        }
        continue;
      }
      final changed = jsonEncode(BrowserPush._row(local)) != jsonEncode(sent);
      final readbackPending = local.writeRetry &&
          version == local.serverVersion &&
          !push._unchanged.contains(id);
      final portable = local.toPortable();
      if (!changed) portable['updatedAt'] = push._times[id]!;
      notes[id] = ProfileNote.fromPortable(portable,
          dirty: changed || readbackPending,
          writeRetry: readbackPending,
          serverVersion: version,
          syncedSig: BrowserPush._contentSig(sent));
    }
    return _write(before, notes, null, lease: lease, leaseNowMs: leaseNowMs);
  }
}
