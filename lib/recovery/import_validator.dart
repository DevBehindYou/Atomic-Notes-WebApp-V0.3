import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

import '../database/note.dart' show NoteKind;
import 'archive_manifest.dart';
import 'export_writer.dart';

/// Read-only access to the notes already on this device. The validator has no
/// way to write: restore is a separate, explicit step.
abstract class LocalNotesView {
  PortableNote? byId(String id);
}

/// Why one archived note cannot be restored as it is. [message] names the
/// limit, never the note's content.
class ImportIssue {
  const ImportIssue(this.id, this.code, this.message);
  final String id;
  final String code;
  final String message;
}

/// What restoring this archive would do, before anything is written.
///
/// It holds counts, ids, and issue codes only: no titles, bodies, or images,
/// so showing it reveals no note content. A [locked] preview of an encrypted
/// archive holds nothing at all until the export password is given.
class ImportPreview {
  const ImportPreview._({
    required this.locked,
    required this.encrypted,
    this.createdAt,
    this.total = 0,
    this.live = 0,
    this.deleted = 0,
    this.sealed = 0,
    this.checklists = 0,
    this.images = 0,
    this.added = const [],
    this.unchanged = const [],
    this.conflicts = const [],
    this.issues = const [],
    this.digest,
    this.localPreimages = const {},
  });

  factory ImportPreview.locked() =>
      const ImportPreview._(locked: true, encrypted: true);

  final bool locked;
  final bool encrypted;
  final String? createdAt;
  final int total;
  final int live;
  final int deleted;

  /// Notes kept as vault payloads. Each one is also an issue
  /// (`sealed_unsupported`), so an archive holding any of them cannot be
  /// restored yet.
  final int sealed;
  final int checklists;
  final int images;

  /// Ids not on this device.
  final List<String> added;

  /// Ids whose content matches this device.
  final List<String> unchanged;

  /// Ids that exist here with different content (or, for sealed notes, whose
  /// content cannot be compared yet). Restore must ask; it never merges.
  final List<String> conflicts;
  final List<ImportIssue> issues;

  /// Identifies exactly the archive this preview describes: see
  /// [archiveDigest]. Null for a locked preview. Restore proceeds only for an
  /// archive with this same digest.
  final String? digest;

  /// Canonical portable SHA-256 digest of each local note seen when this
  /// preview was created (`null` means the note was absent). Contains hashes
  /// only — never titles, bodies, or images — and is empty for locked previews.
  final Map<String, String?> localPreimages;

  /// Restore may be offered only for a fully validated, unlocked archive.
  bool get canRestore => !locked && issues.isEmpty;
}

/// Result of inspecting a note's rich-document/task-lines/image content.
final class ArchiveNoteContentSummary {
  const ArchiveNoteContentSummary({
    required this.isReadOnly,
    required this.imageCount,
    required this.imageBytes,
    required this.tags,
  });

  final bool isReadOnly;
  final int imageCount;
  final int imageBytes;
  final List<String> tags;
}

/// Pure-Dart mirror of App `NoteDocument`, `NoteImageContent`, and
/// `NoteContentBudget` validation rules, keeping `lib/database/` untouched.
abstract final class ArchiveNoteContentValidator {
  static const taskLinesMarker = 'atomic-notes:task-lines:v1';
  static const richFormatMarker = 'atomic-notes:rich-document:v2';
  static const _richPrefix = 'atomic-notes:rich-document:';

  static const maxTagsPerNote = 3; // Insertion policy only; legacy accepts 12.
  static const maxTagCharacters = 15;
  static const maxImagesPerNote = 3; // Insertion policy only; cap is bytes.
  static const maxImageFileBytes = 60 * 1024;
  static const maxImageBytes = 180000;
  static const maxImageDimension = 4096;
  static const maxImagePixels = 4 * 1024 * 1024;
  static const maxTitleLength = 300;
  static const maxBodyLength = 262144;
  static const maxPayloadLength = 393216;
  static const maxWireBytes = 400000;

  static const _styleAll = 31; // bold|italic|underline|strike|heading
  static final _tagControlChars = RegExp(r'[\r\n\u0000-\u001f]');

  static bool hasRichContent(PortableNote note) =>
      note.kind == NoteKind.text &&
      note.items.length == 1 &&
      !note.items.single.done &&
      note.items.single.text.startsWith(_richPrefix);

  static bool isTaskLines(PortableNote note) =>
      note.kind == NoteKind.text &&
      note.items.length == 1 &&
      !note.items.single.done &&
      note.items.single.text == taskLinesMarker;

  static ArchiveNoteContentSummary inspectContent(PortableNote note) {
    if (!hasRichContent(note)) {
      return const ArchiveNoteContentSummary(
        isReadOnly: false,
        imageCount: 0,
        imageBytes: 0,
        tags: [],
      );
    }
    try {
      if (note.kind != NoteKind.text ||
          note.items.length != 1 ||
          note.items.single.done ||
          note.items.single.text != richFormatMarker ||
          note.body.length > maxBodyLength) {
        throw const FormatException('Unsupported rich format');
      }
      final raw = jsonDecode(note.body);
      if (raw is! Map ||
          raw['v'] != 2 ||
          raw['tags'] is! List ||
          raw['blocks'] is! List ||
          raw.keys.any((k) => k != 'v' && k != 'tags' && k != 'blocks')) {
        throw const FormatException('Invalid rich document');
      }
      final rawTags = raw['tags'] as List;
      if (rawTags.any((t) => t is! String)) {
        throw const FormatException('Invalid tags');
      }
      final tags = _checkedTags(rawTags.cast<String>());
      var imageCount = 0;
      var imageBytes = 0;
      for (final block in raw['blocks'] as List) {
        if (block is! Map ||
            block['text'] is! String ||
            block['checklist'] is! bool ||
            block['done'] is! bool ||
            block['styles'] is! List ||
            block.keys.any((k) =>
                k != 'text' &&
                k != 'checklist' &&
                k != 'done' &&
                k != 'styles' &&
                k != 'image')) {
          throw const FormatException('Invalid rich block');
        }
        final text = block['text'] as String;
        for (final style in block['styles'] as List) {
          if (style is! List ||
              style.length != 3 ||
              style.any((v) => v is! int)) {
            throw const FormatException('Invalid style run');
          }
          final start = style[0] as int;
          final end = style[1] as int;
          final flags = style[2] as int;
          if (start < 0 ||
              end <= start ||
              end > text.length ||
              flags <= 0 ||
              (flags & ~_styleAll) != 0) {
            throw const FormatException('Invalid style range');
          }
        }
        if (block.containsKey('image')) {
          if (block['image'] is! String ||
              text.isNotEmpty ||
              block['checklist'] == true ||
              block['done'] == true ||
              (block['styles'] as List).isNotEmpty) {
            throw const FormatException('Invalid image block');
          }
          final decoded = decodeJpeg(block['image'] as String);
          imageBytes += decoded.length;
          if (imageBytes > maxImageBytes) {
            throw const FormatException('Images too large');
          }
          imageCount++;
        } else if (block['checklist'] != true && block['done'] == true) {
          throw const FormatException('Invalid prose status');
        }
      }
      return ArchiveNoteContentSummary(
        isReadOnly: false,
        imageCount: imageCount,
        imageBytes: imageBytes,
        tags: List.unmodifiable(tags),
      );
    } on Object {
      return const ArchiveNoteContentSummary(
        isReadOnly: true,
        imageCount: 0,
        imageBytes: 0,
        tags: [],
      );
    }
  }

  /// Validates canonical base64, JPEG SOI/EOI markers, per-image byte cap
  /// (60 KiB), and SOF width/height/pixel bounds without decoding pixels.
  static Uint8List decodeJpeg(String value) {
    if (value.length > ((maxImageFileBytes + 2) ~/ 3) * 4) {
      throw const FormatException('This image exceeds the supported size');
    }
    final bytes = base64Decode(value);
    if (base64Encode(bytes) != value ||
        bytes.length > maxImageFileBytes ||
        bytes.length < 12 ||
        bytes[0] != 0xff ||
        bytes[1] != 0xd8 ||
        bytes[bytes.length - 2] != 0xff ||
        bytes.last != 0xd9) {
      throw const FormatException('Invalid JPEG image');
    }
    var offset = 2;
    while (offset < bytes.length - 2) {
      if (bytes[offset++] != 0xff) break;
      while (offset < bytes.length && bytes[offset] == 0xff) {
        offset++;
      }
      if (offset >= bytes.length) break;
      final marker = bytes[offset++];
      if (marker == 0xda || marker == 0xd9) break;
      if (marker == 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue;
      if (offset + 2 > bytes.length) break;
      final length = bytes[offset] * 256 + bytes[offset + 1];
      if (length < 2 || offset + length > bytes.length) break;
      if (const {
        0xc0,
        0xc1,
        0xc2,
        0xc3,
        0xc5,
        0xc6,
        0xc7,
        0xc9,
        0xca,
        0xcb,
        0xcd,
        0xce,
        0xcf,
      }.contains(marker)) {
        if (length < 8) break;
        final height = bytes[offset + 3] * 256 + bytes[offset + 4];
        final width = bytes[offset + 5] * 256 + bytes[offset + 6];
        if (width < 1 ||
            height < 1 ||
            width > maxImageDimension ||
            height > maxImageDimension ||
            width * height > maxImagePixels) {
          throw const FormatException('Image dimensions are too large');
        }
        return bytes;
      }
      offset += length;
    }
    throw const FormatException('Invalid JPEG dimensions');
  }

  /// Checks title, body, rich-document/image rules, and both plain and sealed
  /// sync wire projections (`<= 400,000` UTF-8 bytes), matching App C13 and
  /// Web `BrowserPush._checkContent`.
  static (String code, String message)? issueFor(
    PortableNote note, {
    ArchiveNoteContentSummary? summary,
  }) {
    if (note.title.length > maxTitleLength) {
      return ('title_too_long', 'Keep the title within 300 characters');
    }
    if (note.body.length > maxBodyLength) {
      return ('too_large', 'This note exceeds the sync size limit');
    }
    final content = summary ?? inspectContent(note);
    if (content.isReadOnly) {
      return ('unsupported_format', 'This note format cannot be restored');
    }
    if (content.imageBytes > maxImageBytes) {
      return ('too_large', 'Images must total 180 KB or less');
    }
    final clearContent = {
      'title': note.title,
      'body': note.body,
      'items': [
        for (final item in note.items) {'t': item.text, 'd': item.done},
      ],
    };
    final clearBytes = utf8.encode(jsonEncode(clearContent)).length;
    final payloadLength = 4 * ((clearBytes + 28 + 2) ~/ 3);
    if (payloadLength > maxPayloadLength) {
      return ('too_large', 'This note exceeds the encrypted sync size limit');
    }
    final items = [
      for (final item in note.items) {'text': item.text, 'done': item.done},
    ];
    final row = {
      'id': note.id,
      'kind': note.kind.name,
      'title': note.title,
      'body': note.body,
      'items': items,
      'pinned': note.pinned,
      'important': note.important,
      'deleted': note.deleted,
      'created_at': note.createdAt,
      'updated_at': note.updatedAt,
      'enc_v': 0,
      'payload': null,
      'base_version': 0,
    };
    final plainBytes = utf8.encode(jsonEncode({...row, 'encV': 0})).length;
    final sealedRow = {
      ...row,
      'title': '',
      'body': '',
      'items': const <Object>[],
      'enc_v': 1,
      'payload': 'a' * payloadLength,
      'encV': 1,
    };
    final sealedBytes = utf8.encode(jsonEncode(sealedRow)).length;
    if (plainBytes > maxWireBytes || sealedBytes > maxWireBytes) {
      return ('too_large', 'This note exceeds the sync size limit');
    }
    return null;
  }

  static List<String> _checkedTags(List<String> input) {
    final result = <String>[];
    for (final raw in input) {
      final tag = raw.trim();
      if (tag.isEmpty) continue;
      // Preserve legacy tags up to 40 UTF-16 units, plus up to 15 approximate
      // extended grapheme clusters (covers emoji/ZWJ sequences without adding
      // package:characters to pubspec.yaml).
      if ((tag.length > 40 && _approxGraphemeCount(tag) > maxTagCharacters) ||
          _tagControlChars.hasMatch(tag)) {
        throw const FormatException(
          'Tags must be single lines of 40 characters or less',
        );
      }
      if (!result.any((v) => v.toLowerCase() == tag.toLowerCase())) {
        result.add(tag);
      }
    }
    if (result.length > 12) throw const FormatException('Use up to 12 tags');
    return result;
  }

  static int _approxGraphemeCount(String value) {
    final runes = value.runes.toList(growable: false);
    if (runes.isEmpty) return 0;
    var count = 0;
    var i = 0;
    while (i < runes.length) {
      count++;
      var r = runes[i++];
      final isRegional = _isRegionalIndicator(r);
      if (isRegional && i < runes.length && _isRegionalIndicator(runes[i])) {
        i++;
      }
      while (i < runes.length) {
        final next = runes[i];
        if (next == 0x200d) {
          i++;
          if (i < runes.length) {
            r = runes[i++];
            continue;
          }
          break;
        }
        if (_isCombiningOrModifier(next)) {
          i++;
          continue;
        }
        break;
      }
    }
    return count;
  }

  static bool _isRegionalIndicator(int r) => r >= 0x1f1e6 && r <= 0x1f1ff;

  static bool _isCombiningOrModifier(int r) =>
      r == 0xfe0e ||
      r == 0xfe0f ||
      r == 0x20e3 ||
      (r >= 0x1f3fb && r <= 0x1f3ff) ||
      (r >= 0x0300 && r <= 0x036f) ||
      (r >= 0x1ab0 && r <= 0x1aff) ||
      (r >= 0x1dc0 && r <= 0x1dff) ||
      (r >= 0x20d0 && r <= 0x20ff) ||
      (r >= 0xfe20 && r <= 0xfe2f);
}

/// Inspects an archive without writing anything.
///
/// Every frame is authenticated (encrypted archives) and every entry's size
/// and checksum verified before its note is decoded. One entry is held in
/// memory at a time.
abstract final class ImportValidator {
  /// Throws [ArchiveFormatException] for a damaged, truncated, unsupported, or
  /// wrongly-keyed archive. [unlock] supplies the export key for an encrypted
  /// archive; without it the result is [ImportPreview.locked].
  static Future<ImportPreview> inspect(
    ArchiveByteSource source, {
    required LocalNotesView local,
    Future<ArchiveKey> Function(ArchiveHeader header)? unlock,
  }) async {
    final reader = ArchiveReader(source);
    final header = await reader.readHeader();
    if (header.encrypted) {
      if (unlock == null) return ImportPreview.locked();
      reader.useKey(await unlock(header));
    }
    final manifest = await reader.readManifest();
    var live = 0, deleted = 0, sealed = 0, checklists = 0, images = 0;
    final added = <String>[];
    final unchanged = <String>[];
    final conflicts = <String>[];
    final issues = <ImportIssue>[];
    final localPreimages = <String, String?>{};
    for (final entry in manifest.entries) {
      final archived = await reader.readEntry(entry);
      final note = archived.note;
      entry.deleted ? deleted++ : live++;
      final existing = local.byId(note.id);
      if (archived.sealed) {
        sealed++;
        // A vault payload is sealed under a key derived from the recovery
        // phrase and a salt bound to the source account's user id. The export
        // password protects the archive, not that inner key, so sealed rows
        // are never offered for restore until verified source context and
        // rekeying exist.
        issues.add(
          ImportIssue(
            note.id,
            'sealed_unsupported',
            'Encrypted vault notes cannot be restored from an archive yet',
          ),
        );
        existing == null ? added.add(note.id) : conflicts.add(note.id);
        localPreimages[note.id] =
            existing == null ? null : _portablePreimageDigest(existing);
        continue;
      }
      if (note.kind == NoteKind.todo) checklists++;
      final summary = ArchiveNoteContentValidator.inspectContent(note);
      images += summary.imageCount;
      final issue =
          ArchiveNoteContentValidator.issueFor(note, summary: summary);
      if (issue != null) {
        issues.add(ImportIssue(note.id, issue.$1, issue.$2));
      }
      if (existing == null) {
        added.add(note.id);
        localPreimages[note.id] = null;
      } else if (existing.contentSig == note.contentSig) {
        unchanged.add(note.id);
      } else {
        conflicts.add(note.id);
        localPreimages[note.id] = _portablePreimageDigest(existing);
      }
    }
    await reader.readTrailer(manifest);
    final digest = archiveDigest(reader);
    return ImportPreview._(
      locked: false,
      encrypted: header.encrypted,
      createdAt: manifest.createdAt,
      total: manifest.entries.length,
      live: live,
      deleted: deleted,
      sealed: sealed,
      checklists: checklists,
      images: images,
      added: List.unmodifiable(added),
      unchanged: List.unmodifiable(unchanged),
      conflicts: List.unmodifiable(conflicts),
      issues: List.unmodifiable(issues),
      digest: digest,
      localPreimages: Map<String, String?>.unmodifiable(localPreimages),
    );
  }
}

Object? _canonicalPortable(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return {for (final k in keys) k: _canonicalPortable(value[k])};
  }
  if (value is List) {
    return [for (final item in value) _canonicalPortable(item)];
  }
  return value;
}

String _portablePreimageDigest(PortableNote note) {
  final bytes = utf8.encode(jsonEncode(_canonicalPortable(note.toPortable())));
  final digest = const DartSha256().hashSync(bytes).bytes;
  return [for (final b in digest) b.toRadixString(16).padLeft(2, '0')].join();
}

/// Hex SHA-256 over an archive's header digest and its manifest frame exactly
/// as stored, once [ArchiveReader.readManifest] has run.
String archiveDigest(ArchiveReader reader) {
  final header = reader.headerDigest;
  final manifest = reader.manifestBytes;
  if (header == null || manifest == null) {
    throw StateError('Read the header and manifest first');
  }
  final digest = const DartSha256().hashSync([...header, ...manifest]).bytes;
  return [for (final b in digest) b.toRadixString(16).padLeft(2, '0')].join();
}
