import 'local_note_document.dart';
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
final RegExp _kControlCharsRegex = RegExp(r'[\r\n\u0000-\u001f]');

/// Normalizes text strictly in memory for case-insensitive matching while
/// preserving Unicode letters/diacritics and punctuation. Stored note fields
/// are never mutated.
String normalizeLocalSearchText(String input) =>
    input.trim().replaceAll(_kWhitespaceRegex, ' ').toLowerCase();

/// Maximum ASCII URL scheme length scanned during forward-only URL detection.
const int _kMaxUrlSchemeLength = 32;

/// Matches a single Unicode word character (letter, digit, or underscore).
final RegExp _kSingleWordChar = RegExp(r'[\p{L}\p{N}_]', unicode: true);

/// Returns true for every code unit in the Unicode `White_Space` property
/// (plus ASCII control characters <= 0x20).
bool _isUnicodeWhitespace(int code) =>
    code <= 0x20 ||
    code == 0x85 ||
    code == 0xA0 ||
    code == 0x1680 ||
    (code >= 0x2000 && code <= 0x200A) ||
    code == 0x2028 ||
    code == 0x2029 ||
    code == 0x202F ||
    code == 0x205F ||
    code == 0x3000;

bool _isUrlStopChar(int code) =>
    _isUnicodeWhitespace(code) ||
    code == 0x3C || // <
    code == 0x3E || // >
    code == 0x22 || // "
    code == 0x27 || // '
    code == 0x5D; // ]

bool _isAsciiAlpha(int code) =>
    (code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A);

bool _isAsciiDigit(int code) => code >= 0x30 && code <= 0x39;

bool _isSchemeChar(int code) =>
    _isAsciiAlpha(code) ||
    _isAsciiDigit(code) ||
    code == 0x2B || // +
    code == 0x2D || // -
    code == 0x2E; // .

bool _isWordOrSchemeBoundaryBefore(String field, int index) {
  if (index <= 0) return false;
  final prev = field.codeUnitAt(index - 1);
  if (prev <= 0x7F) {
    return _isAsciiAlpha(prev) || _isAsciiDigit(prev) || prev == 0x5F; // _
  }
  if (_isUnicodeWhitespace(prev)) return false;
  return _kSingleWordChar.hasMatch(field[index - 1]);
}

bool _startsWithAsciiIgnoreCase(String field, int index, String lowerLiteral) {
  final end = index + lowerLiteral.length;
  if (end > field.length) return false;
  for (var i = 0; i < lowerLiteral.length; i++) {
    var code = field.codeUnitAt(index + i);
    if (code >= 0x41 && code <= 0x5A) {
      code += 0x20;
    }
    if (code != lowerLiteral.codeUnitAt(i)) return false;
  }
  return true;
}

/// Returns the index immediately after a supported URL prefix at [index], or
/// `-1` if none starts there. Strictly bounded and forward-only.
int _matchUrlPrefixEnd(String field, int index) {
  final len = field.length;
  if (index >= len) return -1;
  final first = field.codeUnitAt(index);

  // Protocol-relative URL: //host/
  if (first == 0x2F && index + 3 < len && field.codeUnitAt(index + 1) == 0x2F) {
    if (index > 0) {
      final prev = field.codeUnitAt(index - 1);
      if (prev == 0x3A ||
          prev == 0x2F ||
          _isWordOrSchemeBoundaryBefore(field, index)) {
        return -1;
      }
    }
    var j = index + 2;
    final hostLimit = (j + 253 < len) ? j + 253 : len;
    while (j < hostLimit) {
      final c = field.codeUnitAt(j);
      if (c == 0x2F) {
        return j > index + 2 ? j + 1 : -1;
      }
      if (!_isAsciiAlpha(c) &&
          !_isAsciiDigit(c) &&
          c != 0x2D &&
          c != 0x2E &&
          c <= 0x7F) {
        return -1;
      }
      if (_isUnicodeWhitespace(c)) return -1;
      j++;
    }
    return -1;
  }

  if (!_isAsciiAlpha(first)) return -1;
  if (_isWordOrSchemeBoundaryBefore(field, index)) return -1;

  // Case-insensitive www. prefix.
  if (_startsWithAsciiIgnoreCase(field, index, 'www.')) {
    final after = index + 4;
    if (after < len && !_isUrlStopChar(field.codeUnitAt(after))) {
      return after;
    }
  }

  // Case-insensitive mailto: prefix.
  if (_startsWithAsciiIgnoreCase(field, index, 'mailto:')) {
    final after = index + 7;
    if (after < len && !_isUrlStopChar(field.codeUnitAt(after))) {
      return after;
    }
  }

  // Bounded RFC-style scheme:// prefix (case-insensitive ASCII).
  final schemeLimit =
      (index + _kMaxUrlSchemeLength < len) ? index + _kMaxUrlSchemeLength : len;
  var j = index + 1;
  while (j < schemeLimit && _isSchemeChar(field.codeUnitAt(j))) {
    j++;
  }
  if (j + 2 < len &&
      field.codeUnitAt(j) == 0x3A && // :
      field.codeUnitAt(j + 1) == 0x2F && // /
      field.codeUnitAt(j + 2) == 0x2F) {
    return j + 3;
  }
  return -1;
}

/// Forward-only `O(n)` URL masking strictly for hashtag extraction.
///
/// Recognizes `scheme://`, `mailto:`, `www.`, and protocol-relative `//host/`
/// case-insensitively, tracks balanced parentheses inside URLs (e.g.
/// Wikipedia links), and stops at all Unicode whitespace and closing wrappers
/// such as `[guide](https://example.test/guide/#work)` or `<https://.../#work>`.
/// Ordinary substring search still uses the unmasked original text.
String _maskUrlsForHashtags(String field) {
  if (!field.contains('#')) return field;
  final len = field.length;
  StringBuffer? out;
  var cursor = 0;
  var i = 0;
  while (i < len) {
    final prefixEnd = _matchUrlPrefixEnd(field, i);
    if (prefixEnd < 0) {
      i++;
      continue;
    }
    var end = prefixEnd;
    var parenDepth = 0;
    while (end < len) {
      final code = field.codeUnitAt(end);
      if (_isUrlStopChar(code)) break;
      if (code == 0x28) {
        parenDepth++;
      } else if (code == 0x29) {
        if (parenDepth == 0) break;
        parenDepth--;
      }
      end++;
    }
    out ??= StringBuffer();
    out.write(field.substring(cursor, i));
    out.write(' ');
    cursor = end;
    i = end;
  }
  if (out == null) return field;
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
    required this.explicitOnlyTagPrefixes,
    required this.hasInvalidTagToken,
  });

  final List<String> terms;
  final List<String> tagPrefixes;
  final List<String> explicitOnlyTagPrefixes;
  final bool hasInvalidTagToken;

  bool get isEmpty =>
      terms.isEmpty &&
      tagPrefixes.isEmpty &&
      explicitOnlyTagPrefixes.isEmpty &&
      !hasInvalidTagToken;
}

_ParsedQuery _parseQuery(String raw) {
  final normalized = normalizeLocalSearchText(raw);
  if (normalized.isEmpty) {
    return const _ParsedQuery(
      terms: <String>[],
      tagPrefixes: <String>[],
      explicitOnlyTagPrefixes: <String>[],
      hasInvalidTagToken: false,
    );
  }
  final terms = <String>[];
  final tagPrefixes = <String>[];
  final explicitOnlyTagPrefixes = <String>[];
  var invalidTag = false;
  for (final token in normalized.split(' ')) {
    if (token.isEmpty) continue;
    if (token.startsWith('#')) {
      final tag = token.substring(1);
      if (tag.isEmpty || _kControlCharsRegex.hasMatch(tag)) {
        invalidTag = true;
      } else if (_kValidTagQuery.hasMatch(tag)) {
        tagPrefixes.add(tag);
      } else {
        // Emoji, combining marks (e.g. Indic/decomposed Unicode), and other
        // legal explicit tags match explicit labels only, preserving C42 inline
        // word boundaries and URL-fragment exclusions.
        explicitOnlyTagPrefixes.add(tag);
      }
    } else {
      terms.add(token);
    }
  }
  return _ParsedQuery(
    terms: terms,
    tagPrefixes: tagPrefixes,
    explicitOnlyTagPrefixes: explicitOnlyTagPrefixes,
    hasInvalidTagToken: invalidTag,
  );
}

final class _IndexedNoteEntry {
  const _IndexedNoteEntry({
    required this.record,
    required this.projection,
    required this.normalizedText,
    required this.inlineTags,
    required this.explicitTags,
  });

  final LocalNoteRecord record;
  final LocalNoteProjection projection;
  final String normalizedText;
  final Set<String> inlineTags;
  final Set<String> explicitTags;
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
    required Map<String, LocalNoteProjection> projections,
    required Map<String, _IndexedNoteEntry> entriesById,
  })  : _unfilteredVisible =
            List<LocalNoteRecord>.unmodifiable(unfilteredVisible),
        _eligibleEntries =
            List<_IndexedNoteEntry>.unmodifiable(eligibleEntries),
        _projections =
            Map<String, LocalNoteProjection>.unmodifiable(projections),
        _entriesById = Map<String, _IndexedNoteEntry>.unmodifiable(entriesById);

  factory LocalWorkspaceSearchIndex.empty({int snapshotRevision = 0}) =>
      LocalWorkspaceSearchIndex._(
        snapshotRevision: snapshotRevision,
        unfilteredVisible: const <LocalNoteRecord>[],
        eligibleEntries: const <_IndexedNoteEntry>[],
        projections: const <String, LocalNoteProjection>{},
        entriesById: const <String, _IndexedNoteEntry>{},
      );

  static bool _canReuseEntry(LocalNoteRecord prev, LocalNoteRecord next) {
    if (identical(prev, next)) return true;
    if (!prev.matchesPrecondition(next) ||
        prev.unsupported != next.unsupported ||
        prev.title != next.title ||
        prev.body != next.body ||
        prev.items.length != next.items.length) {
      return false;
    }
    for (var i = 0; i < prev.items.length; i++) {
      if (prev.items[i] != next.items[i]) return false;
    }
    return true;
  }

  factory LocalWorkspaceSearchIndex.fromSnapshot(
    LocalNotesSnapshot snapshot, {
    required int snapshotRevision,
    LocalWorkspaceSearchIndex? previous,
  }) {
    final visible = List<LocalNoteRecord>.of(snapshot.visibleNotes)
      ..sort(compareLocalNotes);
    final eligible = <_IndexedNoteEntry>[];
    final projections = <String, LocalNoteProjection>{};
    final entriesById = <String, _IndexedNoteEntry>{};
    final prevEntries = previous?._entriesById;
    for (final record in visible) {
      // Never index deleted, locked, or unsupported records.
      if (!record.isEditable) continue;
      final cached = prevEntries?[record.id];
      if (cached != null && _canReuseEntry(cached.record, record)) {
        final reused = identical(cached.record, record)
            ? cached
            : _IndexedNoteEntry(
                record: record,
                projection: cached.projection,
                normalizedText: cached.normalizedText,
                inlineTags: cached.inlineTags,
                explicitTags: cached.explicitTags,
              );
        projections[record.id] = reused.projection;
        entriesById[record.id] = reused;
        eligible.add(reused);
        continue;
      }
      final projection = LocalNoteProjection.fromRecord(record);
      if (projection.isReadOnly) continue;
      projections[record.id] = projection;
      final fields = <String>[
        record.title,
        ...projection.searchableLines,
      ];
      final derivedTags = extractInlineHashtags(fields);
      final explicitTags = <String>{
        for (final tag in projection.tags) normalizeLocalSearchText(tag),
      };
      final textFields = <String>[
        ...fields,
        ...projection.tags,
      ];
      final entry = _IndexedNoteEntry(
        record: record,
        projection: projection,
        normalizedText: normalizeLocalSearchText(textFields.join(' ')),
        inlineTags: derivedTags,
        explicitTags: Set<String>.unmodifiable(explicitTags),
      );
      entriesById[record.id] = entry;
      eligible.add(entry);
    }
    return LocalWorkspaceSearchIndex._(
      snapshotRevision: snapshotRevision,
      unfilteredVisible: visible,
      eligibleEntries: eligible,
      projections: projections,
      entriesById: entriesById,
    );
  }

  final int snapshotRevision;
  final List<LocalNoteRecord> _unfilteredVisible;
  final List<_IndexedNoteEntry> _eligibleEntries;
  final Map<String, LocalNoteProjection> _projections;
  final Map<String, _IndexedNoteEntry> _entriesById;

  /// Number of newly decoded notes in the last rebuild (for deterministic tests).
  int get indexedEditableCount => _eligibleEntries.length;

  /// Returns the cached display projection for an editable record (never
  /// retains image payloads or raw rich JSON).
  LocalNoteProjection? projectionFor(LocalNoteRecord record) =>
      _projections[record.id];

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
      final proj = entry.projection;
      if (query.filter == LocalNoteFilter.notes && !proj.matchesNotesFilter) {
        continue;
      }
      if (query.filter == LocalNoteFilter.todos && !proj.matchesTodosFilter) {
        continue;
      }
      if (query.pinnedOnly && !record.pinned) continue;
      if (query.importantOnly && !record.important) continue;

      if (!parsed.isEmpty) {
        var tagOk = true;
        for (final prefix in parsed.tagPrefixes) {
          if (!entry.inlineTags.any((tag) => tag.startsWith(prefix)) &&
              !entry.explicitTags.any((tag) => tag.startsWith(prefix))) {
            tagOk = false;
            break;
          }
        }
        if (tagOk) {
          for (final prefix in parsed.explicitOnlyTagPrefixes) {
            if (!entry.explicitTags.any((tag) => tag.startsWith(prefix))) {
              tagOk = false;
              break;
            }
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
