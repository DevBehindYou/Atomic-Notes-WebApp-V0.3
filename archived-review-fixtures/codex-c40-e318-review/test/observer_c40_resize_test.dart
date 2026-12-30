import 'dart:async';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeLocalNotesStore implements LocalNotesStore {
  final Map<String, LocalNoteRecord> records = <String, LocalNoteRecord>{};
  LocalStoreFailure? nextReadError;
  LocalStoreFailure? nextWriteError;
  LocalStoreFailure? nextDeleteError;
  Completer<void>? readGate;
  Completer<void>? writeGate;
  final List<String> createIds = <String>[];
  int updateCalls = 0;
  int deleteCalls = 0;
  bool closed = false;
  int _sigSeq = 0;

  @override
  Future<LocalNotesSnapshot> readSnapshot() async {
    if (readGate != null) {
      await readGate!.future;
    }
    if (nextReadError case final err?) {
      nextReadError = null;
      throw LocalStoreException(err);
    }
    return LocalNotesSnapshot(records.values.toList());
  }

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    createIds.add(draft.id);
    draft.validateBounds();
    if (writeGate != null) {
      await writeGate!.future;
    }
    if (nextWriteError case final err?) {
      nextWriteError = null;
      throw LocalStoreException(err);
    }
    if (records.containsKey(draft.id)) {
      throw const LocalStoreException(LocalStoreFailure.conflict);
    }
    final now = nextLocalTimestampUtc();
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
      contentSig: 'sig_${++_sigSeq}',
    );
    return LocalNotesSnapshot(records.values.toList());
  }

  @override
  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) async {
    updateCalls++;
    draft.validateBounds();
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
    if (latest.locked) {
      throw const LocalStoreException(LocalStoreFailure.locked);
    }
    if (!latest.matchesPrecondition(expected)) {
      throw const LocalStoreException(LocalStoreFailure.conflict);
    }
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
      contentSig: 'sig_${++_sigSeq}',
      serverVersion: latest.serverVersion,
      syncedSig: latest.syncedSig,
      writeRetry: latest.writeRetry,
    );
    return LocalNotesSnapshot(records.values.toList());
  }

  @override
  Future<LocalNotesSnapshot> deleteNote({
    required LocalNoteRecord expected,
  }) async {
    deleteCalls++;
    if (nextDeleteError case final err?) {
      nextDeleteError = null;
      throw LocalStoreException(err);
    }
    final latest = records[expected.id];
    if (latest == null || latest.deleted) {
      throw const LocalStoreException(LocalStoreFailure.deletedOrMissing);
    }
    if (latest.locked) {
      throw const LocalStoreException(LocalStoreFailure.locked);
    }
    if (!latest.matchesPrecondition(expected)) {
      throw const LocalStoreException(LocalStoreFailure.conflict);
    }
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
      serverVersion: latest.serverVersion,
      syncedSig: latest.syncedSig,
      writeRetry: latest.writeRetry,
    );
    return LocalNotesSnapshot(records.values.toList());
  }

  @override
  void close() {
    closed = true;
  }

  void seedLocked(String id) {
    records[id] = LocalNoteRecord(
      id: id,
      kind: NoteKind.text,
      title: 'TOP-SECRET-LOCKED-TITLE',
      body: 'TOP-SECRET-LOCKED-BODY',
      items: const <LocalTodoItem>[
        LocalTodoItem(text: 'TOP-SECRET-ITEM', done: false),
      ],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: '2026-12-27T00:00:00.000Z',
      updatedAt: '2026-12-27T00:00:00.000Z',
      locked: true,
      unsupported: false,
      contentSig: 'locked_sig',
    );
  }

  void seedUnsupported(String id) {
    records[id] = LocalNoteRecord(
      id: id,
      kind: NoteKind.text,
      title: 'A' * (kLocalMaxTitleLength + 10),
      body: 'oversized',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: '2026-12-27T00:00:00.000Z',
      updatedAt: '2026-12-27T00:00:00.000Z',
      locked: false,
      unsupported: true,
      contentSig: 'unsupported_sig',
    );
  }
}

Future<void> _setSurface(WidgetTester tester, Size size,
    {double textScale = 1}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  return Future<void>.value();
}

void main() {
  tearDown(() {
    // View values are reset inside tests via addTearDown.
  });

  testWidgets(
      'loading, unavailable retry, empty, create text & checklist, edit, delete confirm/cancel',
      (tester) async {
    await _setSurface(tester, const Size(1280, 800));
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    final store = _FakeLocalNotesStore();
    store.readGate = Completer<void>();
    store.nextReadError = LocalStoreFailure.unavailable;

    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    expect(find.text('Loading local notes...'), findsOneWidget);

    store.readGate!.complete();
    store.readGate = null;
    await tester.pumpAndSettle();
    expect(find.text('STORAGE UNAVAILABLE'), findsOneWidget);

    // Retry succeeds into empty local state.
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('No local notes yet.'), findsOneWidget);
    expect(find.text('LOCAL ONLY'), findsOneWidget);
    expect(find.text('CLOUD SYNC UNAVAILABLE'), findsOneWidget);

    // Create text note.
    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Title'),
      'Field memo',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Stored locally offline',
    );
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.records, hasLength(1));
    expect(find.text('Saved in this browser.'), findsOneWidget);
    expect(find.text('Field memo'), findsWidgets);

    // Cancel delete leaves record intact.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete note?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(store.deleteCalls, 0);
    expect(store.records.values.single.deleted, isFalse);

    // Create checklist note, add 2 items, check one, reorder, save.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Checklist'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Title'),
      'Packing list',
    );
    await tester.tap(find.text('Add item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add item'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Item 1'), 'Charger');
    await tester.enterText(find.widgetWithText(TextField, 'Item 2'), 'Adapter');
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Move item 2 up'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.records, hasLength(2));
    final checklist =
        store.records.values.firstWhere((n) => n.kind == NoteKind.todo);
    expect(checklist.items.map((i) => i.text).toList(), ['Adapter', 'Charger']);
    expect(checklist.items.map((i) => i.done).toList(), [false, true]);

    // Confirm delete removes note from visible list while keeping tombstone.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Delete'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(ElevatedButton, 'Delete'),
      ),
    );
    await tester.pumpAndSettle();
    expect(store.deleteCalls, 1);
    expect(store.records[checklist.id]!.deleted, isTrue);
    expect(find.text('Packing list'), findsNothing);
    expect(find.text('Field memo'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'storage failure and conflict keep unsaved draft and allow Save as copy',
      (tester) async {
    await _setSurface(tester, const Size(1280, 800));
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    final store = _FakeLocalNotesStore();
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    // First save fails with storageError; draft stays and retry reuses exact ID.
    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Title'), 'Draft 1');
    await tester.enterText(find.widgetWithText(TextField, 'Body'), 'Keep me');
    store.nextWriteError = LocalStoreFailure.storageError;
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('could not complete'), findsOneWidget);
    expect(find.text('Keep me'), findsOneWidget);
    expect(store.records, isEmpty);

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.createIds, hasLength(2));
    expect(store.createIds[0], store.createIds[1]);
    expect(store.records, hasLength(1));

    // Concurrent edit in another tab causes conflict; draft stays + Save as copy works.
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Unsaved tab A edit',
    );
    final existing = store.records.values.single;
    store.records[existing.id] = LocalNoteRecord(
      id: existing.id,
      kind: existing.kind,
      title: existing.title,
      body: 'Newer tab B edit',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: existing.createdAt,
      updatedAt: nextLocalTimestampUtc(priorIso: existing.updatedAt),
      locked: false,
      unsupported: false,
      contentSig: 'other_tab_sig',
    );
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('changed in another tab'), findsOneWidget);
    expect(find.text('Unsaved tab A edit'), findsOneWidget);
    expect(store.records[existing.id]!.body, 'Newer tab B edit');

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save as copy'));
    await tester.pumpAndSettle();
    expect(store.records, hasLength(2));
    expect(store.records[existing.id]!.body, 'Newer tab B edit');
    expect(
      store.records.values.any((n) => n.body == 'Unsaved tab A edit'),
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('locked and unsupported notes hide content and disable mutation',
      (tester) async {
    await _setSurface(tester, const Size(1280, 800));
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    final semantics = tester.ensureSemantics();
    try {
      final store = _FakeLocalNotesStore()
        ..seedLocked('00000000-0000-4000-8000-000000c40001')
        ..seedUnsupported('00000000-0000-4000-8000-000000c40002');
      await tester.pumpWidget(
        LocalWorkspaceApp(storeFactory: () async => store),
      );
      await tester.pumpAndSettle();

      expect(find.text('Locked note'), findsOneWidget);
      expect(find.text('Unsupported note format'), findsOneWidget);
      expect(find.textContaining('TOP-SECRET-LOCKED'), findsNothing);
      expect(find.textContaining('TOP-SECRET-ITEM'), findsNothing);
      expect(
        find.bySemanticsLabel(RegExp('TOP-SECRET')),
        findsNothing,
      );

      // Tapping locked or unsupported cards must not open an editor.
      await tester.tap(find.text('Locked note'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unsupported note format'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(OutlinedButton, 'Delete'), findsNothing);
      expect(find.widgetWithText(ElevatedButton, 'Save'), findsNothing);
      expect(store.updateCalls, 0);
      expect(store.deleteCalls, 0);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
      'narrow 360px layout at 1.6x text scale, dirty cancel, and keyboard activation',
      (tester) async {
    await _setSurface(tester, const Size(360, 780), textScale: 1.6);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });

    final store = _FakeLocalNotesStore();
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // Open new text note via button, type unsaved text, press Back -> confirm discard.
    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Title'),
      'Unsaved mobile draft',
    );
    await tester.tap(find.byTooltip('Back to notes'));
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Keep editing'));
    await tester.pumpAndSettle();
    expect(find.text('Unsaved mobile draft'), findsOneWidget);

    // Tab traversal reaches Save / Cancel controls cleanly without exception.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.tap(find.byTooltip('Back to notes'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Discard'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('No local notes yet.'),
      150,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('No local notes yet.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('preserves an unsaved title and body across both layout changes',
      (tester) async {
    await _setSurface(tester, const Size(1280, 800));
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });
    final store = _FakeLocalNotesStore();
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    final title = find.widgetWithText(TextField, 'Title');
    final body = find.widgetWithText(TextField, 'Body');
    await tester.enterText(title, 'Unsaved title');
    await tester.enterText(body, 'Unsaved body');

    for (final size in [const Size(390, 844), const Size(1280, 800)]) {
      await _setSurface(tester, size);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(title).controller!.text, 'Unsaved title',
          reason: 'Unsaved title at ${size.width}px');
      expect(tester.widget<TextField>(body).controller!.text, 'Unsaved body',
          reason: 'Unsaved body at ${size.width}px');
    }
  });

}
