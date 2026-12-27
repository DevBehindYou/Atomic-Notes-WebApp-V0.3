import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import '../database/note.dart' show NoteKind;
import 'local_notes_store.dart';

/// Reserved markers stored in `items[0].text` (`done == false`) on `NoteKind.text`
/// rows, matching Atomic Notes App `35b32609` `lib/database/note_document.dart`.
const String kLocalTaskLinesMarker = 'atomic-notes:task-lines:v1';
const String kLocalRichFormatMarker = 'atomic-notes:rich-document:v2';
const String _kRichPrefix = 'atomic-notes:rich-document:';

/// Document limits matching App `35b32609` `docs/NOTE_LIMITS.md`, C07, and C08.
const int kLocalMaxWords = 3000;
const int kLocalMaxTagsPerNote = 3;
const int kLocalMaxLegacyTagsPerNote = 12;
const int kLocalMaxTagCharacters = 15;
const int kLocalMaxLegacyTagUnits = 40;
const int kLocalMaxImagesPerNote = 3;
const int kLocalMaxNewImageBytes = 60000;
const int kLocalMaxLegacyImageBytes = 60 * 1024;
const int kLocalMaxAggregateImageBytes = 180000;
const int kLocalMaxImageDimension = 4096;
const int kLocalMaxImagePixels = 4 * 1024 * 1024;
const int kLocalMaxRichPayloadLength = 393216;
const int kLocalMaxWireBytes = 400000;
const int kLocalMaxLegacyChecklistItems = 100;
const int kLocalMaxLegacyItemLength = 2000;

const String kLocalImageLimitMessage =
    'Use up to 3 images per note. Remove an image first.';
const String kLocalTitleLimitMessage = 'Keep the title within 300 characters';
const String kLocalTagCountMessage = 'Use up to 3 tags per note';
const String kLocalTagLengthMessage = 'Tags must be 15 characters or less';
const String kLocalImageBytesMessage = 'Images must total 180 KB or less';
const String kLocalSyncSizeMessage = 'This note exceeds the sync size limit';
const String kLocalEncryptedSizeMessage =
    'This note exceeds the encrypted sync size limit';
const String kLocalUnsupportedFormatMessage =
    'This note format cannot be edited';

final RegExp _kTagControlChars = RegExp(r'[\r\n\u0000-\u001f]');
final RegExp _kEscapableTaskPrefix = RegExp(r'^\\*(?:- \[[ x]\] |  )');

/// Composable inline attributes using Dart/Flutter UTF-16 code-unit offsets.
abstract final class LocalNoteTextStyle {
  static const int bold = 1;
  static const int italic = 2;
  static const int underline = 4;
  static const int strike = 8;
  static const int heading = 16;
  static const int all = 31;
}

/// Immutable inline formatting span over UTF-16 offsets `[start, end)`.
final class LocalStyleRun {
  const LocalStyleRun(this.start, this.end, this.flags);

  final int start;
  final int end;
  final int flags;

  List<int> toJson() => <int>[start, end, flags];

  factory LocalStyleRun.fromJson(Object? value) {
    if (value is! List || value.length != 3 || value.any((v) => v is! int)) {
      throw const FormatException('Invalid note formatting');
    }
    return LocalStyleRun(value[0] as int, value[1] as int, value[2] as int);
  }

  bool validFor(String text) =>
      start >= 0 &&
      end > start &&
      end <= text.length &&
      flags > 0 &&
      (flags & ~LocalNoteTextStyle.all) == 0;

  @override
  bool operator ==(Object other) =>
      other is LocalStyleRun &&
      start == other.start &&
      end == other.end &&
      flags == other.flags;

  @override
  int get hashCode => Object.hash(start, end, flags);
}

/// Pure-Dart extended grapheme cluster counter fallback (mirrors
/// `ArchiveNoteContentValidator._approxGraphemeCount`). Flutter UI callers pass
/// `(s) => s.characters.length` for full `package:characters` parity.
int defaultCountLocalGraphemes(String value) {
  final runes = value.runes.toList(growable: false);
  if (runes.isEmpty) return 0;
  var count = 0;
  var i = 0;
  while (i < runes.length) {
    count++;
    var r = runes[i++];
    if (_isRegionalIndicator(r) &&
        i < runes.length &&
        _isRegionalIndicator(runes[i])) {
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

bool _isRegionalIndicator(int r) => r >= 0x1f1e6 && r <= 0x1f1ff;

bool _isCombiningOrModifier(int r) =>
    r == 0xfe0e ||
    r == 0xfe0f ||
    r == 0x20e3 ||
    (r >= 0x1f3fb && r <= 0x1f3ff) ||
    (r >= 0x0300 && r <= 0x036f) ||
    (r >= 0x1ab0 && r <= 0x1aff) ||
    (r >= 0x1dc0 && r <= 0x1dff) ||
    (r >= 0x20d0 && r <= 0x20ff) ||
    (r >= 0xfe20 && r <= 0xfe2f);

/// Strips a single leading `#` and trims surrounding whitespace.
String normalizeTagInput(String raw) {
  final trimmed = raw.trim();
  if (trimmed.startsWith('#')) {
    return trimmed.substring(1).trim();
  }
  return trimmed;
}

/// Validates and decodes embedded JPEG base64 without decoding pixel buffers.
///
/// Legacy reader defaults to `kLocalMaxLegacyImageBytes` (60 KiB). New
/// insertions pass `kLocalMaxNewImageBytes` (60,000 raw bytes).
abstract final class LocalNoteImageContent {
  static Uint8List decode(
    String value, {
    int maxBytes = kLocalMaxLegacyImageBytes,
  }) {
    if (value.isEmpty || value.length > ((maxBytes + 2) ~/ 3) * 4) {
      throw const FormatException('This image exceeds the supported size');
    }
    final bytes = base64Decode(value);
    if (base64Encode(bytes) != value ||
        bytes.length > maxBytes ||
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
      if (const <int>{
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
            width > kLocalMaxImageDimension ||
            height > kLocalMaxImageDimension ||
            width * height > kLocalMaxImagePixels) {
          throw const FormatException('Image dimensions are too large');
        }
        return bytes;
      }
      offset += length;
    }
    throw const FormatException('Invalid JPEG dimensions');
  }
}

/// One visible row in a [LocalNoteDocument].
final class LocalNoteLine {
  const LocalNoteLine.text(
    this.text, {
    this.styles = const <LocalStyleRun>[],
  })  : isChecklist = false,
        done = false,
        imageBase64 = null;

  const LocalNoteLine.checklist(
    this.text, {
    this.done = false,
    this.styles = const <LocalStyleRun>[],
  })  : isChecklist = true,
        imageBase64 = null;

  const LocalNoteLine.image(String base64)
      : text = '',
        isChecklist = false,
        done = false,
        styles = const <LocalStyleRun>[],
        imageBase64 = base64;

  final String text;
  final bool isChecklist;
  final bool done;
  final List<LocalStyleRun> styles;
  final String? imageBase64;

  bool get isImage => imageBase64 != null;

  LocalNoteLine withText(String value) {
    if (isImage) throw StateError('not_text');
    final clamped = styles
        .where((r) => r.start < value.length)
        .map(
          (r) => LocalStyleRun(
            r.start,
            r.end.clamp(r.start, value.length),
            r.flags,
          ),
        )
        .toList();
    return isChecklist
        ? LocalNoteLine.checklist(
            value,
            done: done,
            styles: List<LocalStyleRun>.unmodifiable(clamped),
          )
        : LocalNoteLine.text(
            value,
            styles: List<LocalStyleRun>.unmodifiable(clamped),
          );
  }

  LocalNoteLine withDone(bool value) {
    if (!isChecklist) throw StateError('not_checklist');
    return LocalNoteLine.checklist(text, done: value, styles: styles);
  }

  LocalNoteLine withStyles(List<LocalStyleRun> value) {
    if (isImage || value.any((r) => !r.validFor(text))) {
      throw const FormatException('Invalid note formatting');
    }
    return isChecklist
        ? LocalNoteLine.checklist(
            text,
            done: done,
            styles: List<LocalStyleRun>.unmodifiable(value),
          )
        : LocalNoteLine.text(
            text,
            styles: List<LocalStyleRun>.unmodifiable(value),
          );
  }

  LocalNoteLine withChecklist(bool value, {bool? done}) {
    if (isImage) throw StateError('not_text');
    return value
        ? LocalNoteLine.checklist(text, done: done ?? false, styles: styles)
        : LocalNoteLine.text(text, styles: styles);
  }
}

/// Exact port of App `35b32609` `lib/database/note_word_limit.dart`.
final class LocalNoteWordLimit {
  const LocalNoteWordLimit({required this.originalWords})
      : assert(originalWords >= 0);

  static const int maxWords = kLocalMaxWords;
  final int originalWords;

  int get ceiling => originalWords > maxWords ? originalWords : maxWords;

  String get label =>
      ceiling > maxWords ? '$ceiling LEGACY MAX' : '$maxWords MAX';

  String? errorFor(int words) {
    if (words <= ceiling) return null;
    return ceiling > maxWords
        ? 'This existing note can keep up to $ceiling words. Shorten it before saving; your draft is still here.'
        : 'Use up to $maxWords words per note. Your draft is still here.';
  }

  static int count({
    required String title,
    required Iterable<LocalNoteLine> lines,
  }) {
    var words = 0;
    var gapWords = 0;
    String? pending;
    for (final text in _visibleText(title, lines)) {
      if (text.trim().isEmpty) {
        if (pending != null) gapWords += _words(text);
        continue;
      }
      if (pending != null) words += _words(pending) + gapWords;
      pending = pending == null ? text.trimLeft() : text;
      gapWords = 0;
    }
    return words + _words(pending?.trimRight() ?? '');
  }

  static int _words(String text) {
    var words = 0;
    var inWord = false;
    for (var i = 0; i < text.length; i++) {
      final space = _isSpace(text.codeUnitAt(i));
      if (!space && !inWord) words++;
      inWord = !space;
    }
    return words;
  }

  static bool _isSpace(int c) =>
      c == 0x20 ||
      (c >= 0x09 && c <= 0x0d) ||
      c == 0xa0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200a) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202f ||
      c == 0x205f ||
      c == 0x3000 ||
      c == 0xfeff;

  static Iterable<String> _visibleText(
    String title,
    Iterable<LocalNoteLine> lines,
  ) sync* {
    yield title;
    for (final line in lines) {
      if (!line.isImage) yield line.text;
    }
  }
}

/// Specific bound category reported when a save is refused.
enum LocalLimitKind {
  title,
  words,
  body,
  images,
  encryptedPayload,
  wireSize,
  unsupportedFormat,
  invalidDraft,
}

/// Typed save-time validation failure containing a safe user-facing message.
final class LocalLimitViolation {
  const LocalLimitViolation(this.kind, this.message);

  final LocalLimitKind kind;
  final String message;

  @override
  String toString() => 'LocalLimitViolation(${kind.name})';
}

/// Editable document projection over the existing `kind/body/items` schema.
///
/// Matches Atomic Notes App `35b32609` `NoteDocument` byte-for-byte for plain
/// text, legacy to-dos, `atomic-notes:task-lines:v1`, and
/// `atomic-notes:rich-document:v2`.
final class LocalNoteDocument {
  LocalNoteDocument._(
    this._sourceKind,
    this._sourceBody,
    this._sourceItems,
    this._lines, {
    List<String> tags = const <String>[],
    this.isReadOnly = false,
    this.isProtected = false,
    this.isMalformed = false,
    bool rich = false,
    int Function(String)? graphemeCounter,
  })  : _initial = List<LocalNoteLine>.of(_lines),
        _tags = List<String>.of(tags),
        _initialTags = List<String>.of(tags),
        _wasRich = rich,
        _graphemeCounter = graphemeCounter ?? defaultCountLocalGraphemes;

  final NoteKind _sourceKind;
  final String _sourceBody;
  final List<LocalTodoItem> _sourceItems;
  final List<LocalNoteLine> _lines;
  final List<LocalNoteLine> _initial;
  final List<String> _tags;
  final List<String> _initialTags;
  final bool _wasRich;
  final bool isReadOnly;
  final bool isProtected;
  final bool isMalformed;
  final int Function(String) _graphemeCounter;

  static bool hasRichContent({
    required NoteKind kind,
    required List<LocalTodoItem> items,
  }) =>
      kind == NoteKind.text &&
      items.length == 1 &&
      !items.single.done &&
      items.single.text.startsWith(_kRichPrefix);

  static bool isTaskLines({
    required NoteKind kind,
    required List<LocalTodoItem> items,
  }) =>
      kind == NoteKind.text &&
      items.length == 1 &&
      !items.single.done &&
      items.single.text == kLocalTaskLinesMarker;

  factory LocalNoteDocument.empty({
    NoteKind initialKind = NoteKind.text,
    int Function(String)? graphemeCounter,
  }) {
    final initialLines = initialKind == NoteKind.todo
        ? const <LocalNoteLine>[]
        : const <LocalNoteLine>[LocalNoteLine.text('')];
    return LocalNoteDocument._(
      initialKind,
      '',
      const <LocalTodoItem>[],
      List<LocalNoteLine>.of(initialLines),
      graphemeCounter: graphemeCounter,
    );
  }

  factory LocalNoteDocument.fromRecord(
    LocalNoteRecord record, {
    int Function(String)? graphemeCounter,
  }) =>
      LocalNoteDocument.fromFields(
        kind: record.kind,
        body: record.body,
        items: record.items,
        locked: record.locked,
        graphemeCounter: graphemeCounter,
      );

  factory LocalNoteDocument.fromDraft(
    LocalNoteDraft draft, {
    int Function(String)? graphemeCounter,
  }) =>
      LocalNoteDocument.fromFields(
        kind: draft.kind,
        body: draft.body,
        items: draft.items,
        locked: false,
        graphemeCounter: graphemeCounter,
      );

  factory LocalNoteDocument.fromFields({
    required NoteKind kind,
    required String body,
    required List<LocalTodoItem> items,
    bool locked = false,
    int Function(String)? graphemeCounter,
  }) {
    final counter = graphemeCounter ?? defaultCountLocalGraphemes;
    if (locked) {
      return LocalNoteDocument._(
        kind,
        '',
        const <LocalTodoItem>[],
        const <LocalNoteLine>[],
        isReadOnly: true,
        isProtected: true,
        graphemeCounter: counter,
      );
    }

    if (hasRichContent(kind: kind, items: items)) {
      try {
        if (items.single.text != kLocalRichFormatMarker ||
            body.length > kLocalMaxBodyLength) {
          throw const FormatException('Unsupported rich format');
        }
        final raw = jsonDecode(body);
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
        final tags = _checkedTags(rawTags.cast<String>(), counter);
        final lines = <LocalNoteLine>[];
        var bytes = 0;
        for (final block in raw['blocks'] as List) {
          if (block is! Map ||
              block['text'] is! String ||
              block['checklist'] is! bool ||
              block['done'] is! bool ||
              block['styles'] is! List ||
              block.keys.any(
                (k) =>
                    k != 'text' &&
                    k != 'checklist' &&
                    k != 'done' &&
                    k != 'styles' &&
                    k != 'image',
              )) {
            throw const FormatException('Invalid rich block');
          }
          final text = block['text'] as String;
          final styles = (block['styles'] as List)
              .map(LocalStyleRun.fromJson)
              .toList(growable: false);
          if (styles.any((r) => !r.validFor(text))) {
            throw const FormatException('Invalid style range');
          }
          if (block.containsKey('image')) {
            if (block['image'] is! String ||
                text.isNotEmpty ||
                block['checklist'] == true ||
                block['done'] == true ||
                styles.isNotEmpty) {
              throw const FormatException('Invalid image block');
            }
            bytes += LocalNoteImageContent.decode(
              block['image'] as String,
              maxBytes: kLocalMaxLegacyImageBytes,
            ).length;
            if (bytes > kLocalMaxAggregateImageBytes) {
              throw const FormatException('Images too large');
            }
            lines.add(LocalNoteLine.image(block['image'] as String));
          } else if (block['checklist'] == true) {
            lines.add(
              LocalNoteLine.checklist(
                text,
                done: block['done'] as bool,
                styles: List<LocalStyleRun>.unmodifiable(styles),
              ),
            );
          } else {
            if (block['done'] == true) {
              throw const FormatException('Invalid prose status');
            }
            lines.add(
              LocalNoteLine.text(
                text,
                styles: List<LocalStyleRun>.unmodifiable(styles),
              ),
            );
          }
        }
        return LocalNoteDocument._(
          NoteKind.text,
          body,
          List<LocalTodoItem>.of(items),
          lines,
          tags: tags,
          rich: true,
          graphemeCounter: counter,
        );
      } on Object {
        return LocalNoteDocument._(
          kind,
          body,
          List<LocalTodoItem>.of(items),
          const <LocalNoteLine>[LocalNoteLine.text('Unsupported note format')],
          isReadOnly: true,
          isMalformed: true,
          graphemeCounter: counter,
        );
      }
    }

    if (kind == NoteKind.todo) {
      return LocalNoteDocument._(
        NoteKind.todo,
        body,
        List<LocalTodoItem>.of(items),
        <LocalNoteLine>[
          if (body.isNotEmpty) LocalNoteLine.text(body),
          for (final item in items)
            LocalNoteLine.checklist(item.text, done: item.done),
        ],
        graphemeCounter: counter,
      );
    }

    if (isTaskLines(kind: kind, items: items)) {
      return LocalNoteDocument._(
        NoteKind.text,
        body,
        List<LocalTodoItem>.of(items),
        _decodeTaskLines(body),
        graphemeCounter: counter,
      );
    }

    return LocalNoteDocument._(
      NoteKind.text,
      body,
      List<LocalTodoItem>.of(items),
      <LocalNoteLine>[
        LocalNoteLine.text(body),
        for (final item in items)
          LocalNoteLine.checklist(item.text, done: item.done),
      ],
      graphemeCounter: counter,
    );
  }

  /// Returns true when the record holds malformed/unknown rich content that
  /// must remain protected/read-only (never downgraded to editable JSON).
  static bool isMalformedRichRecord({
    required bool locked,
    required NoteKind kind,
    required String body,
    required List<LocalTodoItem> items,
  }) {
    if (locked) return false;
    if (!hasRichContent(kind: kind, items: items)) return false;
    return LocalNoteDocument.fromFields(
      kind: kind,
      body: body,
      items: items,
      locked: false,
    ).isMalformed;
  }

  /// Returns true when [draft] is a validated conversion from a legacy
  /// `NoteKind.todo` row into a `NoteKind.text` encoded row (`task-lines:v1` or
  /// `rich-document:v2`). All other kind changes fail closed.
  static bool isValidTodoToTextConversion({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) {
    if (expected.locked || expected.unsupported) return false;
    if (expected.kind != NoteKind.todo || draft.kind != NoteKind.text) {
      return false;
    }
    if (draft.items.length != 1 || draft.items.single.done) return false;
    final marker = draft.items.single.text;
    if (marker != kLocalTaskLinesMarker && marker != kLocalRichFormatMarker) {
      return false;
    }
    final decoded = LocalNoteDocument.fromDraft(draft);
    return !decoded.isReadOnly && !decoded.isMalformed;
  }

  List<LocalNoteLine> get lines => UnmodifiableListView<LocalNoteLine>(_lines);
  List<String> get tags => UnmodifiableListView<String>(_tags);

  String get plainText =>
      _lines.map((line) => line.isImage ? '[Image]' : line.text).join('\n');

  int get imageCount => _lines.where((line) => line.isImage).length;

  int get imageBytes => _lines.where((line) => line.isImage).fold<int>(
      0, (sum, line) => sum + base64Decode(line.imageBase64!).length);

  bool get hasChecklist => _lines.any((line) => line.isChecklist);
  bool get hasProse => _lines.any((line) => !line.isChecklist && !line.isImage);
  bool get isMixed =>
      _lines.any((line) => line.isChecklist) &&
      _lines.any((line) => !line.isChecklist);
  bool get wasRich => _wasRich;
  NoteKind get sourceKind => _sourceKind;

  bool get hasChanges =>
      !_same(_tags, _initialTags) ||
      _lines.length != _initial.length ||
      List<int>.generate(_lines.length, (i) => i).any(
        (i) =>
            _lines[i].text != _initial[i].text ||
            _lines[i].isChecklist != _initial[i].isChecklist ||
            _lines[i].done != _initial[i].done ||
            _lines[i].imageBase64 != _initial[i].imageBase64 ||
            !_same(_lines[i].styles, _initial[i].styles),
      );

  static bool _same<T>(List<T> a, List<T> b) =>
      a.length == b.length &&
      List<int>.generate(a.length, (i) => i).every((i) => a[i] == b[i]);

  void _assertEditable() {
    if (isReadOnly) {
      throw StateError('Unsupported note format is read-only');
    }
  }

  static List<String> _checkedTags(
    List<String> input,
    int Function(String) graphemeCounter,
  ) {
    final result = <String>[];
    for (final raw in input) {
      final tag = raw.trim();
      if (tag.isEmpty) continue;
      if ((tag.length > kLocalMaxLegacyTagUnits &&
              graphemeCounter(tag) > kLocalMaxTagCharacters) ||
          _kTagControlChars.hasMatch(tag)) {
        throw const FormatException(
          'Tags must be single lines of 40 characters or less',
        );
      }
      if (!result.any((v) => v.toLowerCase() == tag.toLowerCase())) {
        result.add(tag);
      }
    }
    if (result.length > kLocalMaxLegacyTagsPerNote) {
      throw const FormatException('Use up to 12 tags');
    }
    return result;
  }

  /// Replaces tags atomically. Rejects invalid additions without changing
  /// existing tags; removing legacy tags is always permitted.
  void setTags(List<String> value) {
    _assertEditable();
    final checked = _checkedTags(value, _graphemeCounter);
    final additions = checked.where((tag) => !_tags.contains(tag)).toList();
    if (additions.isNotEmpty && checked.length > kLocalMaxTagsPerNote) {
      throw const FormatException(kLocalTagCountMessage);
    }
    if (additions
        .any((tag) => _graphemeCounter(tag) > kLocalMaxTagCharacters)) {
      throw const FormatException(kLocalTagLengthMessage);
    }
    _tags
      ..clear()
      ..addAll(checked);
  }

  /// Adds one tag after stripping a single leading `#` and checking limits.
  /// Throws [FormatException] with an exact message on invalid input without
  /// modifying existing tags.
  void addTag(String rawInput) {
    _assertEditable();
    final tag = normalizeTagInput(rawInput);
    if (tag.isEmpty) {
      throw const FormatException('Enter a tag name');
    }
    if (_kTagControlChars.hasMatch(tag)) {
      throw const FormatException('Tags must be a single line');
    }
    if (_tags.any((existing) => existing.toLowerCase() == tag.toLowerCase())) {
      throw const FormatException('That tag is already on this note');
    }
    if (_graphemeCounter(tag) > kLocalMaxTagCharacters) {
      throw const FormatException(kLocalTagLengthMessage);
    }
    if (_tags.length >= kLocalMaxTagsPerNote) {
      throw const FormatException(kLocalTagCountMessage);
    }
    _tags.add(tag);
  }

  void removeTag(String tag) {
    _assertEditable();
    _tags
        .removeWhere((existing) => existing.toLowerCase() == tag.toLowerCase());
  }

  void replaceStyles(int index, List<LocalStyleRun> value) {
    _assertEditable();
    _lines[index] = _lines[index].withStyles(value);
  }

  void replaceText(int index, String text) {
    _assertEditable();
    final line = _lines[index];
    if (line.text == text) return;
    _lines[index] = line.withText(text);
  }

  void setDone(int index, bool done) {
    _assertEditable();
    final line = _lines[index];
    if (!line.isChecklist) throw StateError('not_checklist');
    if (line.done == done) return;
    _lines[index] = line.withDone(done);
  }

  /// Switches a single text or checklist line between prose and checklist
  /// while preserving its text, compatible styles, order, and other lines.
  void toggleLineChecklist(int index) {
    _assertEditable();
    final line = _lines[index];
    if (line.isImage) return;
    _lines[index] = line.withChecklist(!line.isChecklist, done: false);
  }

  /// Inserts a new image line validated under the **new-image** limits:
  /// at most 3 images per note, 60,000 raw JPEG bytes each, 180,000 aggregate.
  int insertImageAfter(int index, String base64) {
    _assertEditable();
    if (imageCount >= kLocalMaxImagesPerNote) {
      throw const FormatException(kLocalImageLimitMessage);
    }
    final bytes = LocalNoteImageContent.decode(
      base64,
      maxBytes: kLocalMaxNewImageBytes,
    );
    if (imageBytes + bytes.length > kLocalMaxAggregateImageBytes) {
      throw const FormatException(kLocalImageBytesMessage);
    }
    return _insertAfter(index, LocalNoteLine.image(base64), null);
  }

  int insertChecklistAfter(int index, {int? caretOffset}) =>
      _insertAfter(index, const LocalNoteLine.checklist(''), caretOffset);

  int insertTextAfter(int index, {int? caretOffset}) =>
      _insertAfter(index, const LocalNoteLine.text(''), caretOffset);

  /// Splits line [index] at UTF-16 [caretOffset], shifting style spans cleanly
  /// into the new block immediately following it.
  int splitLineAt(int index, int caretOffset) {
    _assertEditable();
    final line = _lines[index];
    if (line.isImage) throw StateError('not_text');
    final caret = caretOffset.clamp(0, line.text.length);
    final beforeText = line.text.substring(0, caret);
    final afterText = line.text.substring(caret);
    final beforeStyles = <LocalStyleRun>[];
    final afterStyles = <LocalStyleRun>[];
    for (final run in line.styles) {
      if (run.start < caret) {
        beforeStyles.add(
          LocalStyleRun(run.start, run.end.clamp(run.start, caret), run.flags),
        );
      }
      if (run.end > caret) {
        final s = (run.start - caret).clamp(0, afterText.length);
        final e = (run.end - caret).clamp(s, afterText.length);
        if (e > s) {
          afterStyles.add(LocalStyleRun(s, e, run.flags));
        }
      }
    }
    _lines[index] = line.isChecklist
        ? LocalNoteLine.checklist(
            beforeText,
            done: line.done,
            styles: List<LocalStyleRun>.unmodifiable(beforeStyles),
          )
        : LocalNoteLine.text(
            beforeText,
            styles: List<LocalStyleRun>.unmodifiable(beforeStyles),
          );
    final nextLine = line.isChecklist
        ? LocalNoteLine.checklist(
            afterText,
            done: false,
            styles: List<LocalStyleRun>.unmodifiable(afterStyles),
          )
        : LocalNoteLine.text(
            afterText,
            styles: List<LocalStyleRun>.unmodifiable(afterStyles),
          );
    _lines.insert(index + 1, nextLine);
    return index + 1;
  }

  /// Joins text/checklist line [index] onto the end of the previous non-image
  /// line, preserving style spans. Returns the caret offset in the joined line,
  /// or `null` if no join occurred.
  int? joinWithPrevious(int index) {
    _assertEditable();
    if (index <= 0 || index >= _lines.length) return null;
    final current = _lines[index];
    final previous = _lines[index - 1];
    if (current.isImage || previous.isImage) return null;
    final caret = previous.text.length;
    final shifted = <LocalStyleRun>[
      ...previous.styles,
      for (final run in current.styles)
        LocalStyleRun(run.start + caret, run.end + caret, run.flags),
    ];
    final combined = previous.text + current.text;
    _lines[index - 1] = previous.isChecklist
        ? LocalNoteLine.checklist(
            combined,
            done: previous.done,
            styles: List<LocalStyleRun>.unmodifiable(shifted),
          )
        : LocalNoteLine.text(
            combined,
            styles: List<LocalStyleRun>.unmodifiable(shifted),
          );
    _lines.removeAt(index);
    return caret;
  }

  int _insertAfter(int index, LocalNoteLine newLine, int? caretOffset) {
    _assertEditable();
    if (index < -1 || index >= _lines.length) {
      throw RangeError.index(index, _lines);
    }
    final insertAt = index + 1;
    if (index >= 0 &&
        caretOffset != null &&
        !_lines[index].isChecklist &&
        !_lines[index].isImage) {
      final line = _lines[index];
      final caret = caretOffset.clamp(0, line.text.length);
      final nextBreak = line.text.indexOf('\n', caret);
      if (nextBreak >= 0) {
        _lines[index] = line.withText(line.text.substring(0, nextBreak));
        final tailText = line.text.substring(nextBreak + 1);
        final remainingStyles = line.styles
            .where((r) => r.end > nextBreak + 1)
            .map(
              (r) => LocalStyleRun(
                (r.start - nextBreak - 1).clamp(0, tailText.length),
                (r.end - nextBreak - 1).clamp(0, tailText.length),
                r.flags,
              ),
            )
            .where((r) => r.end > r.start)
            .toList();
        _lines.insert(
          insertAt,
          LocalNoteLine.text(
            tailText,
            styles: List<LocalStyleRun>.unmodifiable(remainingStyles),
          ),
        );
      }
    }
    _lines.insert(insertAt, newLine);
    return insertAt;
  }

  void moveLine(int from, int to) {
    _assertEditable();
    if (from < 0 || from >= _lines.length || to < 0 || to >= _lines.length) {
      return;
    }
    if (from == to) return;
    final line = _lines.removeAt(from);
    _lines.insert(to, line);
  }

  void removeAt(int index) {
    _assertEditable();
    _lines.removeAt(index);
  }

  /// Encodes the current document into a [LocalNoteDraft] preserving untouched
  /// legacy representations byte-for-byte.
  LocalNoteDraft toDraft({
    required String id,
    required String title,
    required bool pinned,
    required bool important,
    bool removeEmptyLines = false,
  }) {
    if (isReadOnly) {
      return LocalNoteDraft(
        id: id,
        kind: _sourceKind,
        title: title,
        body: _sourceBody,
        items: _sourceItems,
        pinned: pinned,
        important: important,
      );
    }
    final effectiveLines = removeEmptyLines
        ? _lines
            .where((line) => line.isImage || line.text.trim().isNotEmpty)
            .toList()
        : _lines;
    final removedEmpty = effectiveLines.length != _lines.length;
    if (!hasChanges && !removedEmpty) {
      return LocalNoteDraft(
        id: id,
        kind: _sourceKind,
        title: title,
        body: _sourceBody,
        items: _sourceItems,
        pinned: pinned,
        important: important,
      );
    }
    final rich = _wasRich ||
        _tags.isNotEmpty ||
        effectiveLines.any((line) => line.isImage || line.styles.isNotEmpty);
    if (rich) {
      if (effectiveLines.isEmpty && _tags.isEmpty) {
        return LocalNoteDraft(
          id: id,
          kind: NoteKind.text,
          title: title,
          body: '',
          items: const <LocalTodoItem>[],
          pinned: pinned,
          important: important,
        );
      }
      final encodedBody = jsonEncode(<String, Object>{
        'v': 2,
        'tags': _tags,
        'blocks': <Map<String, Object>>[
          for (final line in effectiveLines)
            <String, Object>{
              'text': line.text,
              'checklist': line.isChecklist,
              'done': line.done,
              'styles': <List<int>>[
                for (final r in line.styles) r.toJson(),
              ],
              if (line.isImage) 'image': line.imageBase64!,
            },
        ],
      });
      return LocalNoteDraft(
        id: id,
        kind: NoteKind.text,
        title: title,
        body: encodedBody,
        items: const <LocalTodoItem>[
          LocalTodoItem(text: kLocalRichFormatMarker),
        ],
        pinned: pinned,
        important: important,
      );
    }
    if (!hasChanges && _sourceKind == NoteKind.todo) {
      return LocalNoteDraft(
        id: id,
        kind: NoteKind.todo,
        title: title,
        body: _sourceBody.trim().isEmpty ? '' : _sourceBody,
        items: _sourceItems
            .where((item) => item.text.trim().isNotEmpty)
            .toList(growable: false),
        pinned: pinned,
        important: important,
      );
    }
    if (_sourceKind == NoteKind.todo &&
        _sourceBody.isEmpty &&
        effectiveLines.every((line) => line.isChecklist)) {
      return LocalNoteDraft(
        id: id,
        kind: NoteKind.todo,
        title: title,
        body: '',
        items: <LocalTodoItem>[
          for (final line in effectiveLines)
            LocalTodoItem(text: line.text, done: line.done),
        ],
        pinned: pinned,
        important: important,
      );
    }
    final hasSavedChecklist = effectiveLines.any((line) => line.isChecklist);
    final encodedBody = hasSavedChecklist
        ? effectiveLines.map(_encodeTaskLine).join('\n')
        : effectiveLines.map((line) => line.text).join('\n');
    return LocalNoteDraft(
      id: id,
      kind: NoteKind.text,
      title: title,
      body: encodedBody,
      items: hasSavedChecklist
          ? const <LocalTodoItem>[LocalTodoItem(text: kLocalTaskLinesMarker)]
          : const <LocalTodoItem>[],
      pinned: pinned,
      important: important,
    );
  }

  static List<LocalNoteLine> _decodeTaskLines(String body) {
    final result = <LocalNoteLine>[];
    final prose = <String>[];
    void flush() {
      if (prose.isNotEmpty) {
        result.add(LocalNoteLine.text(prose.join('\n')));
        prose.clear();
      }
    }

    for (final raw in body.split('\n')) {
      if (raw.startsWith(r'\') &&
          _kEscapableTaskPrefix.hasMatch(raw.substring(1))) {
        prose.add(raw.substring(1));
      } else if (raw.startsWith('- [ ] ') || raw.startsWith('- [x] ')) {
        flush();
        result.add(
          LocalNoteLine.checklist(
            raw.substring(6),
            done: raw.startsWith('- [x] '),
          ),
        );
      } else if (raw.startsWith('  ') &&
          prose.isEmpty &&
          result.isNotEmpty &&
          result.last.isChecklist) {
        result[result.length - 1] =
            result.last.withText('${result.last.text}\n${raw.substring(2)}');
      } else {
        prose.add(raw);
      }
    }
    flush();
    return result;
  }

  static String _encodeTaskLine(LocalNoteLine line) {
    if (line.isChecklist) {
      final parts = line.text.split('\n');
      final continuation = parts.skip(1).map((part) => '\n  $part').join();
      return '${line.done ? '- [x] ' : '- [ ] '}${parts.first}$continuation';
    }
    return line.text
        .split('\n')
        .map((text) => _kEscapableTaskPrefix.hasMatch(text) ? '\\$text' : text)
        .join('\n');
  }
}

/// Exact port of App `35b32609` `NoteContentBudget` plus word-limit check.
abstract final class LocalNoteContentBudget {
  static LocalLimitViolation? validateDraft(
    LocalNoteDraft draft, {
    LocalNoteWordLimit? wordLimit,
    String createdAt = '2026-01-01T00:00:00.000Z',
    String updatedAt = '2026-01-01T00:00:00.000Z',
    int Function(String)? graphemeCounter,
  }) {
    if (draft.id.isEmpty) {
      return const LocalLimitViolation(
        LocalLimitKind.invalidDraft,
        'Missing note ID.',
      );
    }
    if (draft.title.length > kLocalMaxTitleLength) {
      return const LocalLimitViolation(
        LocalLimitKind.title,
        kLocalTitleLimitMessage,
      );
    }
    if (draft.body.length > kLocalMaxBodyLength) {
      return const LocalLimitViolation(
        LocalLimitKind.body,
        kLocalSyncSizeMessage,
      );
    }
    final document = LocalNoteDocument.fromDraft(
      draft,
      graphemeCounter: graphemeCounter,
    );
    if (document.isReadOnly) {
      return const LocalLimitViolation(
        LocalLimitKind.unsupportedFormat,
        kLocalUnsupportedFormatMessage,
      );
    }
    if (wordLimit != null) {
      final count = LocalNoteWordLimit.count(
        title: draft.title,
        lines: document.lines,
      );
      final wordErr = wordLimit.errorFor(count);
      if (wordErr != null) {
        return LocalLimitViolation(LocalLimitKind.words, wordErr);
      }
    }
    if (document.imageBytes > kLocalMaxAggregateImageBytes) {
      return const LocalLimitViolation(
        LocalLimitKind.images,
        kLocalImageBytesMessage,
      );
    }
    final content = <String, Object>{
      'title': draft.title,
      'body': draft.body,
      'items': <Map<String, Object>>[
        for (final item in draft.items) item.toJson(),
      ],
    };
    final clearBytes = utf8.encode(jsonEncode(content)).length;
    final payloadLength = 4 * ((clearBytes + 28 + 2) ~/ 3);
    if (payloadLength > kLocalMaxRichPayloadLength) {
      return const LocalLimitViolation(
        LocalLimitKind.encryptedPayload,
        kLocalEncryptedSizeMessage,
      );
    }
    final items = <Map<String, Object>>[
      for (final item in draft.items)
        <String, Object>{'text': item.text, 'done': item.done},
    ];
    final row = <String, Object?>{
      'id': draft.id,
      'kind': draft.kind.name,
      'title': draft.title,
      'body': draft.body,
      'items': items,
      'pinned': draft.pinned,
      'important': draft.important,
      'deleted': false,
      'created_at': createdAt,
      'updated_at': updatedAt,
      'enc_v': 0,
      'payload': null,
      'base_version': 0,
    };
    final plainBytes =
        utf8.encode(jsonEncode(<String, Object?>{...row, 'encV': 0})).length;
    final sealedBytes = utf8
        .encode(
          jsonEncode(<String, Object?>{
            ...row,
            'title': '',
            'body': '',
            'items': const <Object>[],
            'enc_v': 1,
            'payload': 'a' * payloadLength,
            'encV': 1,
          }),
        )
        .length;
    if (plainBytes > kLocalMaxWireBytes || sealedBytes > kLocalMaxWireBytes) {
      return const LocalLimitViolation(
        LocalLimitKind.wireSize,
        kLocalSyncSizeMessage,
      );
    }
    return null;
  }
}

/// Immutable display and search projection derived from a [LocalNoteRecord].
///
/// Mirrors App `35b32609` `NoteProjection`: never retains image payloads, raw
/// rich JSON, format markers, or style metadata.
final class LocalNoteProjection {
  factory LocalNoteProjection.fromRecord(LocalNoteRecord record) {
    if (record.locked) {
      return const LocalNoteProjection._empty(isReadOnly: true);
    }
    final doc = LocalNoteDocument.fromRecord(record);
    if (doc.isReadOnly) {
      return const LocalNoteProjection._empty(isReadOnly: true);
    }
    final prose = <String>[];
    var checklistCount = 0;
    var doneCount = 0;
    var imageCount = 0;
    final searchableLines = <String>[];
    for (final line in doc.lines) {
      if (line.isImage) {
        imageCount++;
        continue;
      }
      if (line.isChecklist) {
        checklistCount++;
        if (line.done) doneCount++;
      } else if (line.text.trim().isNotEmpty) {
        prose.add(line.text.trim());
      }
      searchableLines.add(line.text);
    }
    final isMixed = checklistCount > 0 && (prose.isNotEmpty || imageCount > 0);
    final isChecklistOnly = record.kind == NoteKind.todo
        ? prose.isEmpty && imageCount == 0
        : (checklistCount > 0 && prose.isEmpty && imageCount == 0);
    final hasChecklist = record.kind == NoteKind.todo || checklistCount > 0;
    final hasTextContent = record.kind == NoteKind.text
        ? (!hasChecklist || prose.isNotEmpty || imageCount > 0)
        : prose.isNotEmpty;
    final preview = _buildPreview(
      recordKind: record.kind,
      prose: prose,
      checklistCount: checklistCount,
      doneCount: doneCount,
      imageCount: imageCount,
    );
    return LocalNoteProjection._(
      tags: List<String>.unmodifiable(doc.tags),
      searchableLines: List<String>.unmodifiable(searchableLines),
      checklistCount: checklistCount,
      doneCount: doneCount,
      imageCount: imageCount,
      hasProse: prose.isNotEmpty,
      isMixed: isMixed,
      isChecklistOnly: isChecklistOnly,
      matchesNotesFilter: hasTextContent,
      matchesTodosFilter: hasChecklist,
      preview: preview,
      isReadOnly: false,
    );
  }

  const LocalNoteProjection._empty({required this.isReadOnly})
      : tags = const <String>[],
        searchableLines = const <String>[],
        checklistCount = 0,
        doneCount = 0,
        imageCount = 0,
        hasProse = false,
        isMixed = false,
        isChecklistOnly = false,
        matchesNotesFilter = false,
        matchesTodosFilter = false,
        preview = '';

  const LocalNoteProjection._({
    required this.tags,
    required this.searchableLines,
    required this.checklistCount,
    required this.doneCount,
    required this.imageCount,
    required this.hasProse,
    required this.isMixed,
    required this.isChecklistOnly,
    required this.matchesNotesFilter,
    required this.matchesTodosFilter,
    required this.preview,
    required this.isReadOnly,
  });

  final List<String> tags;
  final List<String> searchableLines;
  final int checklistCount;
  final int doneCount;
  final int imageCount;
  final bool hasProse;
  final bool isMixed;
  final bool isChecklistOnly;
  final bool matchesNotesFilter;
  final bool matchesTodosFilter;
  final String preview;
  final bool isReadOnly;

  String get cardTypeLabel {
    if (isMixed) return 'Mixed';
    if (isChecklistOnly || (matchesTodosFilter && !matchesNotesFilter)) {
      return 'Checklist';
    }
    return 'Text';
  }

  static String _buildPreview({
    required NoteKind recordKind,
    required List<String> prose,
    required int checklistCount,
    required int doneCount,
    required int imageCount,
  }) {
    final parts = <String>[];
    if (checklistCount > 0) {
      parts.add('$doneCount/$checklistCount done');
    } else if (recordKind == NoteKind.todo) {
      parts.add('0/0 done');
    }
    if (prose.isNotEmpty) {
      parts.add(prose.first);
    }
    if (imageCount > 0) {
      parts.add(imageCount == 1 ? '1 image' : '$imageCount images');
    }
    return parts.join(' · ');
  }
}
