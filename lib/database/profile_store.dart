import 'dart:convert';

import 'package:cryptography/dart.dart';

import '../api/sync_envelope.dart';
import '../platform/browser_record_boundary.dart';
import 'note.dart' show NoteKind, newId;

part 'profile_outbox.dart';
part 'profile_pull.dart';

Never _invalid() =>
    throw const BrowserRecordException(BrowserRecordFailure.invalidRecord);
Never _limit() =>
    throw const BrowserRecordException(BrowserRecordFailure.limit);

String _digest(Object value) => base64Url
    .encode(const DartSha256().hashSync(utf8.encode(jsonEncode(value))).bytes);

/// Immutable portable data plus device-only sync facts. The old preview Note
/// cannot carry important or sealed notes. Never pass these through that model.
final class ProfileNote {
  final String id;
  final NoteKind kind;
  final String title;
  final String body;
  final List<({String text, bool done})> items;
  final bool pinned, important, deleted;
  // Keep UTC ISO strings. JS Date truncates the last three fractional digits.
  final String createdAt, updatedAt;
  final String? payload;
  final bool dirty;
  final bool remoteProtected;
  final bool writeRetry;
  bool get locked => remoteProtected || payload != null;
  final int serverVersion;
  final String syncedSig;

  static final _uuid =
      RegExp(r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$');
  static final _instant =
      RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}(?:\d{3})?Z$');

  static bool _validTime(String raw) {
    if (!_instant.hasMatch(raw)) return false;
    final millis = '${raw.substring(0, 23)}Z';
    return DateTime.tryParse(millis)?.toIso8601String() == millis;
  }

  ProfileNote({
    required this.id,
    required this.createdAt,
    required this.updatedAt,
    this.kind = NoteKind.text,
    this.title = '',
    this.body = '',
    List<({String text, bool done})> items = const [],
    this.pinned = false,
    this.important = false,
    this.deleted = false,
    this.payload,
    this.dirty = false,
    this.remoteProtected = false,
    this.writeRetry = false,
    this.serverVersion = 0,
    this.syncedSig = '',
  }) : items = List.unmodifiable(items) {
    if (!_uuid.hasMatch(id) ||
        !_validTime(createdAt) ||
        !_validTime(updatedAt) ||
        (writeRetry && (!dirty || locked || serverVersion == 0)) ||
        serverVersion < 0 ||
        serverVersion > BrowserOwnerContext.maxEpoch ||
        (payload != null &&
            (payload!.isEmpty ||
                payload!.length > 393216 ||
                title.isNotEmpty ||
                body.isNotEmpty ||
                items.isNotEmpty))) {
      _invalid();
    }
    if (syncedSig.length > BrowserRecordBoundary.maxBytes ||
        utf8.encode(jsonEncode(toPortable())).length > 1024 * 1024) {
      _limit();
    }
  }

  /// Device-only change detector. Include Important and sealed bytes, but
  /// exclude identity, timestamps and server metadata changed by settlement.
  String get contentSig => BrowserPush._contentSig(BrowserPush._row(this));

  /// Matches ArchiveNoteCodec's portable field order. Device sync facts never
  /// enter the archive, which authenticates the bytes separately.
  Map<String, Object> toPortable() => {
        'id': id,
        'kind': kind.name,
        'title': title,
        'body': body,
        'items': [
          for (final item in items) {'t': item.text, 'd': item.done}
        ],
        'pinned': pinned,
        'important': important,
        'deleted': deleted,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
        if (payload != null) 'encV': 1,
        if (payload != null) 'payload': payload!,
      };

  factory ProfileNote.fromPortable(Map<String, dynamic> value,
      {bool dirty = false,
      bool remoteProtected = false,
      bool writeRetry = false,
      int serverVersion = 0,
      String syncedSig = ''}) {
    try {
      final sealed = value.containsKey('payload') || value.containsKey('encV');
      if (value.length != (sealed ? 12 : 10) ||
          (sealed && (value['encV'] != 1 || value['payload'] is! String))) {
        _invalid();
      }
      return ProfileNote(
        id: value['id'] as String,
        kind: NoteKind.values.byName(value['kind'] as String),
        title: value['title'] as String,
        body: value['body'] as String,
        items: [
          for (final item in value['items'] as List)
            if (item is Map && item.length == 2)
              (text: item['t'] as String, done: item['d'] as bool)
            else
              _invalid(),
        ],
        pinned: value['pinned'] as bool,
        important: value['important'] as bool,
        deleted: value['deleted'] as bool,
        createdAt: value['createdAt'] as String,
        updatedAt: value['updatedAt'] as String,
        payload: value['payload'] as String?,
        dirty: dirty,
        remoteProtected: remoteProtected,
        writeRetry: writeRetry,
        serverVersion: serverVersion,
        syncedSig: syncedSig,
      );
    } on BrowserRecordException {
      rethrow;
    } catch (_) {
      _invalid();
    }
  }

  Map<String, Object> _local() => {
        'note': toPortable(),
        'dirty': dirty,
        if (remoteProtected) 'remoteProtected': true,
        if (writeRetry) 'writeRetry': true,
        'serverVersion': serverVersion,
        'syncedSig': syncedSig,
      };
}

/// A single bounded document makes the exact preimage also the aggregate
/// capacity predicate. Even disjoint edits based on stale data must reload.
final class ProfileSnapshot {
  final BrowserOwnerContext _context;
  final String? _raw;
  final Map<String, ProfileNote> notes;
  final BrowserPush? push;
  final int pullCursor;

  ProfileSnapshot._(this._context, this._raw, Map<String, ProfileNote> rows,
      [this.push, this.pullCursor = 0])
      : notes = Map.unmodifiable(rows);

  static String _encode(BrowserOwnerContext owner,
      Map<String, ProfileNote> rows, BrowserPush? push, int pullCursor) {
    if (rows.length > BrowserRecordBoundary.maxRecords) _limit();
    final ids = rows.keys.toList()..sort();
    final out = StringBuffer('{"schema":1,"notes":[');
    final cursor = pullCursor == 0 ? '' : ',"pullCursor":$pullCursor';
    var bytes =
        utf8.encode(ProfileStore._key).length + out.length + cursor.length + 2;
    for (final id in ids) {
      final row = jsonEncode(rows[id]!._local());
      bytes += utf8.encode(row).length + (id == ids.first ? 0 : 1);
      if (bytes > BrowserRecordBoundary.maxBytes) _limit();
      if (id != ids.first) out.write(',');
      out.write(row);
    }
    if (push == null) return (out..write(']$cursor}')).toString();
    // Reserve room for the receipt even if another edit fills the profile.
    final journal = ',"push":${jsonEncode(push._encode(owner))}';
    // A result has a 36-byte UUID, at most 16 version digits, and a
    // 27-byte timestamp or a bounded error code, plus JSON framing.
    final reserve =
        push.acknowledged ? 0 : 32 + 192 * push.envelope.rows.length;
    if (bytes + utf8.encode(journal).length + reserve >
        BrowserRecordBoundary.maxBytes) {
      _limit();
    }
    return (out
          ..write(']$cursor')
          ..write(journal)
          ..write('}'))
        .toString();
  }

  static Future<ProfileSnapshot> _read(
      BrowserOwnerContext owner, Map<String, String> raw) async {
    if (raw.isEmpty) return ProfileSnapshot._(owner, null, {});
    final value = raw[ProfileStore._key];
    if (raw.length != 1 || value == null) _invalid();
    try {
      final json = jsonDecode(value) as Map;
      final entries = json['notes'] as List;
      if (entries.length > BrowserRecordBoundary.maxRecords) _limit();
      final rows = <String, ProfileNote>{};
      for (final entry in entries.cast<Map>()) {
        final note = ProfileNote.fromPortable(
            entry['note'] as Map<String, dynamic>,
            dirty: entry['dirty'] as bool,
            remoteProtected: (entry['remoteProtected'] as bool?) ?? false,
            writeRetry: (entry['writeRetry'] as bool?) ?? false,
            serverVersion: entry['serverVersion'] as int,
            syncedSig: entry['syncedSig'] as String);
        if (rows.containsKey(note.id)) _invalid();
        rows[note.id] = note;
      }
      // Reject duplicate keys, unknown fields, invalid versions and lossy JS
      // number coercions instead of normalizing suspect storage on the next write.
      final push = json.containsKey('push')
          ? await BrowserPush._read(json['push'] as Map, rows)
          : null;
      final cursor = json.containsKey('pullCursor') ? json['pullCursor'] : 0;
      if (cursor is! int ||
          cursor < 0 ||
          cursor > BrowserOwnerContext.maxEpoch ||
          _encode(owner, rows, push, cursor) != value) {
        _invalid();
      }
      return ProfileSnapshot._(owner, value, rows, push, cursor);
    } on BrowserRecordException {
      rethrow;
    } catch (_) {
      _invalid();
    }
  }
}

/// Browser-only, owner-scoped IndexedDB. Local identity is a consistency
/// fence, never an authorization check or an encryption key.
final class ProfileStore {
  static const _key = 'profile/notes/v1';
  final BrowserRecordBoundary _boundary;
  final BrowserOwnerContext context;
  final BrowserOwnerFence _fence;
  ProfileStore._(this._boundary, this.context)
      : _fence = BrowserOwnerFence(_boundary);

  static String databaseName(String owner) {
    if (owner.isEmpty || owner.length > 128) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
    final bytes = utf8.encode(owner);
    if (bytes.length > 128 ||
        utf8.decode(bytes, allowMalformed: false) != owner) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
    return 'atomic.profile.v1.${base64Url.encode(const DartSha256().hashSync(bytes).bytes)}';
  }

  static Future<ProfileStore> open(BrowserOwnerContext context) async {
    if (context.epoch < 1 || context.epoch > BrowserOwnerContext.maxEpoch) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidContext);
    }
    final db = await BrowserRecordBoundary.open(databaseName(context.owner));
    final store = ProfileStore._(db, context);
    try {
      try {
        await store.read();
      } on BrowserRecordException catch (error) {
        if (error.code != BrowserRecordFailure.missingContext) rethrow;
        try {
          await store._fence.bootstrap(context);
        } on BrowserRecordException catch (race) {
          if (race.code != BrowserRecordFailure.bootstrapRefused) rethrow;
          // Another tab may have won bootstrap. Orphan data still fails closed.
          await store.read();
        }
      }
      return store;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  Future<ProfileSnapshot> read() async =>
      ProfileSnapshot._read(context, await _fence.readSnapshot(context));

  void _checkOwner(ProfileSnapshot before) {
    if (before._context.owner != context.owner ||
        before._context.epoch != context.epoch) {
      throw const BrowserRecordException(BrowserRecordFailure.contextMismatch);
    }
  }

  /// Deletions are explicit tombstone upserts. Nothing is silently purged.
  Future<ProfileSnapshot> commit(
      ProfileSnapshot before, List<ProfileNote> upserts) async {
    _checkOwner(before);
    if (upserts.isEmpty || upserts.length > BrowserRecordBoundary.maxRecords) {
      throw const BrowserRecordException(BrowserRecordFailure.invalidBatch);
    }
    final rows = Map.of(before.notes);
    final seen = <String>{};
    for (final note in upserts) {
      if (!seen.add(note.id)) _invalid();
      rows[note.id] = note;
    }
    final push = before.push;
    if (push != null) {
      for (final row in push.envelope.rows) {
        final local = rows[row['id']]!;
        if (!local.dirty || local.serverVersion != row['base_version']) {
          _invalid();
        }
      }
    }
    return _write(before, rows, push);
  }

  Future<ProfileSnapshot> _write(
      ProfileSnapshot before, Map<String, ProfileNote> rows, BrowserPush? push,
      {int? pullCursor, SyncLeaseToken? lease, int? leaseNowMs}) async {
    final cursor = pullCursor ?? before.pullCursor;
    final value = ProfileSnapshot._encode(context, rows, push, cursor);
    if (push == null && rows.values.any((note) => note.dirty && !note.locked)) {
      final size = utf8.encode(value).length;
      final priorSize = utf8.encode(before._raw ?? '').length;
      // Keep room for one full validated note, its envelope, and its receipt.
      // Earlier snapshots can still be read or reduced if already above this.
      const reserved = 410000;
      if (size > BrowserRecordBoundary.maxBytes - reserved &&
          (size > priorSize ||
              !before.notes.values.any((note) => note.dirty && !note.locked))) {
        _limit();
      }
    }
    await _fence.compareAndCommit(
        expected: context,
        expectedRecords: {_key: before._raw},
        expectedLease: lease,
        leaseNowMs: leaseNowMs,
        puts: {_key: value});
    return ProfileSnapshot._(context, value, rows, push, cursor);
  }

  Future<SyncLeaseToken> acquireSyncLease({
    required String holder,
    required int nowMs,
    required int ttlMs,
    bool forceSupersede = false,
  }) =>
      _fence.acquireLease(
        expected: context,
        holder: holder,
        nowMs: nowMs,
        ttlMs: ttlMs,
        forceSupersede: forceSupersede,
      );

  Future<SyncLeaseToken> renewSyncLease({
    required SyncLeaseToken token,
    required int nowMs,
    required int ttlMs,
  }) =>
      _fence.renewLease(token: token, nowMs: nowMs, ttlMs: ttlMs);

  Future<void> verifySyncLease({
    required SyncLeaseToken token,
    required int nowMs,
  }) =>
      _fence.verifyLease(token: token, nowMs: nowMs);

  Future<bool> releaseSyncLease({required SyncLeaseToken token}) =>
      _fence.releaseLease(token: token);

  /// All handles from the old epoch become stale, including this one.
  Future<void> advanceEpoch() => _fence.transition(
        expected: context,
        next:
            BrowserOwnerContext(owner: context.owner, epoch: context.epoch + 1),
      );

  void close() => _boundary.close();
}
