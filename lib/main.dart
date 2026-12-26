import 'package:flutter/widgets.dart';

import 'platform/browser_entry.dart';

Future<void> main() async {
  const workspaceEnabled = bool.fromEnvironment('ATOMIC_WEB_WORKSPACE');
  const offlineWorkspaceEnabled =
      bool.fromEnvironment('ATOMIC_WEB_OFFLINE_WORKSPACE');
  runApp(
    selectBrowserEntry(
      workspaceEnabled: workspaceEnabled,
      offlineWorkspaceEnabled: offlineWorkspaceEnabled,
    ),
  );
}
