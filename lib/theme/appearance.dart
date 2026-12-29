import 'package:flutter/material.dart';
import 'app_theme.dart';
import 'app_tokens.dart';
import 'appearance_io.dart' if (dart.library.js_interop) 'appearance_web.dart'
    as preferences;

class AtomicWebApp extends StatefulWidget {
  const AtomicWebApp({required this.home, required this.title, super.key});
  final Widget home;
  final String title;
  @override
  State<AtomicWebApp> createState() => _AtomicWebAppState();
}

class _AtomicWebAppState extends State<AtomicWebApp> {
  late ThemeMode mode = switch (preferences.readMode()) {
    'dark' => ThemeMode.dark,
    'light' => ThemeMode.light,
    _ => ThemeMode.system,
  };
  bool temporary = false;
  void change(ThemeMode value) {
    setState(() {
      mode = value;
      temporary = !preferences.saveMode(value.name);
    });
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: widget.title,
        debugShowCheckedModeBanner: false,
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        themeMode: mode,
        themeAnimationDuration: Duration.zero,
        home: widget.home,
      );
}

Future<void> showAppearance(BuildContext context) => showDialog<void>(
    context: context, builder: (context) => const _AppearanceSettings());

class AppearanceButton extends StatelessWidget {
  const AppearanceButton({super.key});
  @override
  Widget build(BuildContext context) => IconButton(
      tooltip: 'Settings',
      icon: const Icon(Icons.settings_outlined),
      onPressed: () => showAppearance(context));
}

class _AppearanceSettings extends StatelessWidget {
  const _AppearanceSettings();
  @override
  Widget build(BuildContext context) {
    final settings = context.findAncestorStateOfType<_AtomicWebAppState>()!;
    // Listen to inherited brightness even when the chosen mode follows the OS.
    final colors = context.colors;
    return StatefulBuilder(
        builder: (context, refresh) => AlertDialog(
              scrollable: true,
              title: const Text('Appearance'),
              content: SizedBox(
                  width: 340,
                  child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final item in const [
                          (
                            ThemeMode.system,
                            'System',
                            Icons.brightness_auto_outlined
                          ),
                          (ThemeMode.light, 'Light', Icons.light_mode_outlined),
                          (ThemeMode.dark, 'Dark', Icons.dark_mode_outlined)
                        ])
                          ListTile(
                              shape: const RoundedRectangleBorder(
                                  borderRadius: AppRadius.md),
                              selected: settings.mode == item.$1,
                              selectedTileColor: colors.surfaceInset,
                              leading: Icon(item.$3),
                              title: Text(item.$2),
                              trailing: settings.mode == item.$1
                                  ? const Icon(Icons.check)
                                  : null,
                              onTap: () {
                                settings.change(item.$1);
                                refresh(() {});
                              }),
                        const SizedBox(height: 16),
                        Text(
                            settings.temporary
                                ? 'This preference only lasts until reload.'
                                : 'Applies to this browser. System follows your device.',
                            style: AppType.bodySm
                                .copyWith(color: colors.textSecondary)),
                      ])),
              actions: [
                FilledButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Done'))
              ],
            ));
  }
}
