part of 'profile_store.dart';

void validateBrowserSyncContent(ProfileNote note) =>
    BrowserPush._checkContent(BrowserPush._row(note));

extension ProfilePull on ProfileStore {
  /// Commits a page and its sequence in the same IndexedDB write. A changed
  /// cloud version never replaces an unsynced local edit.
  Future<ProfileSnapshot?> applyPull(
      ProfileSnapshot before, Map<String, dynamic> reply,
      {bool keepBoth = false, SyncLeaseToken? lease, int? leaseNowMs}) async {
    _checkOwner(before);
    if (before.push != null) _invalid();
    final next = reply['nextCursor'];
    final more = reply['hasMore'];
    final rows = reply['rows'];
    if (next is! int ||
        next < before.pullCursor ||
        next > BrowserOwnerContext.maxEpoch ||
        more is! bool ||
        rows is! List ||
        rows.length > 10 ||
        (more && rows.isEmpty) ||
        (next == before.pullCursor && (more || rows.isNotEmpty)) ||
        (reply.containsKey('skipped') && reply['skipped'] != 0)) {
      _invalid();
    }

    final notes = Map.of(before.notes);
    final seen = <String>{};
    var unresolvedConflict = false;
    var applied = false;
    for (final row in rows) {
      final remote = _fromServer(row);
      if (!seen.add(remote.id)) _invalid();
      final local = notes[remote.id];
      if (local != null &&
          local.writeRetry &&
          !remote.locked &&
          local.serverVersion == remote.serverVersion &&
          local.syncedSig == remote.contentSig) {
        // An unchanged retry can keep the old version. A matching pull
        // resolves that recovery, while a newer local edit remains pending.
        final dirty = local.contentSig != remote.contentSig;
        notes[remote.id] = ProfileNote.fromPortable(local.toPortable(),
            dirty: dirty,
            serverVersion: local.serverVersion,
            syncedSig: local.syncedSig);
        applied = true;
        continue;
      }
      if (local != null && local.serverVersion >= remote.serverVersion) {
        continue;
      }
      if (local != null && local.dirty && remote.remoteProtected) {
        applied = true;
        // Stop showing stale plaintext immediately. Keep the user's unsent
        // change private and blocked from upload until the note is unlocked.
        notes[remote.id] = ProfileNote.fromPortable(
          local.toPortable(),
          dirty: true,
          remoteProtected: true,
          serverVersion: remote.serverVersion,
          syncedSig: local.syncedSig,
        );
        continue;
      }
      if (local != null && local.dirty) {
        // A locked note can bind ciphertext to its identity. Only re-key a
        // plain, live edit on explicit user request.
        if (!keepBoth || local.payload != null || local.deleted) {
          unresolvedConflict = true;
          continue;
        }
        final copy = ProfileNote.fromPortable(
          {...local.toPortable(), 'id': newId()},
          dirty: true,
        );
        if (notes.containsKey(copy.id)) _invalid();
        notes[copy.id] = copy;
      }
      applied = true;
      notes[remote.id] = ProfileNote.fromPortable(remote.toPortable(),
          remoteProtected: remote.remoteProtected,
          serverVersion: remote.serverVersion,
          syncedSig: remote.contentSig);
    }
    if (unresolvedConflict) {
      // Persist safety updates from the page. Reading it again is harmless
      // because applied rows now have the newer revision. Do not skip the
      // unresolved row by advancing the cursor.
      if (applied) {
        await _write(before, notes, null, lease: lease, leaseNowMs: leaseNowMs);
      }
      return null;
    }
    if (rows.isEmpty && next == before.pullCursor) return before;
    return _write(before, notes, null,
        pullCursor: next, lease: lease, leaseNowMs: leaseNowMs);
  }

  ProfileNote _fromServer(Object? row) {
    if (row is! Map<String, dynamic> ||
        (row['enc_v'] != 0 && row['enc_v'] != 1) ||
        (row['enc_v'] == 0 && row['payload'] != null) ||
        (row.containsKey('protected') && row['protected'] != true) ||
        (row.containsKey('important') && row['important'] is! bool) ||
        row['version'] is! int ||
        row['version'] < 0 ||
        row['items'] is! List) {
      _invalid();
    }
    // Server can return a content-free tombstone if Drive has purged the
    // original encrypted file. Keep the tombstone and never fabricate content.
    final purgedSealed = row['enc_v'] == 1 &&
        row['deleted'] == true &&
        row['payload'] == null &&
        row['title'] == '' &&
        row['body'] == '' &&
        (row['items'] as List).isEmpty;
    final protected = row['protected'] == true || purgedSealed;
    if (protected &&
        (row['enc_v'] != 1 ||
            row['payload'] != null ||
            row['title'] != '' ||
            row['body'] != '' ||
            (row['items'] as List).isNotEmpty)) {
      _invalid();
    }
    return ProfileNote.fromPortable({
      'id': row['id'],
      'kind': row['kind'],
      'title': row['title'],
      'body': row['body'],
      'items': [
        for (final item in row['items'] as List)
          if (item is Map && item.length == 2)
            {'t': item['text'], 'd': item['done']}
          else
            _invalid(),
      ],
      'pinned': row['pinned'],
      'important': row['important'] ?? false,
      'deleted': row['deleted'],
      'createdAt': row['created_at'],
      'updatedAt': row['updated_at'],
      if (row['enc_v'] == 1 && !protected) ...{
        'encV': 1,
        'payload': row['payload'],
      },
    }, remoteProtected: protected, serverVersion: row['version'] as int);
  }
}
