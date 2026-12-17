import 'package:flutter/widgets.dart';
import 'platform/browser_preview_gate.dart';
import 'platform/browser_workspace.dart';

Future<void> main() async {
  const enabled = bool.fromEnvironment('ATOMIC_WEB_WORKSPACE');
  runApp(enabled ? browserWorkspace() : const BrowserPreviewGate());
}
