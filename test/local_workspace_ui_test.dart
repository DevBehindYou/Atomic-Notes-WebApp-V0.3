import 'dart:async';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:atomic_notes_webapp/theme/appearance.dart';
import 'package:atomic_notes_webapp/theme/app_tokens.dart';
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
  testWidgets('Card grid opens a focused editor and Back preserves the filter',
      (tester) async {
    await _setSurface(tester, const Size(1280, 900));
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });
    final store = _FakeLocalNotesStore();
    for (var i = 0; i < 6; i++) {
      await store.createNote(LocalNoteDraft(
          id: '00000000-0000-4000-8000-00000000000$i',
          kind: NoteKind.text,
          title: 'Sketch $i',
          body: 'Project brief #design'));
    }
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();
    final search = find.widgetWithText(TextField, 'Search notes');
    await tester.enterText(search, '#design');
    await tester.pumpAndSettle();
    final cards = find.descendant(
        of: find.byType(SliverList), matching: find.textContaining('Sketch '));
    for (final size in [const Size(1280, 900), const Size(390, 900)]) {
      await _setSurface(tester, size);
      await tester.pumpAndSettle();
      expect(
          tester.getTopLeft(cards.at(0)).dy, tester.getTopLeft(cards.at(1)).dy);
      expect(tester.getTopLeft(cards.at(0)).dx,
          lessThan(tester.getTopLeft(cards.at(1)).dx));
      await tester.ensureVisible(cards.first);
      await tester.pumpAndSettle();
      if (size.width == 390) {
        expect(tester.getTopLeft(cards.at(2)).dy,
            greaterThan(tester.getTopLeft(cards.at(0)).dy));
      }
      await tester.tap(cards.first);
      await tester.pumpAndSettle();
      expect(find.byType(SliverList), findsNothing);
      expect(search, findsNothing);
      expect(find.widgetWithText(TextField, 'Body'), findsOneWidget);
      for (final label in ['Title', 'Body']) {
        final field = find.widgetWithText(TextField, label);
        final input =
            find.descendant(of: field, matching: find.byType(EditableText));
        expect(tester.getSemantics(input).label, contains(label));
      }
      await tester.tap(find.byTooltip('Back to notes'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(search).controller!.text, '#design');
      expect(find.text('RESULTS (6)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    expect(store.updateCalls, 0);
  });

  testWidgets(
      'Appearance selection survives editor resize without disturbing the draft',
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
    final field = find.widgetWithText(TextField, 'Title');
    await tester.enterText(field, 'Keep my draft');
    for (final choice in ['Dark', 'Light', 'System']) {
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(choice));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await _setSurface(tester, const Size(390, 844));
      await tester.pumpAndSettle();
      final colors = tester.element(field).colors;
      expect(colors.isDark, choice == 'Dark');
      expect(colors.accent, AtomicPalette.orange500);
      expect(tester.widget<TextField>(field).controller!.text, 'Keep my draft');
      await _setSurface(tester, const Size(1280, 800));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
    expect(store.createIds, isEmpty);
  });

  testWidgets(
      'Account workspace shares the mixed editor and can return safely after resize',
      (tester) async {
    await _setSurface(tester, const Size(320, 568), textScale: 2);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearTextScaleFactorTestValue();
    });
    final store = _FakeLocalNotesStore();
    final snap = await store.readSnapshot();
    await tester.pumpWidget(AtomicWebApp(
        title: 'Synthetic account',
        home: LocalWorkspaceScreen(
          storeFactory: () async => store,
          account: WorkspaceAccount(
            actions: (editing) => [
              TextButton(
                  onPressed: editing ? null : () {}, child: const Text('Sync')),
              IconButton(
                  tooltip: 'Account menu',
                  onPressed: () {},
                  icon: const Icon(Icons.person)),
            ],
            notice: const SizedBox.shrink(),
            snapshot: snap,
            pending: const {},
            busy: false,
          ),
        )));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Account menu').hitTestable(), findsOneWidget);
    expect(find.text('Sync').hitTestable(), findsOneWidget);
    expect(find.text('LOCAL ONLY'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('New note'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Text note'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final title = find.widgetWithText(TextField, 'Title');
    await tester.enterText(title, 'Project update');
    await _setSurface(tester, const Size(1440, 920));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(title).controller!.text, 'Project update');
    await tester.enterText(
        find.widgetWithText(TextField, 'Body'), 'Mixed #fieldwork');
    await tester.tap(find.text('Add checklist item'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Item 1'), 'Verify');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(store.records, hasLength(1));
    expect(find.text('Project update'), findsOneWidget);
    expect(find.textContaining('atomic-notes:rich-document'), findsNothing);
    await tester.enterText(
        find.widgetWithText(TextField, 'Search notes'), '#fieldwork');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'To-dos'));
    await tester.pumpAndSettle();
    expect(find.text('Project update'), findsOneWidget);
    await tester.tap(find.text('Project update'));
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Item 1'))
            .controller!
            .text,
        'Verify');
    expect(tester.takeException(), isNull);
  });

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

    await tester.tap(find.byTooltip('Back to notes'));
    await tester.pumpAndSettle();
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
      await tester.ensureVisible(find.text('Unsupported note format'));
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

  testWidgets(
      'narrow-to-wide-to-narrow preserves dirty draft, Back/Cancel guard, and saves cleanly',
      (tester) async {
    await _setSurface(tester, const Size(390, 844));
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
    await tester.enterText(title, 'Mobile draft');
    await tester.enterText(body, 'Survives resize');

    // Expand narrow -> wide: draft intact and Cancel still prompts discard.
    await _setSurface(tester, const Size(1280, 800));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(title).controller!.text, 'Mobile draft');
    expect(tester.widget<TextField>(body).controller!.text, 'Survives resize');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Keep editing'));
    await tester.pumpAndSettle();

    // Shrink wide -> narrow: draft intact and Back still prompts discard.
    await _setSurface(tester, const Size(390, 844));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(title).controller!.text, 'Mobile draft');
    expect(tester.widget<TextField>(body).controller!.text, 'Survives resize');
    await tester.tap(find.byTooltip('Back to notes'));
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Keep editing'));
    await tester.pumpAndSettle();

    // Resize back to wide and save cleanly.
    await _setSurface(tester, const Size(1280, 800));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.records, hasLength(1));
    final saved = store.records.values.single;
    expect(saved.title, 'Mobile draft');
    expect(saved.body, 'Survives resize');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'preserves dirty checklist order, checked state, and flags across layout changes',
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

    await tester.tap(find.widgetWithText(OutlinedButton, 'Checklist'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Title'),
      'Travel checklist',
    );
    await tester.tap(find.text('Add item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add item'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Item 1'),
      'Passport',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Item 2'),
      'Tickets',
    );
    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Move item 2 up'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(Switch).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch).at(1));
    await tester.pumpAndSettle();

    for (final size in const [Size(390, 844), Size(1280, 800)]) {
      await _setSurface(tester, size);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Title'))
            .controller!
            .text,
        'Travel checklist',
      );
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Item 1'))
            .controller!
            .text,
        'Tickets',
        reason: 'Item 1 order at ${size.width}px',
      );
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Item 2'))
            .controller!
            .text,
        'Passport',
        reason: 'Item 2 order at ${size.width}px',
      );
      expect(
        tester.widget<Checkbox>(find.byType(Checkbox).at(0)).value,
        isFalse,
        reason: 'Item 1 checked state at ${size.width}px',
      );
      expect(
        tester.widget<Checkbox>(find.byType(Checkbox).at(1)).value,
        isTrue,
        reason: 'Item 2 checked state at ${size.width}px',
      );
      expect(tester.widget<Switch>(find.byType(Switch).at(0)).value, isTrue);
      expect(tester.widget<Switch>(find.byType(Switch).at(1)).value, isTrue);
    }

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    final saved = store.records.values.single;
    expect(saved.items.map((i) => i.text).toList(), ['Tickets', 'Passport']);
    expect(saved.items.map((i) => i.done).toList(), [false, true]);
    expect(saved.pinned, isTrue);
    expect(saved.important, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'preserves storage error and conflict recovery across resize and resets on reload/copy',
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

    // 1. Storage error persists across wide -> narrow -> wide, retry reuses ID.
    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Title'),
      'Retry note',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Draft survives fault',
    );
    store.nextWriteError = LocalStoreFailure.storageError;
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    for (final size in const [Size(390, 844), Size(1280, 800)]) {
      await _setSurface(tester, size);
      await tester.pumpAndSettle();
      expect(find.textContaining('could not complete'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Body'))
            .controller!
            .text,
        'Draft survives fault',
      );
    }

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.createIds, hasLength(2));
    expect(store.createIds[0], store.createIds[1]);
    final original = store.records.values.single;

    // 2. Conflict error + recovery buttons survive resize; Save as copy keeps newer record.
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Unsaved local branch',
    );
    store.records[original.id] = LocalNoteRecord(
      id: original.id,
      kind: original.kind,
      title: original.title,
      body: 'Newer durable edit',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: original.createdAt,
      updatedAt: nextLocalTimestampUtc(priorIso: original.updatedAt),
      locked: false,
      unsupported: false,
      contentSig: 'conflict_sig_1',
    );
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    for (final size in const [Size(390, 844), Size(1280, 800)]) {
      await _setSurface(tester, size);
      await tester.pumpAndSettle();
      expect(find.textContaining('changed in another tab'), findsOneWidget);
      expect(
        find.widgetWithText(OutlinedButton, 'Reload newer version'),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(ElevatedButton, 'Save as copy'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'Body'))
            .controller!
            .text,
        'Unsaved local branch',
      );
    }

    await tester.tap(find.widgetWithText(ElevatedButton, 'Save as copy'));
    await tester.pumpAndSettle();
    expect(store.records, hasLength(2));
    expect(store.records[original.id]!.body, 'Newer durable edit');
    expect(
      store.records.values.any((n) => n.body == 'Unsaved local branch'),
      isTrue,
    );

    await tester.tap(find.byTooltip('Back to notes'));
    await tester.pumpAndSettle();
    // 3. Reopen newer record, trigger conflict, resize to narrow, reload newer resets editor.
    await tester.tap(find.widgetWithText(OutlinedButton, 'Refresh'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Newer durable edit'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(find.text('Newer durable edit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Newer durable edit'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Stale draft to discard on reload',
    );
    final refreshed = store.records[original.id]!;
    store.records[original.id] = LocalNoteRecord(
      id: refreshed.id,
      kind: refreshed.kind,
      title: refreshed.title,
      body: 'Newest durable edit',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: refreshed.createdAt,
      updatedAt: nextLocalTimestampUtc(priorIso: refreshed.updatedAt),
      locked: false,
      unsupported: false,
      contentSig: 'conflict_sig_2',
    );
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    await _setSurface(tester, const Size(390, 844));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.widgetWithText(OutlinedButton, 'Reload newer version'),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(OutlinedButton, 'Reload newer version'),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Body'))
          .controller!
          .text,
      'Newest durable edit',
    );
    expect(find.textContaining('changed in another tab'), findsNothing);
    // Reload cleared dirty state so Back exits without discard prompt.
    await tester.tap(find.byTooltip('Back to notes'));
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
