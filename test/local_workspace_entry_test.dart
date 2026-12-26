import 'package:atomic_notes_webapp/platform/browser_entry.dart';
import 'package:atomic_notes_webapp/platform/browser_preview_gate.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('default flags select BrowserPreviewGate', () {
    expect(
      selectBrowserEntry(
        workspaceEnabled: false,
        offlineWorkspaceEnabled: false,
      ),
      isA<BrowserPreviewGate>(),
    );
  });

  test('offline opt-in selects LocalWorkspaceApp', () {
    expect(
      selectBrowserEntry(
        workspaceEnabled: false,
        offlineWorkspaceEnabled: true,
      ),
      isA<LocalWorkspaceApp>(),
    );
  });

  test('existing workspace flag preserves non-offline guarded entry', () {
    final entry = selectBrowserEntry(
      workspaceEnabled: true,
      offlineWorkspaceEnabled: false,
    );
    expect(entry, isNot(isA<LocalWorkspaceApp>()));
  });

  test('conflicting flags fail closed to BrowserPreviewGate', () {
    expect(
      selectBrowserEntry(
        workspaceEnabled: true,
        offlineWorkspaceEnabled: true,
      ),
      isA<BrowserPreviewGate>(),
    );
  });

  test('reserved local namespace is non-UUID and distinct from account IDs',
      () {
    final uuidPattern = RegExp(
      r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$',
    );
    expect(uuidPattern.hasMatch(kLocalWorkspaceOwner), isFalse);
    expect(kLocalWorkspaceOwner.length, lessThanOrEqualTo(128));
    expect(kLocalWorkspaceEpoch, 1);
  });
}
