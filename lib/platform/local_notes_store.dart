import 'dart:convert';

import '../database/note.dart' show NoteKind;
import 'local_note_document.dart';

/// Reserved, domain-separated local browser namespace.
///
/// Deliberately not a UUID or auth account identifier. Never accepted from
/// URLs, storage hints, UI inputs, or a previous signed-in session.
const String kLocalWorkspaceOwner =
    'atomic-notes-local-browser-workspace:v1:device-only';

/// Fixed initial owner-fence epoch for the device-local browser namespace.
const int kLocalWorkspaceEpoch = 1;

/// Safe editor bounds for C40 local notes (matching existing app/sync budgets).
const int kLocalMaxTitleLength = 300;
const int kLocalMaxBodyLength = 262144;
const int kLocalMaxChecklistItems = 100;
const int kLocalMaxItemLength = 2000;

enum LocalStoreFailure {
  unavailable,
  storageError,
  storageLimit,
  conflict,
  deletedOrMissing,
  locked,
  unsupported,
  invalidDraft,
  closed,
}

/// Safe typed error for local workspace persistence. Never retains raw DOM
/// messages, database names, owner identifiers, or note contents.
final class LocalStoreException implements Exception {
  const LocalStoreException(this.code, {this.detail});

  final LocalStoreFailure code;
  final String? detail;

  @override
  String toString() => 'LocalStoreException(${code.name})';
}

/// Immutable checklist item.
final class LocalTodoItem {
  const LocalTodoItem({required this.text, this.done = false});

  final String text;
  final bool done;

  Map<String, Object> toJson() => <String, Object>{'t': text, 'd': done};

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LocalTodoItem && other.text == text && other.done == done;

  @override
  int get hashCode => Object.hash(text, done);
}

/// Immutable view of a stored record in the local browser namespace.
///
/// For [locked] records, content fields (`title`, `body`, `items`) are always
/// stripped at the store adapter boundary so protected data never enters the UI.
final class LocalNoteRecord {
  LocalNoteRecord({
    required this.id,
    required this.kind,
    required String title,
    required String body,
    required List<LocalTodoItem> items,
    required this.pinned,
    required this.important,
    required this.deleted,
    required this.createdAt,
    required this.updatedAt,
    required this.locked,
    required this.unsupported,
    required this.contentSig,
    this.serverVersion = 0,
    this.syncedSig = '',
    this.writeRetry = false,
  })  : title = locked ? '' : title,
        body = locked ? '' : body,
        items = locked
            ? const <LocalTodoItem>[]
            : List<LocalTodoItem>.unmodifiable(items);

  final String id;
  final NoteKind kind;
  final String title;
  final String body;
  final List<LocalTodoItem> items;
  final bool pinned;
  final bool important;
  final bool deleted;
  final String createdAt;
  final String updatedAt;
  final bool locked;
  final bool unsupported;
  final String contentSig;
  final int serverVersion;
  final String syncedSig;
  final bool writeRetry;

  bool get isEditable => !locked && !unsupported && !deleted;

  int get doneCount => items.where((item) => item.done).length;

  String get preview {
    if (locked || unsupported) return '';
    if (kind == NoteKind.todo) {
      return items
          .where((item) => item.text.trim().isNotEmpty)
          .map((item) => item.text.trim())
          .join(', ');
    }
    return body.trim();
  }

  /// Checks whether two records hold the same durable editing precondition.
  bool matchesPrecondition(LocalNoteRecord other) =>
      id == other.id &&
      kind == other.kind &&
      locked == other.locked &&
      deleted == other.deleted &&
      contentSig == other.contentSig &&
      updatedAt == other.updatedAt &&
      serverVersion == other.serverVersion &&
      pinned == other.pinned &&
      important == other.important;

  @override
  String toString() =>
      'LocalNoteRecord(kind: ${kind.name}, locked: $locked, unsupported: $unsupported, deleted: $deleted)';
}

/// Immutable draft submitted by the local workspace editor.
///
/// [id] is generated once when creating a note and reused on retries so
/// duplicate clicks cannot create extra records.
final class LocalNoteDraft {
  LocalNoteDraft({
    required this.id,
    required this.kind,
    required this.title,
    required this.body,
    List<LocalTodoItem> items = const <LocalTodoItem>[],
    this.pinned = false,
    this.important = false,
    this.convertedFromTodo = false,
  }) : items = List<LocalTodoItem>.unmodifiable(items);

  final String id;
  final NoteKind kind;
  final String title;
  final String body;
  final List<LocalTodoItem> items;
  final bool pinned;
  final bool important;

  /// Purely in-memory provenance flag set only by [LocalNoteDocument.toDraft]
  /// when converting a legacy `NoteKind.todo` note to ordinary plain
  /// `NoteKind.text` with zero surviving checklist items/styles/tags/images.
  /// Never persisted to storage or wire JSON.
  final bool convertedFromTodo;

  bool get isEmptyContent {
    if (title.trim().isNotEmpty) return false;
    if (LocalNoteDocument.hasRichContent(kind: kind, items: items)) {
      final doc = LocalNoteDocument.fromDraft(this);
      return !doc.isReadOnly &&
          doc.tags.isEmpty &&
          doc.lines.every((line) => !line.isImage && line.text.trim().isEmpty);
    }
    return body.trim().isEmpty &&
        items.every((item) => item.text.trim().isEmpty);
  }

  void validateBounds({LocalNoteWordLimit? wordLimit}) {
    if (id.isEmpty ||
        title.length > kLocalMaxTitleLength ||
        body.length > kLocalMaxBodyLength ||
        items.length > kLocalMaxChecklistItems ||
        items.any((item) => item.text.length > kLocalMaxItemLength)) {
      final detail = title.length > kLocalMaxTitleLength
          ? kLocalTitleLimitMessage
          : (body.length > kLocalMaxBodyLength ? kLocalSyncSizeMessage : null);
      throw LocalStoreException(LocalStoreFailure.invalidDraft, detail: detail);
    }
    final budgetViolation = LocalNoteContentBudget.validateDraft(
      this,
      wordLimit: wordLimit,
    );
    if (budgetViolation != null) {
      final code = switch (budgetViolation.kind) {
        LocalLimitKind.images ||
        LocalLimitKind.encryptedPayload ||
        LocalLimitKind.wireSize ||
        LocalLimitKind.body =>
          LocalStoreFailure.storageLimit,
        LocalLimitKind.unsupportedFormat => LocalStoreFailure.unsupported,
        LocalLimitKind.title ||
        LocalLimitKind.words ||
        LocalLimitKind.invalidDraft =>
          LocalStoreFailure.invalidDraft,
      };
      throw LocalStoreException(code, detail: budgetViolation.message);
    }
    final approxBytes = utf8
        .encode(
          jsonEncode(<String, Object>{
            'title': title,
            'body': body,
            'items': <Map<String, Object>>[
              for (final item in items) item.toJson(),
            ],
          }),
        )
        .length;
    if (approxBytes > 900 * 1024) {
      throw const LocalStoreException(LocalStoreFailure.storageLimit);
    }
  }

  @override
  String toString() => 'LocalNoteDraft(kind: ${kind.name})';
}

/// Complete snapshot returned by [LocalNotesStore.readSnapshot].
///
/// Excludes tombstones from [visibleNotes] while keeping them stored durably.
final class LocalNotesSnapshot {
  LocalNotesSnapshot(List<LocalNoteRecord> records)
      : allRecords = List<LocalNoteRecord>.unmodifiable(records),
        visibleNotes = List<LocalNoteRecord>.unmodifiable(
          records.where((record) => !record.deleted).toList()
            ..sort(_compareNotes),
        );

  final List<LocalNoteRecord> allRecords;
  final List<LocalNoteRecord> visibleNotes;

  LocalNoteRecord? byId(String id) {
    for (final record in allRecords) {
      if (record.id == id) return record;
    }
    return null;
  }

  static int _compareNotes(LocalNoteRecord a, LocalNoteRecord b) {
    if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
    final byUpdated = b.updatedAt.compareTo(a.updatedAt);
    if (byUpdated != 0) return byUpdated;
    return a.id.compareTo(b.id);
  }
}

/// Contract for durable device-local note storage.
///
/// Implementations must never seed defaults, silently clear corrupt data,
/// fall back to ephemeral memory, or call authenticated sync/auth APIs.
abstract interface class LocalNotesStore {
  Future<LocalNotesSnapshot> readSnapshot();

  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft);

  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  });

  Future<LocalNotesSnapshot> deleteNote({
    required LocalNoteRecord expected,
  });

  void close();
}

/// Returns a strictly monotonic UTC ISO timestamp relative to [priorIso].
String nextLocalTimestampUtc({String? priorIso, DateTime? now}) {
  final current = (now ?? DateTime.now()).toUtc();
  var candidate = current.toIso8601String();
  if (priorIso == null || candidate.compareTo(priorIso) > 0) {
    return candidate;
  }
  final parsedMillis = priorIso.length >= 23
      ? DateTime.tryParse('${priorIso.substring(0, 23)}Z')
      : null;
  if (parsedMillis != null) {
    candidate = parsedMillis
        .toUtc()
        .add(const Duration(milliseconds: 1))
        .toIso8601String();
  }
  return candidate;
}

/// Returns true when a plaintext record exceeds safe editor bounds or holds
/// an unknown/malformed rich-document format that must stay read-only.
bool isUnsupportedLocalRecord({
  required bool locked,
  required String title,
  required String body,
  required List<LocalTodoItem> items,
  NoteKind kind = NoteKind.text,
}) {
  if (locked) return false;
  if (title.length > kLocalMaxTitleLength ||
      body.length > kLocalMaxBodyLength ||
      items.length > kLocalMaxChecklistItems ||
      items.any((item) => item.text.length > kLocalMaxItemLength)) {
    return true;
  }
  return LocalNoteDocument.isMalformedRichRecord(
    locked: false,
    kind: kind,
    body: body,
    items: items,
  );
}
