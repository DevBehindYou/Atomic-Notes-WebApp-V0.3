import 'package:atomic_notes_webapp/platform/local_workspace_search.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('excludes fragments from uppercase www links', () {
    expect(extractInlineHashtags(['WWW.example.test/path/#work']), isEmpty);
  });

  test('excludes fragments from uppercase mailto links', () {
    expect(extractInlineHashtags(['MAILTO:user@example.test?subject=#work']),
        isEmpty);
  });

  for (final separator in ['\u2003', '\u2028', '\u202f']) {
    final code = separator.codeUnitAt(0).toRadixString(16);
    test('preserves a real hashtag after U+$code', () {
      expect(
        extractInlineHashtags(['https://example.test/guide/#fragment${separator}#work']),
        {'work'},
      );
    });
  }
}
