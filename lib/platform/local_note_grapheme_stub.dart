/// Pure-Dart extended grapheme cluster counter fallback for non-Flutter CLI
/// tools (e.g. standalone `dart compile js` probes where `dart.library.ui` is
/// unavailable). Flutter VM and Web builds always select
/// `local_note_grapheme_flutter.dart` (`String.characters.length`).
int platformCountLocalGraphemes(String value) {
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
    (r >= 0x0591 && r <= 0x05c7) || // Hebrew marks
    (r >= 0x0610 && r <= 0x061a) || // Arabic marks
    (r >= 0x064b && r <= 0x065f) || // Arabic harakat
    r == 0x0670 || // Arabic superscript alef
    (r >= 0x0900 && r <= 0x0903) || // Devanagari signs (incl. anusvara 0x0902)
    (r >= 0x093a && r <= 0x094f) || // Devanagari vowel signs & virama
    (r >= 0x0951 && r <= 0x0957) || // Devanagari stress & vowel signs
    (r >= 0x0962 && r <= 0x0963) || // Devanagari vowel signs
    (r >= 0x0981 && r <= 0x0983) || // Bengali signs
    (r >= 0x09bc && r <= 0x09cd) || // Bengali nukta & vowel signs
    r == 0x09d7 ||
    (r >= 0x0a01 && r <= 0x0a03) || // Gurmukhi signs
    (r >= 0x0a3c && r <= 0x0a4d) ||
    (r >= 0x0a81 && r <= 0x0a83) || // Gujarati signs
    (r >= 0x0abc && r <= 0x0acd) ||
    (r >= 0x0b01 && r <= 0x0b03) || // Oriya signs
    (r >= 0x0b3c && r <= 0x0b4d) ||
    (r >= 0x0b82 && r <= 0x0b83) || // Tamil signs
    (r >= 0x0bbe && r <= 0x0bcd) ||
    (r >= 0x0c00 && r <= 0x0c04) || // Telugu signs
    (r >= 0x0c3e && r <= 0x0c4d) ||
    (r >= 0x0c81 && r <= 0x0c83) || // Kannada signs
    (r >= 0x0cbc && r <= 0x0ccd) ||
    (r >= 0x0d00 && r <= 0x0d03) || // Malayalam signs
    (r >= 0x0d3b && r <= 0x0d4d) ||
    r == 0x0e31 || // Thai combining marks
    (r >= 0x0e34 && r <= 0x0e3a) ||
    (r >= 0x0e47 && r <= 0x0e4e) ||
    (r >= 0x1ab0 && r <= 0x1aff) ||
    (r >= 0x1dc0 && r <= 0x1dff) ||
    (r >= 0x20d0 && r <= 0x20ff) ||
    (r >= 0xfe20 && r <= 0xfe2f);
