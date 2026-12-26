import 'package:flutter/widgets.dart';

import 'browser_preview_gate.dart';
import 'browser_workspace.dart';
import 'local_workspace_view.dart';

/// Selects the compiled browser entry point from explicit build flags.
///
/// - Default (neither flag set): [BrowserPreviewGate]
/// - `ATOMIC_WEB_WORKSPACE=true` only: existing guarded [browserWorkspace]
/// - `ATOMIC_WEB_OFFLINE_WORKSPACE=true` only: device-local [LocalWorkspaceApp]
/// - Both flags set together: fails closed to [BrowserPreviewGate]
Widget selectBrowserEntry({
  required bool workspaceEnabled,
  required bool offlineWorkspaceEnabled,
}) {
  if (workspaceEnabled && offlineWorkspaceEnabled) {
    return const BrowserPreviewGate();
  }
  if (offlineWorkspaceEnabled) {
    return const LocalWorkspaceApp();
  }
  if (workspaceEnabled) {
    return browserWorkspace();
  }
  return const BrowserPreviewGate();
}
