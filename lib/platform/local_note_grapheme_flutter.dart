import 'package:flutter/widgets.dart' show StringCharacters;

/// Exact Unicode UAX #29 extended grapheme cluster count via Flutter's bundled
/// `characters` package, matching Atomic Notes App `35b32609`.
int platformCountLocalGraphemes(String value) => value.characters.length;
