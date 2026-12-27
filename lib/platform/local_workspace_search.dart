import '../database/note.dart' show NoteKind;
import 'local_notes_store.dart';

/// Filter category for the local workspace organization strip (C42).
enum LocalNoteFilter { all, notes, todos }

/// Maximum derived inline hashtags retained per note to bound memory.
const int kLocalMaxDerivedTagsPerNote = 256;

/// Matches inline `#tag` tokens preceded by start-of-text or a non-word
/// character other than `#` (so `##heading`, `foo#bar`, `https://x#a`, and
/// standalone `#` / `C#` are excluded).
final RegExp _kHashtagRegex = RegExp(
  r'(?:^|[^\p{L}\p{N}_#])#([\p{L}\p{N}][\p{L}\p{N}_-]*)',
  unicode: true,
);

/// Strict grammar for a normalized query hashtag body (after `#`).
final RegExp _kValidTagQuery = RegExp(
  r'^[\p{L}\p{N}][\p{L}\p{N}_-]*$',
  unicode: true,
);

final RegExp _kWhitespaceRegex = RegExp(r'\s+', unicode: true);

/// Normalizes text strictly in memory for case-insensitive matching while
/// preserving Unicode letters/diacritics and punctuation. Stored note fields
/// are never mutated.
String normalizeLocalSearchText(String input) =>
    input.trim().replaceAll(_kWhitespaceRegex, ' ').toLowerCase();

/// Matches the opening prefix of common URLs (`scheme://`, `mailto:`, `www.`,
/// and protocol-relative `//host/`). Used strictly inside
/// [extractInlineHashtags] so URL fragments never produce derived hashtags.
final RegExp _kUrlStartRegex = RegExp(
  r'(?:[a-zA-Z][a-zA-Z0-9+.-]*://|mailto:|(?<![\p{L}\p{N}_])www\.|(?<![\p{L}\p{N}_:/])//[\p{L}\p{N}.-]+/)',
  unicode: true,
);

/// Linearly masks URL spans with spaces for hashtag derivation while
/// preserving balanced internal parentheses (e.g. Wikipedia links) and
/// stopping before closing Markdown/punctuation wrappers such as
/// `[guide](https://example.test/guide/#work)` or `<https://.../#work>`.
/// Ordinary substring search still uses the unmasked original text.
String _maskUrlsForHashtags(String field) {
  if (!field.contains('#')) return field;
  final matches = _kUrlStartRegex.allMatches(field).toList();
  if (matches.isEmpty) return field;
  final out = StringBuffer();
  var cursor = 0;
  for (final match in matches) {
    if (match.start < cursor) continue;
    out.write(field.substring(cursor, match.start));
    var i = match.end;
    var parenDepth = 0;
    while (i < field.length) {
      final code = field.codeUnitAt(i);
      // Stop on ASCII/common whitespace, angle brackets, quotes, or ']'.
      if (code <= 0x20 ||
          code == 0x3C || // <
          code == 0x3E || // >
          code == 0x22 || // "
          code == 0x27 || // '
          code == 0x5D || // ]
          code == 0xA0) {
        break;
      }
      if (code == 0x28) {
        parenDepth++;
      } else if (code == 0x29) {
        if (parenDepth == 0) break;
        parenDepth--;
      }
      i++;
    }
    out.write(' ');
    cursor = i;
  }
  out.write(field.substring(cursor));
  return out.toString();
}

/// Derives unique lowercase inline hashtags from plaintext fields.
///
/// The portable note model has no separate tags field, so tags are derived
/// strictly in memory without changing stored JSON or note text.
Set<String> extractInlineHashtags(Iterable<String> fields) {
  final tags = <String>{};
  for (final field in fields) {
    if (field.isEmpty) continue;
    final masked = _maskUrlsForHashtags(field);
    for (final match in _kHashtagRegex.allMatches(masked)) {
      final tag = match.group(1);
      if (tag == null || tag.isEmpty) continue;
      tags.add(tag.toLowerCase());
      if (tags.length >= kLocalMaxDerivedTagsPerNote) {
        return Set<String>.unmodifiable(tags);
      }
    }
  }
  return Set<String>.unmodifiable(tags);
}

/// Immutable query state for local workspace search and organization filters.
final class LocalSearchQuery {
  const LocalSearchQuery({
    this.text = '',
    this.filter = LocalNoteFilter.all,
    this.pinnedOnly = false,
    this.importantOnly = false,
    this.queryRevision = 0,
  });

  final String text;
  final LocalNoteFilter filter;
  final bool pinnedOnly;
  final bool importantOnly;
  final int queryRevision;

  bool get hasQueryText => normalizeLocalSearchText(text).isNotEmpty;

  bool get hasActiveCriteria =>
      hasQueryText ||
      filter != LocalNoteFilter.all ||
      pinnedOnly ||
      importantOnly;

  LocalSearchQuery copyWith({
    String? text,
    LocalNoteFilter? filter,
    bool? pinnedOnly,
    bool? importantOnly,
    int? queryRevision,
  }) =>
      LocalSearchQuery(
        text: text ?? this.text,
        filter: filter ?? this.filter,
        pinnedOnly: pinnedOnly ?? this.pinnedOnly,
        importantOnly: importantOnly ?? this.importantOnly,
        queryRevision: queryRevision ?? this.queryRevision,
      );
}

final class _ParsedQuery {
  const _ParsedQuery({
    required this.terms,
    required this.tagPrefixes,
    required this.hasInvalidTagToken,
  });

  final List<String> terms;
  final List<String> tagPrefixes;
  final bool hasInvalidTagToken;

  bool get isEmpty =>
      terms.isEmpty && tagPrefixes.isEmpty && !hasInvalidTagToken;
}

_ParsedQuery _parseQuery(String raw) {
  final normalized = normalizeLocalSearchText(raw);
  if (normalized.isEmpty) {
    return const _ParsedQuery(
      terms: <String>[],
      tagPrefixes: <String>[],
      hasInvalidTagToken: false,
    );
  }
  final terms = <String>[];
  final tagPrefixes = <String>[];
  var invalidTag = false;
  for (final token in normalized.split(' ')) {
    if (token.isEmpty) continue;
    if (token.startsWith('#')) {
      final tag = token.substring(1);
      if (_kValidTagQuery.hasMatch(tag)) {
        tagPrefixes.add(tag);
      } else {
        invalidTag = true;
      }
    } else {
      terms.add(token);
    }
  }
  return _ParsedQuery(
    terms: terms,
    tagPrefixes: tagPrefixes,
    hasInvalidTagToken: invalidTag,
  );
}

final class _IndexedNoteEntry {
  const _IndexedNoteEntry({
    required this.record,
    required this.normalizedText,
    required this.hashtags,
  });

  final LocalNoteRecord record;
  final String normalizedText;
  final Set<String> hashtags;
}

/// Result produced by [LocalWorkspaceSearchIndex.evaluate].
final class LocalSearchResult {
  const LocalSearchResult({
    required this.items,
    required this.hasActiveCriteria,
    required this.queryRevision,
    required this.snapshotRevision,
  });

  factory LocalSearchResult.empty({
    int queryRevision = 0,
    int snapshotRevision = 0,
    bool hasActiveCriteria = false,
  }) =>
      LocalSearchResult(
        items: const <LocalNoteRecord>[],
        hasActiveCriteria: hasActiveCriteria,
        queryRevision: queryRevision,
        snapshotRevision: snapshotRevision,
      );

  final List<LocalNoteRecord> items;
  final bool hasActiveCriteria;
  final int queryRevision;
  final int snapshotRevision;
}

/// Returns true when [candidate] is strictly current enough to replace [current].
/// Rejects older results from stale queries or older snapshots.
bool shouldApplySearchResult({
  required LocalSearchResult candidate,
  required int currentQueryRevision,
  required int currentSnapshotRevision,
}) =>
    candidate.snapshotRevision >= currentSnapshotRevision &&
    candidate.queryRevision >= currentQueryRevision;

/// Derived, in-memory-only search index for a single [LocalNotesSnapshot].
///
/// Tombstones, locked notes, and unsupported records are never indexed and
/// never contribute matches, hashtags, snippets, or filtered counts.
final class LocalWorkspaceSearchIndex {
  LocalWorkspaceSearchIndex._({
    required this.snapshotRevision,
    required List<LocalNoteRecord> unfilteredVisible,
    required List<_IndexedNoteEntry> eligibleEntries,
  })  : _unfilteredVisible =
            List<LocalNoteRecord>.unmodifiable(unfilteredVisible),
        _eligibleEntries =
            List<_IndexedNoteEntry>.unmodifiable(eligibleEntries);

  factory LocalWorkspaceSearchIndex.empty({int snapshotRevision = 0}) =>
      LocalWorkspaceSearchIndex._(
        snapshotRevision: snapshotRevision,
        unfilteredVisible: const <LocalNoteRecord>[],
        eligibleEntries: const <_IndexedNoteEntry>[],
      );

  factory LocalWorkspaceSearchIndex.fromSnapshot(
    LocalNotesSnapshot snapshot, {
    required int snapshotRevision,
  }) {
    final visible = List<LocalNoteRecord>.of(snapshot.visibleNotes)
      ..sort(compareLocalNotes);
    final eligible = <_IndexedNoteEntry>[];
    for (final record in visible) {
      // Never index deleted, locked, or unsupported records.
      if (!record.isEditable) continue;
      final fields = <String>[
        record.title,
        record.body,
        for (final item in record.items) item.text,
      ];
      eligible.add(
        _IndexedNoteEntry(
          record: record,
          normalizedText: normalizeLocalSearchText(fields.join(' ')),
          hashtags: extractInlineHashtags(fields),
        ),
      );
    }
    return LocalWorkspaceSearchIndex._(
      snapshotRevision: snapshotRevision,
      unfilteredVisible: visible,
      eligibleEntries: eligible,
    );
  }

  final int snapshotRevision;
  final List<LocalNoteRecord> _unfilteredVisible;
  final List<_IndexedNoteEntry> _eligibleEntries;

  /// Canonical ordering: pinned-first, updatedAt newest-first, ID ascending.
  static int compareLocalNotes(LocalNoteRecord a, LocalNoteRecord b) {
    if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
    final byUpdated = b.updatedAt.compareTo(a.updatedAt);
    if (byUpdated != 0) return byUpdated;
    return a.id.compareTo(b.id);
  }

  /// Evaluates [query] against this snapshot's derived entries without
  /// touching storage or mutating any note record.
  LocalSearchResult evaluate(LocalSearchQuery query) {
    if (!query.hasActiveCriteria) {
      return LocalSearchResult(
        items: _unfilteredVisible,
        hasActiveCriteria: false,
        queryRevision: query.queryRevision,
        snapshotRevision: snapshotRevision,
      );
    }

    final parsed = _parseQuery(query.text);
    if (parsed.hasInvalidTagToken) {
      return LocalSearchResult.empty(
        queryRevision: query.queryRevision,
        snapshotRevision: snapshotRevision,
        hasActiveCriteria: true,
      );
    }

    final matches = <LocalNoteRecord>[];
    for (final entry in _eligibleEntries) {
      final record = entry.record;
      if (query.filter == LocalNoteFilter.notes &&
          record.kind != NoteKind.text) {
        continue;
      }
      if (query.filter == LocalNoteFilter.todos &&
          record.kind != NoteKind.todo) {
        continue;
      }
      if (query.pinnedOnly && !record.pinned) continue;
      if (query.importantOnly && !record.important) continue;

      if (!parsed.isEmpty) {
        var tagOk = true;
        for (final prefix in parsed.tagPrefixes) {
          if (!entry.hashtags.any((tag) => tag.startsWith(prefix))) {
            tagOk = false;
            break;
          }
        }
        if (!tagOk) continue;

        var termsOk = true;
        for (final term in parsed.terms) {
          if (!entry.normalizedText.contains(term)) {
            termsOk = false;
            break;
          }
        }
        if (!termsOk) continue;
      }

      matches.add(record);
    }
    return LocalSearchResult(
      items: List<LocalNoteRecord>.unmodifiable(matches),
      hasActiveCriteria: true,
      queryRevision: query.queryRevision,
      snapshotRevision: snapshotRevision,
    );
  }
}
