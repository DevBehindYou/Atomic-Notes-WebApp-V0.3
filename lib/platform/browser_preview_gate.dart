import 'package:flutter/material.dart';
import '../theme/app_theme.dart';
import '../theme/app_tokens.dart';
import '../theme/editorial.dart';

/// No profile, settings storage or gateway is opened by the gated build.
class BrowserPreviewGate extends StatelessWidget {
  const BrowserPreviewGate({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      home: const Scaffold(
          body: SafeArea(
              child: Center(
                  child: SingleChildScrollView(
                      padding: EdgeInsets.all(AppSpace.lg),
                      child: ConstrainedPreview())))));
}

class ConstrainedPreview extends StatelessWidget {
  const ConstrainedPreview({super.key});
  @override
  Widget build(BuildContext context) => ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: const EditorialModule(
          padding: EdgeInsets.all(32),
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                MascotStage(),
                SizedBox(height: 24),
                EditorialHeading('Atomic Notes', style: AppType.headlineLg),
                SizedBox(height: 16),
                DataChip('WebApp in development', active: true),
                SizedBox(height: 16),
                Text(
                    'This preview cannot open, edit or sync notes. '
                    'Sign-in and local storage are not enabled. '
                    'Continue using the Android app for your existing notes.',
                    style: AppType.bodyMd),
              ])));
}
