import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Intent to save the currently open local note through the editor's
/// validation and in-flight guards.
class SaveLocalNoteIntent extends Intent {
  const SaveLocalNoteIntent();
}

/// Intent to close the currently open editor (or cancel its interaction)
/// through the dirty-draft confirmation guard.
class CloseLocalWorkspaceIntent extends Intent {
  const CloseLocalWorkspaceIntent();
}

/// Relative movement targets for list-scoped arrow/home/end keyboard traversal.
enum LocalNoteListMove { previous, next, first, last }

/// Intent to move keyboard focus between editable note rows inside the list.
class MoveLocalNoteFocusIntent extends Intent {
  const MoveLocalNoteFocusIntent(this.move);

  final LocalNoteListMove move;
}

/// Pure metadata describing one documented keyboard shortcut entry.
class LocalShortcutBinding {
  const LocalShortcutBinding({
    required this.scope,
    required this.keys,
    required this.macKeys,
    required this.action,
  });

  final String scope;
  final String keys;
  final String macKeys;
  final String action;
}

/// Returns true when the given [platform] uses Command (`meta`) rather than
/// Control for the editor save accelerator.
bool localWorkspaceUsesMeta(TargetPlatform platform) =>
    platform == TargetPlatform.macOS;

/// Builds the editor-only save shortcut activator (`Ctrl+Enter` on
/// Windows/Linux, `Cmd+Enter` on macOS).
///
/// Key repeat events are excluded so holding the chord cannot submit twice.
Map<ShortcutActivator, Intent> buildLocalEditorShortcuts(
  TargetPlatform platform,
) {
  final useMeta = localWorkspaceUsesMeta(platform);
  return <ShortcutActivator, Intent>{
    SingleActivator(
      LogicalKeyboardKey.enter,
      control: !useMeta,
      meta: useMeta,
      includeRepeats: false,
    ): const SaveLocalNoteIntent(),
    const SingleActivator(
      LogicalKeyboardKey.escape,
      includeRepeats: false,
    ): const CloseLocalWorkspaceIntent(),
  };
}

/// Intent to toggle an inline formatting style inside the active text block.
class ToggleLocalStyleIntent extends Intent {
  const ToggleLocalStyleIntent(this.flag);

  final int flag;
}

/// Builds note-editor formatting shortcuts (`Ctrl+B/I/U` or `Cmd+B/I/U`).
/// Leaves browser shortcuts (Find, Tabs, Reload, Zoom, Clipboard, Undo) intact.
Map<ShortcutActivator, Intent> buildLocalFormatShortcuts(
  TargetPlatform platform,
) {
  final useMeta = localWorkspaceUsesMeta(platform);
  return <ShortcutActivator, Intent>{
    SingleActivator(
      LogicalKeyboardKey.keyB,
      control: !useMeta,
      meta: useMeta,
      includeRepeats: false,
    ): const ToggleLocalStyleIntent(1),
    SingleActivator(
      LogicalKeyboardKey.keyI,
      control: !useMeta,
      meta: useMeta,
      includeRepeats: false,
    ): const ToggleLocalStyleIntent(2),
    SingleActivator(
      LogicalKeyboardKey.keyU,
      control: !useMeta,
      meta: useMeta,
      includeRepeats: false,
    ): const ToggleLocalStyleIntent(4),
  };
}

/// Builds note-list-scoped navigation bindings. Kept outside text fields so
/// caret movement and page scrolling remain untouched everywhere else.
Map<ShortcutActivator, Intent> buildLocalNoteListShortcuts() {
  return const <ShortcutActivator, Intent>{
    SingleActivator(LogicalKeyboardKey.arrowDown):
        MoveLocalNoteFocusIntent(LocalNoteListMove.next),
    SingleActivator(LogicalKeyboardKey.arrowUp):
        MoveLocalNoteFocusIntent(LocalNoteListMove.previous),
    SingleActivator(LogicalKeyboardKey.home):
        MoveLocalNoteFocusIntent(LocalNoteListMove.first),
    SingleActivator(LogicalKeyboardKey.end):
        MoveLocalNoteFocusIntent(LocalNoteListMove.last),
  };
}

/// Returns true when any supplied [TextEditingController] has an active IME
/// composition range. Save accelerators must stay out of composition commits.
bool hasActiveTextComposition(Iterable<TextEditingController> controllers) {
  for (final controller in controllers) {
    final composing = controller.value.composing;
    if (composing.isValid && !composing.isCollapsed) {
      return true;
    }
  }
  return false;
}

/// Canonical discoverable shortcut table shown in the help dialog and docs.
const List<LocalShortcutBinding> kLocalWorkspaceShortcuts =
    <LocalShortcutBinding>[
  LocalShortcutBinding(
    scope: 'Workspace',
    keys: 'Tab / Shift+Tab',
    macKeys: 'Tab / Shift+Tab',
    action: 'Move focus across header, create actions, list, and editor',
  ),
  LocalShortcutBinding(
    scope: 'Buttons / note row',
    keys: 'Enter or Space',
    macKeys: 'Enter or Space',
    action: 'Activate the focused control or open the focused note',
  ),
  LocalShortcutBinding(
    scope: 'Note list',
    keys: 'ArrowUp / ArrowDown',
    macKeys: 'ArrowUp / ArrowDown',
    action: 'Move between editable notes (skips locked and read-only rows)',
  ),
  LocalShortcutBinding(
    scope: 'Note list',
    keys: 'Home / End',
    macKeys: 'Home / End',
    action: 'Jump to the first or last editable note',
  ),
  LocalShortcutBinding(
    scope: 'Editor',
    keys: 'Ctrl+Enter',
    macKeys: 'Cmd+Enter',
    action: 'Save note (ignored while saving or composing text)',
  ),
  LocalShortcutBinding(
    scope: 'Editor formatting',
    keys: 'Ctrl+B / I / U',
    macKeys: 'Cmd+B / I / U',
    action: 'Toggle bold, italic, or underline on the focused text block',
  ),
  LocalShortcutBinding(
    scope: 'Editor / dialog',
    keys: 'Escape',
    macKeys: 'Escape',
    action: 'Dismiss dialog first, or close editor with dirty-draft guard',
  ),
  LocalShortcutBinding(
    scope: 'Delete confirmation',
    keys: 'Tab / Enter / Escape',
    macKeys: 'Tab / Enter / Escape',
    action: 'Starts on Cancel; confirmation required to delete a note',
  ),
];

/// Returns the platform-appropriate label for the save accelerator.
String localSaveShortcutLabel({TargetPlatform? platform}) {
  final effective = platform ?? defaultTargetPlatform;
  return localWorkspaceUsesMeta(effective) ? 'Cmd+Enter' : 'Ctrl+Enter';
}
