import 'package:flutter/widgets.dart';

import 'local_note_document.dart';

/// Exact extended grapheme cluster count using Flutter's bundled `characters`.
int countLocalGraphemes(String value) => value.characters.length;

/// Rich text controller matching Atomic Notes App `35b32609`
/// `lib/editor/rich_text_controller.dart`.
///
/// Rich styles use the same UTF-16 offsets as Flutter text selections. Every
/// grapheme cluster carries one style so a style boundary never splits what the
/// reader sees as a single character.
class LocalRichNoteController extends TextEditingController {
  LocalRichNoteController({
    String text = '',
    List<LocalStyleRun> styles = const <LocalStyleRun>[],
  }) : super(text: text) {
    _applyInitialStyles(text, styles);
  }

  List<int> _flags = <int>[];
  int? _typingFlags;
  List<LocalStyleRun>? _cachedStyles;

  void _applyInitialStyles(String text, List<LocalStyleRun> styles) {
    _cachedStyles = null;
    _flags = List<int>.filled(text.length, 0, growable: true);
    for (final run in styles) {
      if (run.end <= run.start) continue;
      final start = _boundaryStart(text, run.start.clamp(0, text.length));
      final end = _boundaryEnd(text, run.end.clamp(0, text.length));
      for (var i = start; i < end; i++) {
        _flags[i] |= run.flags & LocalNoteTextStyle.all;
      }
    }
  }

  /// Replaces text, styles, and selection atomically (for split/join/undo).
  void replaceContent({
    required String text,
    required List<LocalStyleRun> styles,
    required TextSelection selection,
  }) {
    _typingFlags = null;
    _applyInitialStyles(text, styles);
    super.value = TextEditingValue(
      text: text,
      selection: selection,
      composing: TextRange.empty,
    );
  }

  /// Disjoint, sorted, nonempty runs; adjacent identical styles are merged.
  /// Cached until text or style flags mutate so selection/caret moves do not
  /// rescan the full block buffer.
  List<LocalStyleRun> get styles {
    final cached = _cachedStyles;
    if (cached != null) return cached;
    final result = <LocalStyleRun>[];
    var start = 0;
    while (start < _flags.length) {
      final flags = _flags[start];
      var end = start + 1;
      while (end < _flags.length && _flags[end] == flags) {
        end++;
      }
      if (flags != 0) result.add(LocalStyleRun(start, end, flags));
      start = end;
    }
    return _cachedStyles = List<LocalStyleRun>.unmodifiable(result);
  }

  void toggleStyle(int flag) {
    if (flag <= 0 ||
        (flag & ~LocalNoteTextStyle.all) != 0 ||
        !selection.isValid) {
      return;
    }
    final range = _styleRange(flag);
    if (range.isCollapsed) {
      _typingFlags = (_typingFlags ?? _flagsAtCaret(range.start)) ^ flag;
    } else {
      final remove = _contains(range, flag);
      for (var i = range.start; i < range.end; i++) {
        _flags[i] = remove ? (_flags[i] & ~flag) : (_flags[i] | flag);
      }
      _typingFlags = null;
      _cachedStyles = null;
    }
    // Styling must not change the selection or reset an IME composing range.
    notifyListeners();
  }

  bool hasStyle(int flag) {
    if (!selection.isValid) return false;
    final range = _styleRange(flag);
    return range.isCollapsed
        ? ((_typingFlags ?? _flagsAtCaret(range.start)) & flag) == flag
        : _contains(range, flag);
  }

  bool _contains(TextRange range, int flag) {
    for (var i = range.start; i < range.end; i++) {
      if ((_flags[i] & flag) != flag) return false;
    }
    return true;
  }

  TextRange _styleRange(int flag) {
    var start = selection.start.clamp(0, text.length);
    var end = selection.end.clamp(0, text.length);
    if (flag == LocalNoteTextStyle.heading) {
      start = start == 0 ? 0 : text.lastIndexOf('\n', start - 1) + 1;
      final last = end > selection.start ? end - 1 : end;
      final newline = text.indexOf('\n', last);
      end = newline < 0 ? text.length : newline;
    }
    return TextRange(
      start: _boundaryStart(text, start),
      end: _boundaryEnd(text, end),
    );
  }

  int _flagsAtCaret(int offset) {
    if (_flags.isEmpty) return 0;
    final at = offset.clamp(0, _flags.length);
    final paragraphStart = at == 0 || text.codeUnitAt(at - 1) == _newline;
    if (paragraphStart &&
        at < _flags.length &&
        text.codeUnitAt(at) != _newline) {
      return _flags[at];
    }
    return _flags[at == 0 ? 0 : at - 1];
  }

  static const int _newline = 0x0a;

  @override
  set value(TextEditingValue next) {
    final old = value;
    if (old.text != next.text) {
      final change = _changeRange(old, next);
      final inserted =
          next.text.length - (old.text.length - change.end + change.start);
      final inherit = _typingFlags ??
          (change.start < change.end
              ? _flags[change.start]
              : _flagsAtCaret(change.start));
      _flags.replaceRange(
        change.start,
        change.end,
        List<int>.filled(inserted, inherit),
      );
      _unifyClusters(next.text, change.start, change.start + inserted);
      _cachedStyles = null;
    } else if (old.selection != next.selection) {
      _typingFlags = null;
    }
    super.value = next;
  }

  static TextRange _changeRange(TextEditingValue old, TextEditingValue next) {
    final before = old.text;
    final after = next.text;
    bool matches(int start, int end) =>
        start >= 0 &&
        end >= start &&
        end <= before.length &&
        after.length >= before.length - end + start &&
        after.startsWith(before.substring(0, start)) &&
        after.endsWith(before.substring(end));
    if (old.selection.isValid) {
      var start = old.selection.start;
      var end = old.selection.end;
      final removed = before.length - after.length;
      if (old.selection.isCollapsed && removed > 0) {
        if (next.selection.isValid &&
            next.selection.extentOffset == start - removed) {
          start -= removed;
        } else {
          end += removed;
        }
      }
      if (matches(start, end)) {
        return TextRange(
          start: _boundaryStart(before, start),
          end: _boundaryEnd(before, end),
        );
      }
    }
    var start = 0;
    while (start < before.length &&
        start < after.length &&
        before.codeUnitAt(start) == after.codeUnitAt(start)) {
      start++;
    }
    start = _boundaryStart(before, start);
    start = _boundaryStart(after, start);
    var end = before.length;
    var afterEnd = after.length;
    while (end > start &&
        afterEnd > start &&
        before.codeUnitAt(end - 1) == after.codeUnitAt(afterEnd - 1)) {
      end--;
      afterEnd--;
    }
    end = _boundaryEnd(before, end);
    return TextRange(start: start, end: end);
  }

  void _unifyClusters(String text, int start, int end) {
    if (text.isEmpty) return;
    var from = _boundaryStart(text, start.clamp(0, text.length));
    var to = _boundaryEnd(text, end.clamp(0, text.length));
    while (from >= 2 && _isRegionalIndicator(text, from - 2)) {
      from -= 2;
    }
    while (to + 2 <= text.length && _isRegionalIndicator(text, to)) {
      to += 2;
    }
    from = _boundaryStart(text, from);
    to = _boundaryEnd(text, to);
    final clusters = CharacterRange.at(text, from, to);
    var offset = clusters.stringBeforeLength;
    for (final cluster in clusters.current.characters) {
      final clusterEnd = offset + cluster.length;
      if (cluster.length > 1) {
        var flags = 0;
        for (var i = offset; i < clusterEnd; i++) {
          flags |= _flags[i];
        }
        _flags.fillRange(offset, clusterEnd, flags);
      }
      offset = clusterEnd;
    }
  }

  static bool _isRegionalIndicator(String text, int offset) =>
      offset + 1 < text.length &&
      text.codeUnitAt(offset) == 0xd83c &&
      text.codeUnitAt(offset + 1) >= 0xdde6 &&
      text.codeUnitAt(offset + 1) <= 0xddff;

  static int _boundaryStart(String text, int offset) => text.isEmpty
      ? 0
      : CharacterRange.at(text, offset.clamp(0, text.length))
          .stringBeforeLength;

  static int _boundaryEnd(String text, int offset) {
    if (text.isEmpty) return 0;
    final range = CharacterRange.at(text, offset.clamp(0, text.length));
    return range.stringBeforeLength + range.current.length;
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final composing = value.composing;
    final showComposing =
        withComposing && value.isComposingRangeValid && !composing.isCollapsed;
    bool isComposing(int i) =>
        showComposing && i >= composing.start && i < composing.end;
    final spans = <TextSpan>[];
    var start = 0;
    while (start < text.length) {
      final flags = _flags[start];
      final compose = isComposing(start);
      var end = start + 1;
      while (end < text.length &&
          _flags[end] == flags &&
          isComposing(end) == compose) {
        end++;
      }
      final decorations = <TextDecoration>[
        if (style?.decoration != null) style!.decoration!,
        if ((flags & LocalNoteTextStyle.underline) != 0 || compose)
          TextDecoration.underline,
        if ((flags & LocalNoteTextStyle.strike) != 0)
          TextDecoration.lineThrough,
      ];
      final heading = (flags & LocalNoteTextStyle.heading) != 0;
      spans.add(
        TextSpan(
          text: text.substring(start, end),
          style: (style ?? const TextStyle()).copyWith(
            fontWeight: (flags & LocalNoteTextStyle.bold) != 0 || heading
                ? FontWeight.bold
                : style?.fontWeight,
            fontStyle: (flags & LocalNoteTextStyle.italic) != 0
                ? FontStyle.italic
                : style?.fontStyle,
            fontSize:
                heading ? (style?.fontSize ?? 14) * 1.25 : style?.fontSize,
            decoration: decorations.isEmpty
                ? null
                : TextDecoration.combine(decorations),
          ),
        ),
      );
      start = end;
    }
    return TextSpan(style: style, children: spans);
  }
}
