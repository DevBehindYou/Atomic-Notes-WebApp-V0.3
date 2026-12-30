import 'dart:async';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_commands.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeStore implements LocalNotesStore {
  final Map<String, LocalNoteRecord> records = <String, LocalNoteRecord>{};
  LocalStoreFailure? nextWriteError;
  Completer<void>? writeGate;
  final List<String> createIds = <String>[];
  int updateCalls = 0;
  int deleteCalls = 0;
  int _seq = 0;

  void seedText(
    String id,
    String title, {
    String body = 'body',
    String? updatedAt,
  }) {
    final ts = updatedAt ??
        '2026-12-27T00:${(_seq ~/ 60).toString().padLeft(2, '0')}:${(_seq % 60).toString().padLeft(2, '0')}.000Z';
    _seq++;
    records[id] = LocalNoteRecord(
      id: id,
      kind: NoteKind.text,
      title: title,
      body: body,
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: ts,
      updatedAt: ts,
      locked: false,
      unsupported: false,
      contentSig: 'sig_$_seq',
    );
  }

  void seedLocked(String id) {
    const ts = '2026-12-27T00:59:59.000Z';
    records[id] = LocalNoteRecord(
      id: id,
      kind: NoteKind.text,
      title: 'TOP-SECRET-LOCKED-C41',
      body: 'LOCKED-BODY-C41',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: ts,
      updatedAt: ts,
      locked: true,
      unsupported: false,
      contentSig: 'locked_$_seq',
    );
  }

  void seedUnsupported(String id) {
    const ts = '2026-12-27T00:59:58.000Z';
    records[id] = LocalNoteRecord(
      id: id,
      kind: NoteKind.text,
      title: 'U' * (kLocalMaxTitleLength + 10),
      body: 'oversized',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: ts,
      updatedAt: ts,
      locked: false,
      unsupported: true,
      contentSig: 'unsupported_$_seq',
    );
  }

  @override
  Future<LocalNotesSnapshot> readSnapshot() async =>
      LocalNotesSnapshot(records.values.toList());

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    createIds.add(draft.id);
    if (writeGate != null) {
      await writeGate!.future;
    }
    if (nextWriteError case final err?) {
      nextWriteError = null;
      throw LocalStoreException(err);
    }
    final now = nextLocalTimestampUtc();
    _seq++;
    records[draft.id] = LocalNoteRecord(
      id: draft.id,
      kind: draft.kind,
      title: draft.title,
      body: draft.body,
      items: draft.items,
      pinned: draft.pinned,
      important: draft.important,
      deleted: false,
      createdAt: now,
      updatedAt: now,
      locked: false,
      unsupported: false,
      contentSig: 'sig_$_seq',
    );
    return LocalNotesSnapshot(records.values.toList());
  }

  @override
  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) async {
    updateCalls++;
    if (writeGate != null) {
      await writeGate!.future;
    }
    if (nextWriteError case final err?) {
      nextWriteError = null;
      throw LocalStoreException(err);
    }
    final latest = records[expected.id];
    if (latest == null || latest.deleted) {
      throw const LocalStoreException(LocalStoreFailure.deletedOrMissing);
    }
    if (!latest.matchesPrecondition(expected)) {
      throw const LocalStoreException(LocalStoreFailure.conflict);
    }
    _seq++;
    records[expected.id] = LocalNoteRecord(
      id: latest.id,
      kind: latest.kind,
      title: draft.title,
      body: draft.body,
      items: draft.items,
      pinned: draft.pinned,
      important: draft.important,
      deleted: false,
      createdAt: latest.createdAt,
      updatedAt: nextLocalTimestampUtc(priorIso: latest.updatedAt),
      locked: false,
      unsupported: false,
      contentSig: 'sig_$_seq',
    );
    return LocalNotesSnapshot(records.values.toList());
  }

  @override
  Future<LocalNotesSnapshot> deleteNote({
    required LocalNoteRecord expected,
  }) async {
    deleteCalls++;
    final latest = records[expected.id];
    if (latest == null || latest.deleted) {
      throw const LocalStoreException(LocalStoreFailure.deletedOrMissing);
    }
    _seq++;
    records[expected.id] = LocalNoteRecord(
      id: latest.id,
      kind: latest.kind,
      title: latest.title,
      body: latest.body,
      items: latest.items,
      pinned: latest.pinned,
      important: latest.important,
      deleted: true,
      createdAt: latest.createdAt,
      updatedAt: nextLocalTimestampUtc(priorIso: latest.updatedAt),
      locked: false,
      unsupported: false,
      contentSig: latest.contentSig,
    );
    return LocalNotesSnapshot(records.values.toList());
  }

  @override
  void close() {}
}

void _setSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

Future<void> _pressChord(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool ctrl = false,
  bool meta = false,
  bool repeat = false,
  bool settle = true,
}) async {
  if (ctrl) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  if (meta) await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
  if (repeat) {
    await tester.sendKeyRepeatEvent(key);
  } else {
    await tester.sendKeyEvent(key);
  }
  if (meta) await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
  if (ctrl) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

void main() {
  testWidgets(
      'shortcuts help dialog is discoverable and restores focus on Escape',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _FakeStore();
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    // First Tab reaches Shortcuts button in header.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(find.text('Keyboard shortcuts'), findsOneWidget);
    expect(find.textContaining('CTRL+ENTER'), findsOneWidget);
    expect(
        find.textContaining('no Delete/Backspace shortcuts'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Keyboard shortcuts'), findsNothing);
    final shortcutsFocus = FocusManager.instance.primaryFocus;
    expect(shortcutsFocus?.debugLabel, 'c41-shortcuts');
  });

  testWidgets(
      'keyboard create, initial focus, Ctrl+Enter save, Escape close restores note focus',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _FakeStore();
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    // Tab: Shortcuts -> Refresh -> Text note -> Enter.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-new-text');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-editor-title');

    await tester.enterText(
      find.widgetWithText(TextField, 'Title'),
      'KB memo',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Written with keyboard',
    );

    // Save via Ctrl+Enter.
    await _pressChord(tester, LogicalKeyboardKey.enter, ctrl: true);
    expect(store.records, hasLength(1));
    expect(find.text('Saved in this browser.'), findsOneWidget);
    // Focus stays inside the editor on Save (does not jump unexpectedly to Title).
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-editor-save');

    // Escape closes clean editor and focuses the saved note card in the list.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('EDIT TEXT NOTE'), findsNothing);
    final savedId = store.records.keys.single;
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-note-$savedId');
  });

  testWidgets(
      'simulated macOS uses Cmd+Enter and ignores Ctrl+Enter; browser keys untouched',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _FakeStore();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.macOS),
        home: LocalWorkspaceScreen(storeFactory: () async => store),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Title'), 'Mac note');
    expect(find.textContaining('CMD+ENTER TO SAVE'), findsOneWidget);

    // Ctrl+Enter must NOT save on simulated macOS.
    await _pressChord(tester, LogicalKeyboardKey.enter, ctrl: true);
    expect(store.createIds, isEmpty);

    // Unrelated browser/editing shortcuts & single letters must NOT save/close.
    for (final key in [
      LogicalKeyboardKey.keyF,
      LogicalKeyboardKey.keyT,
      LogicalKeyboardKey.keyW,
      LogicalKeyboardKey.keyL,
      LogicalKeyboardKey.keyR,
      LogicalKeyboardKey.keyA,
      LogicalKeyboardKey.keyC,
      LogicalKeyboardKey.keyV,
      LogicalKeyboardKey.keyZ,
    ]) {
      await _pressChord(tester, key, meta: true);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(store.createIds, isEmpty);
    expect(find.text('NEW TEXT NOTE'), findsOneWidget);

    // Meta+Enter saves on simulated macOS; Backspace edited text ('Mac not')
    // without removing/closing the note.
    await _pressChord(tester, LogicalKeyboardKey.enter, meta: true);
    expect(store.createIds, hasLength(1));
    expect(store.records.values.single.title, 'Mac not');
  });

  testWidgets(
      'in-flight save ignores repeated Ctrl+Enter and Escape; IME composing ignored',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _FakeStore();
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();

    // Active IME composition ignores Ctrl+Enter.
    final titleField =
        tester.widget<TextField>(find.widgetWithText(TextField, 'Title'));
    titleField.controller!.value = const TextEditingValue(
      text: 'ni',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();
    await _pressChord(tester, LogicalKeyboardKey.enter, ctrl: true);
    expect(store.createIds, isEmpty);

    // Clear composition, hold in-flight write, fire Ctrl+Enter twice + Escape.
    titleField.controller!.value = const TextEditingValue(
      text: 'Composing done',
      selection: TextSelection.collapsed(offset: 14),
    );
    store.writeGate = Completer<void>();
    await _pressChord(
      tester,
      LogicalKeyboardKey.enter,
      ctrl: true,
      settle: false,
    );
    await _pressChord(
      tester,
      LogicalKeyboardKey.enter,
      ctrl: true,
      settle: false,
    );
    await _pressChord(
      tester,
      LogicalKeyboardKey.enter,
      ctrl: true,
      repeat: true,
      settle: false,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();

    expect(store.createIds, hasLength(1));
    expect(find.text('NEW TEXT NOTE'), findsOneWidget);

    store.writeGate!.complete();
    store.writeGate = null;
    await tester.pumpAndSettle();
    expect(store.records, hasLength(1));
    expect(store.records.values.single.title, 'Composing done');
  });

  testWidgets(
      'Escape dialog layering, safe Delete cancel/confirm focus, and removed-row fallback',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _FakeStore();
    store.seedText('id-1', 'First note');
    store.seedText('id-2', 'Second note');
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    await tester.tap(find.text('First note'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Unsaved change',
    );

    // Escape opens discard dialog with Keep editing focused; second Escape only closes dialog.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsNothing);
    expect(find.text('Unsaved change'), findsOneWidget);

    // Delete dialog starts on Cancel; Escape cancels and restores focus to Delete button.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete note?'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(store.deleteCalls, 0);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-editor-delete');

    // Confirm Delete moves focus to neighbor editable note (id-2).
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(store.deleteCalls, 1);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-note-id-2');

    // Externally remove id-2 before closing -> fallback returns to Text note button cleanly.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    store.records.remove('id-2');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Refresh'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextField, 'Title'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-new-text');
  });

  testWidgets(
      'list arrow/home/end skips locked & unsupported rows and scrolls lazy 30-note list',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _FakeStore();
    for (var i = 0; i < 30; i++) {
      store.seedText(
        'n-${i.toString().padLeft(2, '0')}',
        'Note ${i.toString().padLeft(2, '0')}',
      );
    }
    store.seedLocked('locked-01');
    store.seedUnsupported('unsupported-01');

    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    // Locked and unsupported rows never receive focus or leak content.
    expect(find.textContaining('TOP-SECRET-LOCKED-C41'), findsNothing);
    // Focus Text note button then ArrowDown jumps to first editable note (newest = n-29).
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-note-n-29');

    // End jumps to the last editable note (n-00) even though it starts off-screen.
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-note-n-00');
    expect(find.text('Note 00'), findsOneWidget);

    // Home jumps back to first editable note (n-29).
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-note-n-29');

    // Enter opens focused note; arrow keys inside editor do not move list focus;
    // Tab from Title stays in the editor (Body) instead of jumping sideways to a card.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-editor-title');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-editor-title');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final bodyFocus = FocusManager.instance.primaryFocus;
    expect(bodyFocus?.debugLabel ?? '', isNot(startsWith('c41-note-')));
    expect(
      find.ancestor(
        of: find.byWidgetPredicate(
          (w) => w is EditableText && w.focusNode == bodyFocus,
        ),
        matching: find.widgetWithText(TextField, 'Body'),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
      'conflict focuses recovery control, storageError keeps draft focus, resize preserves focus/state',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _FakeStore();
    store.seedText('c-1', 'Conflict target', body: 'v1');
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Conflict target'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Body'), 'My draft');

    // Transient storageError does not steal focus from the draft field.
    store.nextWriteError = LocalStoreFailure.storageError;
    await _pressChord(tester, LogicalKeyboardKey.enter, ctrl: true);
    expect(find.textContaining('could not complete'), findsOneWidget);
    expect(FocusManager.instance.primaryFocus?.debugLabel,
        isNot('c41-editor-reload-newer'));

    // Resize wide -> narrow -> wide preserves unsaved draft & error.
    _setSize(tester, const Size(390, 844));
    await tester.pumpAndSettle();
    expect(find.text('My draft'), findsOneWidget);
    _setSize(tester, const Size(1280, 800));
    await tester.pumpAndSettle();

    // Concurrent edit triggers conflict -> focuses Reload newer version button.
    final prior = store.records['c-1']!;
    store.records['c-1'] = LocalNoteRecord(
      id: prior.id,
      kind: prior.kind,
      title: prior.title,
      body: 'v2 from other tab',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: prior.createdAt,
      updatedAt: nextLocalTimestampUtc(priorIso: prior.updatedAt),
      locked: false,
      unsupported: false,
      contentSig: 'other_tab_sig',
    );
    await _pressChord(tester, LogicalKeyboardKey.enter, ctrl: true);
    expect(
      FocusManager.instance.primaryFocus?.debugLabel,
      'c41-editor-reload-newer',
    );
    expect(localWorkspaceUsesMeta(TargetPlatform.macOS), isTrue);
    expect(localWorkspaceUsesMeta(TargetPlatform.linux), isFalse);
  });
  testWidgets('End and Home reach editable edges in a mixed-height lazy list',
      (tester) async {
    _setSize(tester, const Size(1280, 550));
    final store = _FakeStore();
    for (var i = 0; i < 45; i++) {
      store.seedText('short-$i', 'Short $i', body: '');
    }
    for (var i = 0; i < 35; i++) {
      store.seedText(
        'long-$i',
        'Long note $i with a long title ' * 4,
        body: 'A long wrapping note body ' * 9,
      );
    }
    for (var i = 0; i < 30; i++) {
      store.seedUnsupported('read-only-$i');
    }
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-new-text');
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-note-short-0');
    await tester.sendKeyEvent(LogicalKeyboardKey.home);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'c41-note-long-34');
    expect(tester.takeException(), isNull);
  });

}
