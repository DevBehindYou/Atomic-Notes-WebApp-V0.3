import 'dart:io';

import 'package:atomic_notes_webapp/theme/app_theme.dart';
import 'package:atomic_notes_webapp/theme/app_tokens.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('declares bundled local font families and license texts', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final family in const <String>[
      'Roboto',
      'BebasNeue',
      'HankenGrotesk',
      'JetBrainsMono',
    ]) {
      expect(pubspec, contains('family: $family'));
    }

    const assets = <String>[
      'assets/fonts/Roboto-Regular.ttf',
      'assets/fonts/Roboto-Medium.ttf',
      'assets/fonts/Roboto-Bold.ttf',
      'assets/fonts/Roboto-Italic.ttf',
      'assets/fonts/Roboto-BoldItalic.ttf',
      'assets/fonts/BebasNeue-Regular.ttf',
      'assets/fonts/HankenGrotesk-Regular.ttf',
      'assets/fonts/HankenGrotesk-Medium.ttf',
      'assets/fonts/HankenGrotesk-Bold.ttf',
      'assets/fonts/JetBrainsMono-Regular.ttf',
      'assets/fonts/JetBrainsMono-Medium.ttf',
      'assets/fonts/licenses/Apache-2.0-Roboto.txt',
      'assets/fonts/licenses/CC-BY-4.0-MaterialIcons.txt',
      'assets/fonts/licenses/OFL-BebasNeue.txt',
      'assets/fonts/licenses/OFL-HankenGrotesk.txt',
      'assets/fonts/licenses/OFL-JetBrainsMono.txt',
      'assets/fonts/licenses/README.md',
    ];
    for (final path in assets) {
      expect(File(path).existsSync(), isTrue, reason: 'missing $path');
      expect(File(path).lengthSync(), greaterThan(0), reason: 'empty $path');
    }
  });

  test('bootstrap overrides fontFallbackBaseUrl to same-origin path', () {
    final bootstrap = File('web/flutter_bootstrap.js').readAsStringSync();
    expect(bootstrap, contains('{{flutter_js}}'));
    expect(bootstrap, contains('{{flutter_build_config}}'));
    expect(bootstrap, contains('fontFallbackBaseUrl'));
    expect(bootstrap, contains('assets/fonts/fallback/'));
    final codeOnly = bootstrap
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');
    expect(codeOnly, isNot(contains('fonts.gstatic.com')));
    expect(codeOnly, isNot(contains('fonts.googleapis.com')));
  });

  test('theme styles wire local fallback families', () {
    final theme = AppTheme.light;
    expect(theme.textTheme.bodyMedium?.fontFamily, AppFonts.body);
    expect(
      theme.textTheme.bodyMedium?.fontFamilyFallback,
      containsAll(<String>[AppFonts.fallback, AppFonts.mono]),
    );
    expect(AppType.displayLg.fontFamily, AppFonts.display);
    expect(AppType.displayLg.fontFamilyFallback, AppFonts.fallbackChain);
    expect(AppType.labelMono.fontFamily, AppFonts.mono);
    expect(AppType.labelMono.fontFamilyFallback, contains(AppFonts.fallback));
  });
}
