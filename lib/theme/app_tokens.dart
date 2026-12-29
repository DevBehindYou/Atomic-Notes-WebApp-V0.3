import 'package:flutter/widgets.dart';
import 'atomic_colors.dart';
export 'atomic_colors.dart';

/// Light reference colors for contrast tests. Widgets read context.colors.
abstract final class AppColors {
  static const paper = AtomicPalette.gray50;
  static const signal = AtomicPalette.orange700;
  static const slateData = AtomicPalette.gray600;
}

/// 8px base unit. Use these instead of arbitrary numbers so vertical rhythm
/// stays consistent across screens.
class AppSpace {
  AppSpace._();

  static const double unit = 8;

  static const double xs = 4;
  static const double sm = 8;
  static const double md = 16;
  static const double lg = 24;
  static const double xl = 32;
  static const double xxl = 48;

  /// Outer page margin on phones.
  static const double screenMargin = 20;

  /// Internal padding for a bento module.
  static const double modulePadding = 20;
}

abstract final class AppRadius {
  static const sm = BorderRadius.all(Radius.circular(14));
  static const std = BorderRadius.all(Radius.circular(26));
  static const md = BorderRadius.all(Radius.circular(20));
  static const lg = BorderRadius.all(Radius.circular(32));
  static const chip = BorderRadius.all(Radius.circular(999));
}

abstract final class AppStroke {
  static const rule = 1.0;
  static const hairline = 1.5;
  static const offset = 2.0;
}

class AppFonts {
  AppFonts._();

  static const String display = 'Figtree';
  static const String body = 'Figtree';
  static const String mono = 'JetBrainsMono';
  static const String fallback = 'Roboto';
  static const String devanagari = 'NotoSansDevanagari';
  static const String emoji = 'NotoColorEmoji';
  static const String variationSelectors = 'AtomicVariationSelectors';
  static const monoFallbackChain = [
    fallback,
    devanagari,
    emoji,
    variationSelectors
  ];
  static const List<String> fallbackChain = <String>[
    fallback,
    devanagari,
    emoji,
    mono,
    variationSelectors,
  ];
}

abstract final class AppType {
  static const displayLg = headlineLg;
  static const headlineLg = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 40,
      fontWeight: FontWeight.w300,
      height: 1.1);
  static const headlineMd = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 32,
      fontWeight: FontWeight.w300,
      height: 1.15);
  static const headlineSm = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 24,
      fontWeight: FontWeight.w500,
      height: 1.2);
  static const bodyMd = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 16,
      fontWeight: FontWeight.w400,
      height: 1.45);
  static const bodySm = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 14,
      fontWeight: FontWeight.w400,
      height: 1.4);
  static const bodyMedium15 = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 17,
      fontWeight: FontWeight.w600,
      height: 1.3);
  static const label = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 14,
      fontWeight: FontWeight.w500);
  static const labelMono = TextStyle(
      fontFamily: AppFonts.mono,
      fontFamilyFallback: AppFonts.monoFallbackChain,
      fontSize: 14,
      fontWeight: FontWeight.w500,
      height: 1.35);
  static const labelMonoSm = TextStyle(
      fontFamily: AppFonts.body,
      fontFamilyFallback: AppFonts.fallbackChain,
      fontSize: 12,
      fontWeight: FontWeight.w500,
      height: 1.35);
}
