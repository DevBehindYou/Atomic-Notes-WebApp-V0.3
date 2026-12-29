import 'package:flutter/material.dart';
import 'app_tokens.dart';

/// Same semantic roles as the Android revamp. Orange fills carry dark text.
abstract final class AppTheme {
  static final light = _build(AtomicColors.light);
  static final dark = _build(AtomicColors.dark);

  static ThemeData _build(AtomicColors c) {
    final scheme = ColorScheme(
      brightness: c.brightness,
      primary: c.accentText,
      onPrimary: c.isDark ? c.onAccent : c.surface,
      primaryContainer: c.accent,
      onPrimaryContainer: c.onAccent,
      secondary: c.inverseSurface,
      onSecondary: c.onInverse,
      secondaryContainer: c.badge,
      onSecondaryContainer: c.textPrimary,
      error: c.dangerText,
      onError: c.isDark ? c.onAccent : c.surface,
      surface: c.surface,
      onSurface: c.textPrimary,
      onSurfaceVariant: c.textSecondary,
      surfaceContainerLow: c.surface,
      surfaceContainer: c.surfaceInset,
      surfaceContainerHighest: c.badge,
      surfaceContainerHigh: c.surfaceRaised,
      surfaceContainerLowest: c.canvas,
      outline: c.outlineStrong,
      outlineVariant: c.outline,
      inverseSurface: c.inverseSurface,
      onInverseSurface: c.onInverse,
      surfaceTint: Colors.transparent,
      scrim: c.scrim,
      shadow: c.floatingShadow,
    );
    final base = ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        extensions: [c],
        fontFamily: AppFonts.body,
        fontFamilyFallback: AppFonts.fallbackChain,
        scaffoldBackgroundColor: c.canvas,
        dividerColor: c.outline,
        focusColor: c.accentText.withValues(alpha: 0.14),
        hoverColor: c.textPrimary.withValues(alpha: 0.06));
    const card = RoundedRectangleBorder(borderRadius: AppRadius.std);
    final focus = WidgetStateProperty.resolveWith<BorderSide?>((s) =>
        s.contains(WidgetState.focused)
            ? BorderSide(color: c.focus, width: 2.5)
            : null);
    final primary = FilledButton.styleFrom(
            backgroundColor: c.accent,
            foregroundColor: c.onAccent,
            disabledBackgroundColor: c.badge,
            disabledForegroundColor: c.textSecondary,
            minimumSize: const Size(48, 48),
            textStyle: AppType.bodyMedium15,
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 18),
            shape: const StadiumBorder(),
            elevation: 0)
        .copyWith(side: focus);
    final outline = OutlinedButton.styleFrom(
            foregroundColor: c.textPrimary,
            minimumSize: const Size(48, 48),
            textStyle: AppType.label,
            shape: const StadiumBorder())
        .copyWith(
            side: WidgetStateProperty.resolveWith(
                (s) => focus.resolve(s) ?? BorderSide(color: c.outlineStrong)));
    final input = OutlineInputBorder(
        borderRadius: AppRadius.md,
        borderSide: BorderSide(color: c.outlineStrong));
    return base.copyWith(
      textTheme: base.textTheme
          .copyWith(
              displaySmall: AppType.headlineLg,
              headlineMedium: AppType.headlineMd,
              titleLarge: AppType.headlineSm,
              bodyMedium: AppType.bodyMd,
              bodySmall: AppType.bodySm)
          .apply(bodyColor: c.textPrimary, displayColor: c.textPrimary),
      appBarTheme: AppBarTheme(
          backgroundColor: c.canvas,
          foregroundColor: c.textPrimary,
          elevation: 0,
          scrolledUnderElevation: 0),
      cardTheme: CardThemeData(
          color: c.surface, elevation: 0, shape: card, margin: EdgeInsets.zero),
      dialogTheme: DialogThemeData(backgroundColor: c.surface, shape: card),
      popupMenuTheme: PopupMenuThemeData(color: c.surfaceRaised, shape: card),
      textSelectionTheme: TextSelectionThemeData(
          cursorColor: c.accentText,
          selectionColor: c.selection,
          selectionHandleColor: c.accentText),
      inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: c.surface,
          hintStyle: AppType.bodyMd.copyWith(color: c.textSecondary),
          border: input,
          enabledBorder: input,
          focusedBorder: input.copyWith(
              borderSide: BorderSide(color: c.accentText, width: 2.5))),
      filledButtonTheme: FilledButtonThemeData(style: primary),
      elevatedButtonTheme: ElevatedButtonThemeData(style: primary),
      outlinedButtonTheme: OutlinedButtonThemeData(style: outline),
      textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(minimumSize: const Size(48, 48))
              .copyWith(side: focus)),
      iconButtonTheme: IconButtonThemeData(
          style: IconButton.styleFrom(
                  minimumSize: const Size.square(48),
                  foregroundColor: c.textPrimary,
                  focusColor: base.focusColor)
              .copyWith(side: focus)),
      chipTheme: base.chipTheme
          .copyWith(shape: const StadiumBorder(), labelStyle: AppType.label),
      switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.selected) ? c.onAccent : null),
          trackColor: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.selected) ? c.accent : null)),
    );
  }
}
