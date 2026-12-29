import 'dart:io';

import 'package:atomic_notes_webapp/theme/app_theme.dart';
import 'package:atomic_notes_webapp/theme/app_tokens.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('declares bundled local font families and license texts', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final family in const <String>[
      'Roboto',
      'Figtree',
      'BebasNeue',
      'HankenGrotesk',
      'JetBrainsMono',
      'NotoSansDevanagari',
      'NotoColorEmoji',
      'AtomicVariationSelectors',
    ]) {
      expect(pubspec, contains('family: $family'));
    }

    final assets = <String>[
      'assets/fonts/Figtree-OFL.txt',
      for (final weight in [
        'Light',
        'Regular',
        'Medium',
        'SemiBold',
        'Bold',
        'Italic'
      ])
        'assets/fonts/Figtree-$weight.ttf',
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
      'assets/fonts/NotoSansDevanagari.ttf',
      'assets/fonts/NotoColorEmoji-COLRv1-noflags.ttf',
      'assets/fonts/AtomicVariationSelectors.ttf',
      'tool/generate_variation_selectors_font.py',
      'assets/fonts/licenses/Apache-2.0-Roboto.txt',
      'assets/fonts/licenses/CC-BY-4.0-MaterialIcons.txt',
      'assets/fonts/licenses/OFL-BebasNeue.txt',
      'assets/fonts/licenses/OFL-HankenGrotesk.txt',
      'assets/fonts/licenses/OFL-JetBrainsMono.txt',
      'assets/fonts/licenses/OFL-NotoSansDevanagari.txt',
      'assets/fonts/licenses/OFL-NotoColorEmoji.txt',
      'assets/fonts/licenses/README.md',
    ];
    for (final path in assets) {
      expect(File(path).existsSync(), isTrue, reason: 'missing $path');
      expect(File(path).lengthSync(), greaterThan(0), reason: 'empty $path');
    }
  });

  test('bootstrap pins local CanvasKit, fallback base, and retry cooldown', () {
    final bootstrap = File('web/flutter_bootstrap.js').readAsStringSync();
    expect(bootstrap, contains('{{flutter_js}}'));
    expect(bootstrap, contains('{{flutter_build_config}}'));
    expect(bootstrap, contains('canvasKitBaseUrl'));
    expect(bootstrap, contains('canvaskit/'));
    expect(bootstrap, contains('fontFallbackBaseUrl'));
    expect(bootstrap, contains('assets/fonts/fallback/'));
    expect(bootstrap, contains('FALLBACK_RETRY_COOLDOWN_MS'));
    expect(bootstrap, contains('failedFallbackUntil'));
    expect(bootstrap, contains('new URL(candidate, document.baseURI)'));
    final codeOnly = bootstrap
        .split('\n')
        .where((line) => !line.trimLeft().startsWith('//'))
        .join('\n');
    expect(codeOnly, isNot(contains('fonts.gstatic.com')));
    expect(codeOnly, isNot(contains('fonts.googleapis.com')));
    expect(codeOnly, isNot(contains('www.gstatic.com')));
  });

  test('theme styles wire local fallback families including Hindi and emoji',
      () {
    final theme = AppTheme.light;
    expect(theme.textTheme.bodyMedium?.fontFamily, AppFonts.body);
    expect(
      theme.textTheme.bodyMedium?.fontFamilyFallback,
      containsAll(<String>[
        AppFonts.fallback,
        AppFonts.devanagari,
        AppFonts.emoji,
        AppFonts.mono,
      ]),
    );
    expect(
      AppFonts.fallbackChain.indexOf(AppFonts.emoji),
      lessThan(AppFonts.fallbackChain.indexOf(AppFonts.mono)),
    );
    expect(AppFonts.fallbackChain.last, AppFonts.variationSelectors);
    expect(AppFonts.monoFallbackChain.last, AppFonts.variationSelectors);
    expect(AppType.displayLg.fontFamily, AppFonts.display);
    expect(AppType.displayLg.fontFamilyFallback, AppFonts.fallbackChain);
    expect(AppType.labelMono.fontFamily, AppFonts.mono);
    expect(
      AppType.labelMono.fontFamilyFallback,
      containsAll(<String>[
        AppFonts.fallback,
        AppFonts.devanagari,
        AppFonts.emoji,
      ]),
    );
  });
}
