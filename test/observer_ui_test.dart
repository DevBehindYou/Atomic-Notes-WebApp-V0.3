import 'dart:async';
import 'dart:convert';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_note_image_viewer.dart';
import 'package:atomic_notes_webapp/platform/local_note_media.dart';
import 'package:atomic_notes_webapp/platform/local_note_rich_controller.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Valid tiny 1x1 JPEG bytes for editor widget/viewer tests.
final Uint8List _tinyJpegBytes = base64Decode(
  '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==',
);

final String _tinyJpegBase64 = base64Encode(_tinyJpegBytes);

final class _FakeImageAdapter implements LocalEditorImageAdapter {
  Completer<LocalImageSelection?>? pickGate;
  LocalImageSelection? nextSelection;
  Object? nextError;
  int pickCalls = 0;
  int compressCalls = 0;
  void Function(Future<Uint8List> Function() readBytes)? _pasteHandler;
  bool Function()? _canHandlePaste;

  @override
  Future<LocalImageSelection?> pickAndCompressImage({
    required int maxBytes,
  }) async {
    pickCalls++;
    if (pickGate != null) {
      return await pickGate!.future;
    }
    if (nextError case final err?) {
      nextError = null;
      throw err;
    }
    return nextSelection;
  }

  @override
  Future<LocalImageSelection> compressImageBytes(
    Uint8List bytes, {
    required int maxBytes,
  }) async {
    compressCalls++;
    if (nextError case final err?) {
      nextError = null;
      throw err;
    }
    return nextSelection ??
        LocalImageSelection(
          base64Jpeg: _tinyJpegBase64,
          rawByteLength: _tinyJpegBytes.length,
        );
  }

  @override
  void Function() listenForImagePaste(
    void Function(Future<Uint8List> Function() readBytes) onImage, {
    bool Function()? canHandlePaste,
  }) {
    _pasteHandler = onImage;
    _canHandlePaste = canHandlePaste;
    return () {
      _pasteHandler = null;
      _canHandlePaste = null;
    };
  }

  bool simulatePaste(Future<Uint8List> Function() reader) {
    if (_pasteHandler == null) return false;
    if (_canHandlePaste != null && !_canHandlePaste!()) return false;
    _pasteHandler!(reader);
    return true;
  }
}

final class _ConvertingFakeStore implements LocalNotesStore {
  final Map<String, LocalNoteRecord> records = <String, LocalNoteRecord>{};
  int _seq = 0;
  int createCalls = 0;
  int updateCalls = 0;
  bool failNextUpdate = false;

  void seed(LocalNoteRecord rec) => records[rec.id] = rec;

  @override
  Future<LocalNotesSnapshot> readSnapshot() async =>
      LocalNotesSnapshot(records.values.toList());

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    createCalls++;
    draft.validateBounds(wordLimit: const LocalNoteWordLimit(originalWords: 0));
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
    if (failNextUpdate) {
      failNextUpdate = false;
      throw const LocalStoreException(LocalStoreFailure.storageError);
    }
    if (draft.kind != expected.kind &&
        !LocalNoteDocument.isValidTodoToTextConversion(
          expected: expected,
          draft: draft,
        )) {
      throw const LocalStoreException(LocalStoreFailure.invalidDraft);
    }
    final expectedDoc = LocalNoteDocument.fromRecord(expected);
    draft.validateBounds(
      wordLimit: LocalNoteWordLimit(
        originalWords: LocalNoteWordLimit.count(
          title: expected.title,
          lines: expectedDoc.lines,
        ),
      ),
    );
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
      kind: draft.kind,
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
    final latest = records[expected.id];
    if (latest == null || latest.deleted) {
      throw const LocalStoreException(LocalStoreFailure.deletedOrMissing);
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

void main() {
  test('LocalRichNoteController preserves grapheme clusters and IME composing',
      () {
    final ctrl = LocalRichNoteController(text: 'a👨‍👩‍👧‍👦b');
    ctrl.selection = const TextSelection(baseOffset: 1, extentOffset: 12);
    ctrl.toggleStyle(LocalNoteTextStyle.bold);
    expect(ctrl.styles.single.flags, LocalNoteTextStyle.bold);
    expect(ctrl.styles.single.start, 1);
    expect(ctrl.styles.single.end, 12);
    expect(
        ctrl.selection, const TextSelection(baseOffset: 1, extentOffset: 12));

    // Toggle italic with an active composing range leaves composing untouched.
    ctrl.value = ctrl.value.copyWith(
      composing: const TextRange(start: 1, end: 12),
    );
    ctrl.toggleStyle(LocalNoteTextStyle.italic);
    expect(ctrl.value.composing, const TextRange(start: 1, end: 12));
    expect(
      ctrl.styles.single.flags,
      LocalNoteTextStyle.bold | LocalNoteTextStyle.italic,
    );
    ctrl.dispose();
  });

  testWidgets(
      'mixed editor supports tags-after-title, styles, line switching, images, viewer, and search',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _ConvertingFakeStore();
    final media = _FakeImageAdapter()
      ..nextSelection = LocalImageSelection(
        base64Jpeg: _tinyJpegBase64,
        rawByteLength: _tinyJpegBytes.length,
      );

    await tester.pumpWidget(
      LocalWorkspaceApp(
        storeFactory: () async => store,
        imageAdapter: media,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();

    // Title & explicit tags immediately after title.
    final titleField = find.widgetWithText(TextField, 'Title');
    final tagField = find.widgetWithText(TextField, 'Add tag');
    expect(
      tester.getTopLeft(tagField).dy,
      greaterThan(tester.getTopLeft(titleField).dy),
    );
    await tester.enterText(titleField, 'Field mixed');
    await tester.enterText(tagField, '#Alpha');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Add tag'));
    await tester.pumpAndSettle();
    expect(find.text('#Alpha'), findsOneWidget);

    // Reject 16-char tag without silently truncating the input field.
    await tester.enterText(tagField, '1234567890123456');
    await tester.tap(find.widgetWithText(OutlinedButton, 'Add tag'));
    await tester.pumpAndSettle();
    expect(find.text(kLocalTagLengthMessage), findsOneWidget);
    expect(
      tester.widget<TextField>(tagField).controller!.text,
      '1234567890123456',
    );
    await tester.enterText(tagField, '');
    await tester.pumpAndSettle();

    // Body prose + Bold formatting on selection.
    final bodyField = find.widgetWithText(TextField, 'Body');
    await tester.enterText(bodyField, 'Styled prose');
    await tester.tap(bodyField);
    await tester.pump();
    tester.widget<TextField>(bodyField).controller!.selection =
        const TextSelection(baseOffset: 0, extentOffset: 6);
    await tester.pump();
    await tester.tap(find.byTooltip('Bold (Ctrl+B)'));
    await tester.pumpAndSettle();

    // Add checklist item and check it off.
    await tester.tap(find.widgetWithText(TextButton, 'Add item'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Item 1'),
      'Verify lens',
    );
    await tester.tap(find.bySemanticsLabel('Item 1 complete'));
    await tester.pumpAndSettle();

    // Add image via adapter.
    await tester.tap(find.widgetWithText(TextButton, 'Add image (0/3)'));
    await tester.pumpAndSettle();
    expect(find.text('Add image (1/3)'), findsOneWidget);

    // Resize wide -> narrow -> wide preserves styles, tags, checklist, image.
    _setSize(tester, const Size(390, 844));
    await tester.pumpAndSettle();
    expect(find.text('#Alpha'), findsOneWidget);
    expect(find.text('Add image (1/3)'), findsOneWidget);
    _setSize(tester, const Size(1280, 800));
    await tester.pumpAndSettle();

    // Open image viewer, zoom, cancel removal (keeps image).
    await tester.ensureVisible(find.textContaining('IMAGE ('));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('IMAGE ('));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(LocalNoteImageViewer), findsOneWidget);
    await tester.tap(find.byTooltip('Remove image'));
    await tester.pumpAndSettle();
    expect(find.text('Remove image?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Add image (1/3)'), findsOneWidget);

    // Save -> persisted as rich-document:v2 with Mixed / 1 img / #alpha searchable.
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.createCalls, 1);
    final saved = store.records.values.single;
    expect(saved.kind, NoteKind.text);
    expect(saved.items.single.text, kLocalRichFormatMarker);
    final decoded = jsonDecode(saved.body) as Map<String, dynamic>;
    expect(decoded['tags'], <String>['Alpha']);
    expect((decoded['blocks'] as List).length, 3);
    expect(find.text('MIXED'), findsOneWidget);
    expect(find.text('1 IMG'), findsOneWidget);
    expect(find.textContaining('1/1 done'), findsOneWidget);

    // Search matches explicit tag `#alpha` and does NOT match raw JSON key `checklist`.
    final search = find.widgetWithText(TextField, 'Search notes');
    await tester.enterText(search, '#alpha');
    await tester.pumpAndSettle();
    expect(find.text('RESULTS (1)'), findsOneWidget);
    await tester.enterText(search, 'checklist');
    await tester.pumpAndSettle();
    expect(find.text('RESULTS (0)'), findsOneWidget);
  });

  testWidgets(
      'pending image disables Save, late callback after close is ignored, and legacy todo converts safely',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _ConvertingFakeStore();
    store.seed(
      LocalNoteRecord(
        id: '00000000-0000-4000-8000-0000000000aa',
        kind: NoteKind.todo,
        title: 'Legacy list',
        body: '',
        items: const <LocalTodoItem>[
          LocalTodoItem(text: 'First task', done: true),
          LocalTodoItem(text: 'Second task', done: false),
        ],
        pinned: true,
        important: false,
        deleted: false,
        createdAt: '2026-12-27T00:00:00.000Z',
        updatedAt: '2026-12-27T00:00:00.000Z',
        locked: false,
        unsupported: false,
        contentSig: 'legacy-sig',
      ),
    );
    final media = _FakeImageAdapter();
    await tester.pumpWidget(
      LocalWorkspaceApp(
        storeFactory: () async => store,
        imageAdapter: media,
      ),
    );
    await tester.pumpAndSettle();

    // Open legacy todo, start image pick, verify Save is disabled while pending.
    await tester.tap(find.text('Legacy list'));
    await tester.pumpAndSettle();
    media.pickGate = Completer<LocalImageSelection?>();
    await tester.tap(find.widgetWithText(TextButton, 'Add image (0/3)'));
    await tester.pump();
    final saveBtn = tester.widget<ElevatedButton>(
      find.widgetWithText(ElevatedButton, 'Save'),
    );
    expect(saveBtn.onPressed, isNull);

    // Close editor while pick is pending, then resolve late callback safely.
    await tester.ensureVisible(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pumpAndSettle();
    media.pickGate!.complete(
      LocalImageSelection(
        base64Jpeg: _tinyJpegBase64,
        rawByteLength: _tinyJpegBytes.length,
      ),
    );
    media.pickGate = null;
    await tester.pumpAndSettle();
    expect(store.records.values.single.kind, NoteKind.todo);
    expect(store.records.values.single.items, hasLength(2));

    // Reopen legacy todo, convert Item 2 to text, save -> encoded as task-lines:v1!
    await tester.tap(find.text('Legacy list'));
    await tester.pumpAndSettle();
    final convertButtons = find.byTooltip('Convert to text');
    expect(convertButtons, findsNWidgets(2));
    await tester.tap(convertButtons.last);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    final converted = store.records.values.single;
    expect(converted.kind, NoteKind.text);
    expect(converted.items.single.text, kLocalTaskLinesMarker);
    expect(converted.pinned, isTrue);
    final reopenedDoc = LocalNoteDocument.fromRecord(converted);
    expect(reopenedDoc.lines[0].isChecklist, isTrue);
    expect(reopenedDoc.lines[0].done, isTrue);
    expect(reopenedDoc.lines[0].text, 'First task');
    expect(reopenedDoc.lines[1].isChecklist, isFalse);
    expect(reopenedDoc.lines[1].text, 'Second task');
  });

  testWidgets('word and title limits refuse invalid saves without losing draft',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _ConvertingFakeStore();
    await tester.pumpWidget(
      LocalWorkspaceApp(storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    final titleField = find.widgetWithText(TextField, 'Title');
    final bodyField = find.widgetWithText(TextField, 'Body');

    // Title > 300 UTF-16 units is NOT silently truncated and refuses save.
    await tester.enterText(titleField, 't' * 301);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(titleField).controller!.text.length, 301);
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.text(kLocalTitleLimitMessage), findsOneWidget);
    expect(store.createCalls, 0);

    // Fix title, paste 3,001 words -> counter flags red, Save refused, draft retained.
    await tester.enterText(titleField, 'Valid');
    await tester.enterText(
      bodyField,
      List<String>.filled(3000, 'w').join(' '),
    );
    await tester.pumpAndSettle();
    expect(find.text('3001 / 3000 MAX'), findsOneWidget);
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('up to 3000 words'), findsOneWidget);
    expect(store.createCalls, 0);
    expect(
      tester.widget<TextField>(bodyField).controller!.text.split(' ').length,
      3000,
    );
  });

  testWidgets(
      'R1 paste guard respects search focus, modal dialog, and busy state',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _ConvertingFakeStore();
    final media = _FakeImageAdapter();
    await tester.pumpWidget(
      LocalWorkspaceApp(storeFactory: () async => store, imageAdapter: media),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();

    // Search focused in wide split pane -> paste not consumed.
    await tester.tap(find.widgetWithText(TextField, 'Search notes'));
    await tester.pumpAndSettle();
    expect(media.simulatePaste(() async => _tinyJpegBytes), isFalse);
    await tester.pumpAndSettle();
    expect(media.compressCalls, 0);

    // Focus Body -> paste accepted and inserts image.
    await tester.tap(find.widgetWithText(TextField, 'Body'));
    await tester.pumpAndSettle();
    expect(media.simulatePaste(() async => _tinyJpegBytes), isTrue);
    await tester.pumpAndSettle();
    expect(media.compressCalls, 1);
    expect(find.text('Add image (1/3)'), findsOneWidget);

    // Modal dialog open (Shortcuts) -> paste not consumed.
    await tester.tap(find.text('Shortcuts'));
    await tester.pumpAndSettle();
    expect(find.text('Keyboard shortcuts'), findsOneWidget);
    expect(media.simulatePaste(() async => _tinyJpegBytes), isFalse);
    await tester.pumpAndSettle();
    expect(media.compressCalls, 1);
    await tester.tap(find.widgetWithText(ElevatedButton, 'Close'));
    await tester.pumpAndSettle();

    // Focus Add tag -> paste not consumed.
    await tester.tap(find.widgetWithText(TextField, 'Add tag'));
    await tester.pumpAndSettle();
    expect(media.simulatePaste(() async => _tinyJpegBytes), isFalse);
    await tester.pumpAndSettle();
    expect(media.compressCalls, 1);
  });

  testWidgets(
      'R4 pending valid tag commits on Save/Ctrl+Enter/retry and invalid tag blocks writes',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _ConvertingFakeStore();
    await tester.pumpWidget(
      LocalWorkspaceApp(storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    // 1. Valid pending tag commits on Save.
    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Title'), 'First');
    await tester.enterText(find.widgetWithText(TextField, 'Add tag'), 'topic');
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.createCalls, 1);
    expect(
      LocalNoteDocument.fromRecord(store.records.values.single).tags,
      <String>['topic'],
    );
    expect(find.text('#topic'), findsOneWidget);

    // 2. Valid pending tag commits via Ctrl+Enter.
    await tester.enterText(find.widgetWithText(TextField, 'Add tag'), 'second');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(store.updateCalls, 1);
    expect(
      LocalNoteDocument.fromRecord(store.records.values.single).tags,
      <String>['topic', 'second'],
    );

    // 2b. Valid pending tag survives a storage error and commits on Retry.
    store.failNextUpdate = true;
    await tester.enterText(
        find.widgetWithText(TextField, 'Add tag'), 'retried');
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.updateCalls, 2);
    expect(find.text('#retried'), findsOneWidget);
    expect(
      LocalNoteDocument.fromRecord(store.records.values.single).tags,
      <String>['topic', 'second'],
    );
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.updateCalls, 3);
    expect(
      LocalNoteDocument.fromRecord(store.records.values.single).tags,
      <String>['topic', 'second', 'retried'],
    );

    // 3. Invalid pending tag blocks Save, Ctrl+Enter, and Cancel triggers discard guard.
    const tooLong = '1234567890123456';
    await tester.enterText(find.widgetWithText(TextField, 'Add tag'), tooLong);
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(store.updateCalls, 3);
    expect(find.text(kLocalTagLengthMessage), findsOneWidget);
    expect(find.textContaining('Fix or clear the pending tag'), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Add tag'))
          .controller!
          .text,
      tooLong,
    );

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(store.updateCalls, 3);
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Add tag'))
          .controller!
          .text,
      tooLong,
    );

    await tester.ensureVisible(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Discard unsaved changes?'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Keep editing'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'Add tag'))
          .controller!
          .text,
      tooLong,
    );
  });

  testWidgets(
      'R4 Save as copy blocks invalid tag and commits valid pending tag',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _ConvertingFakeStore();
    const id = '00000000-0000-4000-8000-00000000c439';
    final now = nextLocalTimestampUtc();
    store.seed(
      LocalNoteRecord(
        id: id,
        kind: NoteKind.text,
        title: 'Base',
        body: 'Original',
        items: const <LocalTodoItem>[],
        pinned: false,
        important: false,
        deleted: false,
        createdAt: now,
        updatedAt: now,
        locked: false,
        unsupported: false,
        contentSig: 'sig_1',
      ),
    );
    await tester.pumpWidget(
      LocalWorkspaceApp(storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Base'));
    await tester.pumpAndSettle();
    // Simulate external change from another tab.
    store.seed(
      LocalNoteRecord(
        id: id,
        kind: NoteKind.text,
        title: 'Base',
        body: 'External edit',
        items: const <LocalTodoItem>[],
        pinned: false,
        important: false,
        deleted: false,
        createdAt: now,
        updatedAt: nextLocalTimestampUtc(priorIso: now),
        locked: false,
        unsupported: false,
        contentSig: 'sig_2',
      ),
    );
    await tester.enterText(
        find.widgetWithText(TextField, 'Body'), 'Local edit');
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ElevatedButton, 'Save as copy'), findsOneWidget);

    // Invalid pending tag blocks Save as copy.
    await tester.enterText(
      find.widgetWithText(TextField, 'Add tag'),
      '1234567890123456',
    );
    await tester.ensureVisible(
      find.widgetWithText(ElevatedButton, 'Save as copy'),
    );
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save as copy'));
    await tester.pumpAndSettle();
    expect(store.createCalls, 0);
    expect(find.text(kLocalTagLengthMessage), findsOneWidget);

    // Fix tag to valid pending text -> Save as copy commits it.
    await tester.enterText(find.widgetWithText(TextField, 'Add tag'), 'copied');
    await tester.ensureVisible(
      find.widgetWithText(ElevatedButton, 'Save as copy'),
    );
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save as copy'));
    await tester.pumpAndSettle();
    expect(store.createCalls, 1);
    final copy = store.records.values.firstWhere((r) => r.id != id);
    expect(LocalNoteDocument.fromRecord(copy).tags, <String>['copied']);
  });

  testWidgets(
      'R5 explicit emoji and Indic tags are searchable by displayed label',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final store = _ConvertingFakeStore();
    await tester.pumpWidget(
      LocalWorkspaceApp(storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Title'), 'Launch');
    for (final tag in <String>['🚀', 'किं']) {
      await tester.enterText(find.widgetWithText(TextField, 'Add tag'), tag);
      await tester.tap(find.widgetWithText(OutlinedButton, 'Add tag'));
      await tester.pumpAndSettle();
    }
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await tester.pumpAndSettle();

    for (final q in <String>['#🚀', '#किं']) {
      await tester.enterText(find.widgetWithText(TextField, 'Search notes'), q);
      await tester.pumpAndSettle();
      expect(find.text('RESULTS (1)'), findsOneWidget, reason: 'Failed for $q');
    }
  });
  for (final mode in ['late-paste','tag-pending','tag-invalid','emoji-search','added-tag-control']) {
    testWidgets('observer editor $mode', (tester) async {
      _setSize(tester, const Size(1280,800));
      final store=_ConvertingFakeStore();
      final media=_FakeImageAdapter();
      await tester.pumpWidget(LocalWorkspaceApp(storeFactory:() async=>store,imageAdapter:media));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ElevatedButton,'Text note'));
      await tester.pumpAndSettle();
      final save=find.widgetWithText(ElevatedButton,'Save');
      if(mode=='late-paste'){
        final read=Completer<Uint8List>();
        media.simulatePaste(()=>read.future);
        await tester.pump();
        expect(tester.widget<ElevatedButton>(save).onPressed,isNull);
        await tester.tap(find.widgetWithText(OutlinedButton,'Cancel'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ElevatedButton,'Text note'));
        await tester.pumpAndSettle();
        read.complete(_tinyJpegBytes);
        await tester.pumpAndSettle();
        expect(media.compressCalls,0);
        expect(find.text('Add image (0/3)'),findsOneWidget);
        expect(store.records,isEmpty);
        return;
      }
      await tester.enterText(find.widgetWithText(TextField,'Title'),'Observer');
      final tag=find.widgetWithText(TextField,'Add tag');
      final name=mode=='emoji-search'?'🚀':mode=='tag-invalid'?'1234567890123456':'topic';
      await tester.enterText(tag,name);
      if(mode!='tag-pending'){
        await tester.tap(find.widgetWithText(OutlinedButton,'Add tag'));
        await tester.pumpAndSettle();
        if(mode!='tag-invalid') expect(find.text('#$name'),findsOneWidget);
      }
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      final field=tester.widget<TextField>(tag).controller!.text;
      final saved=store.records.isNotEmpty && LocalNoteDocument.fromRecord(store.records.values.single).tags.contains(name);
      print('$mode committed=$saved inputRetained=${field==name} writes=${store.records.length}');
      if(mode=='tag-invalid'||mode=='tag-pending'){
        expect(saved || field==name,isTrue,reason:'Save discarded a dirty tag field');
        return;
      }
      expect(saved,isTrue);
      await tester.enterText(find.widgetWithText(TextField,'Search notes'),'#$name');
      await tester.pumpAndSettle();
      expect(find.text('RESULTS (1)'),findsOneWidget,reason:'Explicit tag should be findable by its displayed label');
    });
  }

}
