import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

import '../database/note.dart' show NoteKind;

/// Why an archive manifest, container, or entry was refused. [code] is stable
/// for callers and tests; [message] is safe to show and never contains archive
/// content.
class ArchiveFormatException implements Exception {
  const ArchiveFormatException(this.code, this.message);
  final String code;
  final String message;

  @override
  String toString() => 'ArchiveFormatException($code): $message';
}

/// Bounds checked before any entry is read, so a hostile archive cannot make
/// a reader allocate or expand without limit.
abstract final class ArchiveLimits {
  static const maxManifestBytes = 4 * 1024 * 1024;
  static const maxEntries = 5000;

  /// One portable note: the Server's 400,000-byte wire bound plus JSON margin.
  static const maxEntryBytes = 1024 * 1024;
  static const maxTotalBytes = 256 * 1024 * 1024;
}

/// Exact portable representation of one note, matching App C11
/// (`ArchiveNoteCodec`) and Web `ProfileNote.toPortable()` byte-for-byte.
///
/// Timestamps are preserved as canonical UTC ISO-8601 strings so microsecond
/// precision survives JavaScript `Date` truncation in browsers.
final class PortableNote {
  PortableNote({
    required this.id,
    required String createdAt,
    required String updatedAt,
    this.kind = NoteKind.text,
    this.title = '',
    this.body = '',
    List<({String text, bool done})> items = const [],
    this.pinned = false,
    this.important = false,
    this.deleted = false,
    this.payload,
  })  : createdAt = parseArchiveUtcTimestamp(createdAt, 'createdAt'),
        updatedAt = parseArchiveUtcTimestamp(updatedAt, 'updatedAt'),
        items = List.unmodifiable(items) {
    if (!ArchiveManifest._uuid.hasMatch(id)) {
      throw const ArchiveFormatException(
          'invalid_id', 'A note has an id that cannot be archived');
    }
    if (payload != null &&
        (payload!.isEmpty ||
            payload!.length > ArchiveNoteCodec.maxPayloadLength ||
            title.isNotEmpty ||
            body.isNotEmpty ||
            items.isNotEmpty)) {
      throw const ArchiveFormatException(
          'malformed', 'A sealed note must carry only its payload');
    }
    final encodedLength = utf8.encode(jsonEncode(toPortable())).length;
    if (encodedLength > ArchiveLimits.maxEntryBytes) {
      throw const ArchiveFormatException(
          'limit_exceeded', 'A note is too large to archive');
    }
  }

  final String id;
  final NoteKind kind;
  final String title;
  final String body;
  final List<({String text, bool done})> items;
  final bool pinned;
  final bool important;
  final bool deleted;
  final String createdAt;
  final String updatedAt;
  final String? payload;

  bool get isSealed => payload != null;

  /// Matches App `ArchiveNoteCodec` and Web `ProfileNote.toPortable()` field
  /// order exactly. Device sync metadata never enters the archive.
  Map<String, Object> toPortable() => {
        'id': id,
        'kind': kind.name,
        'title': title,
        'body': body,
        'items': [
          for (final item in items) {'t': item.text, 'd': item.done},
        ],
        'pinned': pinned,
        'important': important,
        'deleted': deleted,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
        if (payload != null) 'encV': 1,
        if (payload != null) 'payload': payload!,
      };

  /// Matches Web `ProfileNote.contentSig` (`BrowserPush._contentSig`).
  String get contentSig => _sha256Base64UrlJson([
        kind.name,
        title,
        body,
        [
          for (final item in items) {'text': item.text, 'done': item.done},
        ],
        pinned,
        important,
        deleted,
        payload == null ? 0 : 1,
        payload,
      ]);

  static String _sha256Base64UrlJson(Object value) => base64Url.encode(
      const DartSha256().hashSync(utf8.encode(jsonEncode(value))).bytes);
}

/// Vault parameters needed to open sealed entries elsewhere. Never a key,
/// phrase, verifier, or token: restoring sealed notes needs the phrase.
class ArchiveVault {
  const ArchiveVault({
    required this.encVersion,
    required this.kdfMemory,
    required this.kdfIterations,
    required this.kdfParallelism,
  });

  final int encVersion;
  final int kdfMemory;
  final int kdfIterations;
  final int kdfParallelism;

  Map<String, Object> toJson() => {
        'encVersion': encVersion,
        'kdf': {
          'memory': kdfMemory,
          'iterations': kdfIterations,
          'parallelism': kdfParallelism,
        },
      };

  static ArchiveVault parse(Object? value) {
    final map = _object(value, 'vault', const {'encVersion', 'kdf'});
    final kdf = _object(
      map['kdf'],
      'vault.kdf',
      const {'memory', 'iterations', 'parallelism'},
    );
    return ArchiveVault(
      encVersion: _int(map['encVersion'], 'vault.encVersion', min: 1, max: 1),
      kdfMemory: _int(kdf['memory'], 'vault.kdf.memory', min: 8, max: 1 << 22),
      kdfIterations:
          _int(kdf['iterations'], 'vault.kdf.iterations', min: 1, max: 64),
      kdfParallelism:
          _int(kdf['parallelism'], 'vault.kdf.parallelism', min: 1, max: 16),
    );
  }
}

/// One note in the archive. The content lives in a separate entry at [path],
/// which is always derived from [id], never taken from the archive.
class ArchiveEntry {
  ArchiveEntry({
    required this.id,
    required this.kind,
    required this.deleted,
    required this.sealed,
    required this.bytes,
    required this.sha256,
    required String updatedAt,
  }) : updatedAt = parseArchiveUtcTimestamp(updatedAt, 'updatedAt');

  final String id;
  final NoteKind kind;
  final bool deleted;

  /// The entry holds the note's vault payload instead of readable content;
  /// opening it needs the account's phrase.
  final bool sealed;
  final int bytes;
  final String sha256;

  /// Canonical UTC ISO-8601 timestamp string (preserving microseconds).
  final String updatedAt;

  String get path => ArchiveManifest.entryPath(id);

  Map<String, Object> toJson() => {
        'id': id,
        'path': path,
        'kind': kind.name,
        'deleted': deleted,
        'sealed': sealed,
        'bytes': bytes,
        'sha256': sha256,
        'updatedAt': updatedAt,
      };

  static ArchiveEntry parse(Object? value, int index) {
    final where = 'entries[$index]';
    final map = _object(value, where, const {
      'id',
      'path',
      'kind',
      'deleted',
      'sealed',
      'bytes',
      'sha256',
      'updatedAt',
    });
    final id = _string(map['id'], '$where.id', max: 36);
    if (!ArchiveManifest._uuid.hasMatch(id)) {
      throw ArchiveFormatException(
          'invalid_id', '$where has an invalid note id');
    }
    final path = _string(map['path'], '$where.path', max: 64);
    if (path != ArchiveManifest.entryPath(id)) {
      // Rejects traversal (../), absolute and backslash paths, and any entry
      // that points at another note's content.
      throw ArchiveFormatException(
          'invalid_path', '$where has an invalid path');
    }
    final kind = switch (map['kind']) {
      'text' => NoteKind.text,
      'todo' => NoteKind.todo,
      _ => throw ArchiveFormatException('malformed', '$where.kind is invalid'),
    };
    final sha = _string(map['sha256'], '$where.sha256', max: 64);
    if (!ArchiveManifest._sha256.hasMatch(sha)) {
      throw ArchiveFormatException('malformed', '$where.sha256 is invalid');
    }
    return ArchiveEntry(
      id: id,
      kind: kind,
      deleted: _bool(map['deleted'], '$where.deleted'),
      sealed: _bool(map['sealed'], '$where.sealed'),
      bytes: _int(
        map['bytes'],
        '$where.bytes',
        min: 2,
        max: ArchiveLimits.maxEntryBytes,
      ),
      sha256: sha,
      updatedAt: parseArchiveUtcTimestamp(
        map['updatedAt'],
        '$where.updatedAt',
      ),
    );
  }
}

/// The versioned, bounded table of contents of a portable notes archive.
///
/// Version policy: [version] is the major format. A reader refuses any other
/// major, and any name in `requires` it does not implement. Additive, optional
/// data goes under the open `ext` object, which readers ignore; every other
/// object is closed, so unknown fields (including misplaced secrets) are
/// refused rather than carried along.
class ArchiveManifest {
  ArchiveManifest({
    required String createdAt,
    required List<ArchiveEntry> entries,
    this.vault,
  })  : createdAt = parseArchiveUtcTimestamp(createdAt, 'createdAt'),
        entries = List.unmodifiable(entries);

  static const format = 'atomic-notes-archive';
  static const version = 1;

  /// Mandatory features this reader implements. None exist in version 1.
  static const supportedRequirements = <String>{};

  final String createdAt;
  final List<ArchiveEntry> entries;
  final ArchiveVault? vault;

  static final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );
  static final _sha256 = RegExp(r'^[0-9a-f]{64}$');

  /// Ids are kept exactly as the Server knows them. Paths differing only in
  /// case are refused as duplicates (see [parse]), so extraction onto a
  /// case-insensitive file system cannot merge two notes.
  static String entryPath(String id) => 'notes/$id.json';

  int get totalBytes => entries.fold(0, (sum, entry) => sum + entry.bytes);

  Map<String, Object?> toJson() => {
        'format': format,
        'version': version,
        'requires': const <String>[],
        'createdAt': createdAt,
        'vault': vault?.toJson(),
        'entries': [for (final entry in entries) entry.toJson()],
      };

  Uint8List encode() => Uint8List.fromList(utf8.encode(jsonEncode(toJson())));

  /// Parses and validates a manifest without reading any entry.
  static ArchiveManifest parse(List<int> bytes) {
    if (bytes.length > ArchiveLimits.maxManifestBytes) {
      throw const ArchiveFormatException(
        'too_large',
        'The archive manifest is too large',
      );
    }
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const ArchiveFormatException(
        'malformed',
        'The archive manifest is not valid JSON',
      );
    }
    if (json is! Map) {
      throw const ArchiveFormatException(
        'malformed',
        'The archive manifest is not an object',
      );
    }
    // Version first, so a newer archive is reported as unsupported rather
    // than as malformed.
    if (json['format'] != format) {
      throw const ArchiveFormatException(
        'malformed',
        'This is not an Atomic Notes archive',
      );
    }
    if (json['version'] != version) {
      throw const ArchiveFormatException(
        'unsupported_version',
        'This archive needs a newer version of Atomic Notes',
      );
    }
    final requires = json['requires'];
    if (requires is! List || requires.any((r) => r is! String)) {
      throw const ArchiveFormatException(
        'malformed',
        'The archive requirements are invalid',
      );
    }
    if (requires.any((r) => !supportedRequirements.contains(r))) {
      throw const ArchiveFormatException(
        'unsupported_version',
        'This archive needs a newer version of Atomic Notes',
      );
    }
    final map = _object(json, 'manifest', const {
      'format',
      'version',
      'requires',
      'createdAt',
      'vault',
      'entries',
      'ext',
    });
    final rawEntries = map['entries'];
    if (rawEntries is! List) {
      throw const ArchiveFormatException(
        'malformed',
        'The archive entries are invalid',
      );
    }
    if (rawEntries.length > ArchiveLimits.maxEntries) {
      throw const ArchiveFormatException(
        'limit_exceeded',
        'The archive holds too many notes',
      );
    }
    final entries = <ArchiveEntry>[];
    final ids = <String>{};
    var total = 0;
    for (var i = 0; i < rawEntries.length; i++) {
      final entry = ArchiveEntry.parse(rawEntries[i], i);
      if (!ids.add(entry.id.toLowerCase())) {
        throw ArchiveFormatException(
          'duplicate_id',
          'entries[$i] repeats a note id',
        );
      }
      total += entry.bytes;
      if (total > ArchiveLimits.maxTotalBytes) {
        throw const ArchiveFormatException(
          'limit_exceeded',
          'The archive content is too large',
        );
      }
      entries.add(entry);
    }
    final vault =
        map['vault'] == null ? null : ArchiveVault.parse(map['vault']);
    if (vault == null && entries.any((e) => e.sealed)) {
      throw const ArchiveFormatException(
        'malformed',
        'Sealed notes need the archive vault parameters',
      );
    }
    return ArchiveManifest(
      createdAt: parseArchiveUtcTimestamp(map['createdAt'], 'createdAt'),
      entries: entries,
      vault: vault,
    );
  }
}

/// A note read back from an archive. A sealed note has empty readable fields
/// and its vault [payload], matching how a sealed row is kept on the device.
class ArchivedNote {
  const ArchivedNote(this.note, this.payload);
  final PortableNote note;
  final String? payload;
  bool get sealed => payload != null;
}

/// The portable form of one note: content and identity only. Device sync
/// state (`dirty`, `serverVersion`, `syncedSig`, `remoteProtected`,
/// `writeRetry`) and account data are never written.
abstract final class ArchiveNoteCodec {
  /// Matches the Server's sealed payload bound.
  static const maxPayloadLength = 393216;

  static const _fields = {
    'id',
    'kind',
    'title',
    'body',
    'items',
    'pinned',
    'important',
    'deleted',
    'createdAt',
    'updatedAt',
    'encV',
    'payload',
  };

  /// The entry bytes and its manifest record. For a sealed device row, [note]
  /// carries its `payload` and empty readable fields.
  static (Uint8List, ArchiveEntry) encode(PortableNote note) {
    final bytes =
        Uint8List.fromList(utf8.encode(jsonEncode(note.toPortable())));
    if (bytes.length > ArchiveLimits.maxEntryBytes) {
      throw const ArchiveFormatException(
        'limit_exceeded',
        'A note is too large to archive',
      );
    }
    return (
      bytes,
      ArchiveEntry(
        id: note.id,
        kind: note.kind,
        deleted: note.deleted,
        sealed: note.isSealed,
        bytes: bytes.length,
        sha256: sha256Hex(bytes),
        updatedAt: note.updatedAt,
      ),
    );
  }

  /// Verifies [bytes] against [entry] before decoding, then checks that the
  /// note agrees with its manifest record.
  static ArchivedNote decode(List<int> bytes, ArchiveEntry entry) {
    if (bytes.length != entry.bytes) {
      throw ArchiveFormatException(
        'invalid_size',
        'Note ${entry.id} has the wrong size',
      );
    }
    if (sha256Hex(bytes) != entry.sha256) {
      throw ArchiveFormatException(
        'invalid_checksum',
        'Note ${entry.id} is damaged',
      );
    }
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw ArchiveFormatException('malformed', 'Note ${entry.id} is damaged');
    }
    final map = _object(json, 'note ${entry.id}', _fields);
    final rawItems = map['items'];
    if (rawItems is! List ||
        rawItems.any((item) =>
            item is! Map ||
            item.keys.any((k) => k != 't' && k != 'd') ||
            item['t'] is! String ||
            item['d'] is! bool)) {
      throw ArchiveFormatException(
        'malformed',
        'Note ${entry.id} has invalid items',
      );
    }
    final rawKind = map['kind'];
    if (rawKind != 'text' && rawKind != 'todo') {
      throw ArchiveFormatException(
        'malformed',
        'Note ${entry.id} has an invalid kind',
      );
    }
    final kind = rawKind == 'todo' ? NoteKind.todo : NoteKind.text;
    final id = _string(map['id'], 'id', max: 36);
    final title =
        _string(map['title'], 'title', max: ArchiveLimits.maxEntryBytes);
    final body = _string(map['body'], 'body', max: ArchiveLimits.maxEntryBytes);
    final items = [
      for (final item in rawItems.cast<Map<Object?, Object?>>())
        (text: item['t'] as String, done: item['d'] as bool),
    ];
    final pinned = _bool(map['pinned'], 'pinned');
    final important = _bool(map['important'], 'important');
    final deleted = _bool(map['deleted'], 'deleted');
    final createdAt = parseArchiveUtcTimestamp(map['createdAt'], 'createdAt');
    final updatedAt = parseArchiveUtcTimestamp(map['updatedAt'], 'updatedAt');

    String? payload;
    if (map.containsKey('payload') || map.containsKey('encV')) {
      payload = _string(map['payload'], 'payload', max: maxPayloadLength);
      if (map['encV'] != 1 ||
          payload.isEmpty ||
          title.isNotEmpty ||
          body.isNotEmpty ||
          items.isNotEmpty) {
        throw ArchiveFormatException(
          'malformed',
          'Note ${entry.id} has an invalid sealed payload',
        );
      }
    }
    if (kind != entry.kind ||
        id != entry.id ||
        deleted != entry.deleted ||
        (payload != null) != entry.sealed ||
        updatedAt != entry.updatedAt) {
      throw ArchiveFormatException(
        'malformed',
        'Note ${entry.id} does not match the archive',
      );
    }
    final note = PortableNote(
      id: id,
      kind: kind,
      title: title,
      body: body,
      items: items,
      pinned: pinned,
      important: important,
      deleted: deleted,
      createdAt: createdAt,
      updatedAt: updatedAt,
      payload: payload,
    );
    return ArchivedNote(note, payload);
  }

  static String sha256Hex(List<int> bytes) {
    final digest = const DartSha256().hashSync(bytes).bytes;
    return [for (final b in digest) b.toRadixString(16).padLeft(2, '0')].join();
  }
}

final _utcIso = RegExp(
  r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d{1,6}))?(Z|[+-]00:00)$',
);

/// Validates an ISO-8601 UTC instant and normalizes it to Web `ProfileNote`
/// format (`YYYY-MM-DDTHH:MM:SS.mmmZ` or `YYYY-MM-DDTHH:MM:SS.mmmuuuZ`) without
/// passing the microsecond digits through JS `Date`.
String parseArchiveUtcTimestamp(Object? value, String where) {
  final text = _string(value, where, max: 40);
  final match = _utcIso.firstMatch(text);
  if (match == null) {
    throw ArchiveFormatException('malformed', '$where is not a UTC time');
  }
  final base = match.group(1)!;
  final frac = (match.group(2) ?? '').padRight(6, '0');
  final millis = frac.substring(0, 3);
  final micros = frac.substring(3, 6);
  final millisIso = '$base.${millis}Z';
  final parsed = DateTime.tryParse(millisIso);
  if (parsed == null ||
      !parsed.isUtc ||
      parsed.toIso8601String() != millisIso) {
    throw ArchiveFormatException('malformed', '$where is not a valid UTC time');
  }
  return micros == '000' ? millisIso : '$base.$millis${micros}Z';
}

Map<String, Object?> _object(
  Object? value,
  String where,
  Set<String> allowed,
) {
  if (value is! Map) {
    throw ArchiveFormatException('malformed', '$where is not an object');
  }
  for (final key in value.keys) {
    if (key is! String || !allowed.contains(key)) {
      throw ArchiveFormatException(
        'unknown_field',
        '$where has an unknown field',
      );
    }
  }
  return value.cast<String, Object?>();
}

String _string(Object? value, String where, {required int max}) {
  if (value is! String || value.length > max) {
    throw ArchiveFormatException('malformed', '$where is invalid');
  }
  return value;
}

bool _bool(Object? value, String where) {
  if (value is! bool) {
    throw ArchiveFormatException('malformed', '$where is invalid');
  }
  return value;
}

int _int(Object? value, String where, {required int min, required int max}) {
  if (value is! int || value < min || value > max) {
    throw ArchiveFormatException('malformed', '$where is out of range');
  }
  return value;
}
