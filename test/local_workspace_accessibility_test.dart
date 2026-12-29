import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_note_image_viewer.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:atomic_notes_webapp/theme/app_tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderEditable;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final String _tinyJpeg = base64Encode(
  base64Decode(
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==',
  ),
);

final class _A11yFakeStore implements LocalNotesStore {
  _A11yFakeStore(
    List<LocalNoteRecord> seed, {
    this.failUpdateWith,
    this.allowWrites = false,
  }) : records = List<LocalNoteRecord>.of(seed);

  final List<LocalNoteRecord> records;
  final LocalStoreFailure? failUpdateWith;
  final bool allowWrites;
  int writeCalls = 0;
  Completer<LocalNotesSnapshot>? readGate;
  Completer<LocalNotesSnapshot>? updateGate;
  LocalStoreFailure? nextReadError;

  @override
  Future<LocalNotesSnapshot> readSnapshot() async {
    if (readGate != null) {
      return await readGate!.future;
    }
    if (nextReadError case final err?) {
      nextReadError = null;
      throw LocalStoreException(err);
    }
    return LocalNotesSnapshot(List<LocalNoteRecord>.of(records));
  }

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    writeCalls++;
    if (!allowWrites) {
      throw const LocalStoreException(LocalStoreFailure.storageError);
    }
    const ts = '2026-12-28T12:00:00.000Z';
    final created = LocalNoteRecord(
      id: 'created-$writeCalls',
      kind: draft.kind,
      title: draft.title,
      body: draft.body,
      items: List<LocalTodoItem>.of(draft.items),
      pinned: draft.pinned,
      important: draft.important,
      deleted: false,
      createdAt: ts,
      updatedAt: ts,
      locked: false,
      unsupported: false,
      contentSig: 'sig-created-$writeCalls',
    );
    records.insert(0, created);
    return LocalNotesSnapshot(List<LocalNoteRecord>.of(records));
  }

  @override
  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) async {
    writeCalls++;
    if (updateGate != null) {
      return await updateGate!.future;
    }
    if (!allowWrites) {
      throw LocalStoreException(failUpdateWith ?? LocalStoreFailure.conflict);
    }
    final idx = records.indexWhere((r) => r.id == expected.id);
    if (idx < 0 || records[idx].contentSig != expected.contentSig) {
      throw const LocalStoreException(LocalStoreFailure.conflict);
    }
    records[idx] = LocalNoteRecord(
      id: expected.id,
      kind: draft.kind,
      title: draft.title,
      body: draft.body,
      items: List<LocalTodoItem>.of(draft.items),
      pinned: draft.pinned,
      important: draft.important,
      deleted: expected.deleted,
      createdAt: expected.createdAt,
      updatedAt: '2026-12-28T12:01:00.000Z',
      locked: false,
      unsupported: false,
      contentSig: 'sig-updated-$writeCalls',
    );
    return LocalNotesSnapshot(List<LocalNoteRecord>.of(records));
  }

  @override
  Future<LocalNotesSnapshot> deleteNote({
    required LocalNoteRecord expected,
  }) async {
    writeCalls++;
    throw const LocalStoreException(LocalStoreFailure.storageError);
  }

  @override
  void close() {}
}

List<LocalNoteRecord> _seedMixed() {
  const ts = '2026-12-28T10:00:00.000Z';
  final mixedBody = jsonEncode(<String, Object>{
    'v': 2,
    'tags': <String>['work', 'किं', '日本語'],
    'blocks': <Map<String, Object>>[
      <String, Object>{
        'text': 'First prose block with superlongunbrokenword${'a' * 80} café',
        'checklist': false,
        'done': false,
        'styles': <List<int>>[
          <int>[0, 5, LocalNoteTextStyle.bold],
        ],
      },
      <String, Object>{
        'text': 'Second prose block\nsecond line',
        'checklist': false,
        'done': false,
        'styles': <Object>[],
      },
      <String, Object>{
        'text': 'Checklist one',
        'checklist': true,
        'done': false,
        'styles': <Object>[],
      },
      <String, Object>{
        'text': 'Checklist two',
        'checklist': true,
        'done': true,
        'styles': <Object>[],
      },
      <String, Object>{
        'text': '',
        'checklist': false,
        'done': false,
        'styles': <Object>[],
        'image': _tinyJpeg,
      },
      <String, Object>{
        'text': '',
        'checklist': false,
        'done': false,
        'styles': <Object>[],
        'image': _tinyJpeg,
      },
      <String, Object>{
        'text': '',
        'checklist': false,
        'done': false,
        'styles': <Object>[],
        'image': _tinyJpeg,
      },
    ],
  });
  return <LocalNoteRecord>[
    LocalNoteRecord(
      id: 'mixed-1',
      kind: NoteKind.text,
      title: 'LongUnbrokenTitle_${'X' * 60}_日本語_किं',
      body: mixedBody,
      items: const <LocalTodoItem>[LocalTodoItem(text: kLocalRichFormatMarker)],
      pinned: true,
      important: true,
      deleted: false,
      createdAt: ts,
      updatedAt: ts,
      locked: false,
      unsupported: false,
      contentSig: 'sig-1',
    ),
    LocalNoteRecord(
      id: 'lock-1',
      kind: NoteKind.text,
      title: '',
      body: '',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: ts,
      updatedAt: ts,
      locked: true,
      unsupported: false,
      contentSig: 'sig-l',
    ),
    LocalNoteRecord(
      id: 'unsup-1',
      kind: NoteKind.text,
      title: '',
      body: '',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: ts,
      updatedAt: ts,
      locked: false,
      unsupported: true,
      contentSig: 'sig-u',
    ),
  ];
}

void main() {
  testWidgets(
      'responsive matrix covers 320..1440 including 479/480 and 839/840 at 1.0x and 2.0x with zero overflow',
      (tester) async {
    const viewports = <Size>[
      Size(320, 568),
      Size(390, 844),
      Size(479, 800),
      Size(480, 800),
      Size(640, 360),
      Size(768, 1024),
      Size(839, 800),
      Size(840, 800),
      Size(1024, 768),
      Size(1280, 800),
      Size(1440, 900),
    ];
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    for (final scale in <double>[1.0, 2.0]) {
      for (final size in viewports) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        tester.platformDispatcher.textScaleFactorTestValue = scale;

        final store = _A11yFakeStore(_seedMixed());
        await tester.pumpWidget(
          LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
        );
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: 'List overflow at ${size.width}x${size.height} @${scale}x',
        );

        final headingSize = tester.getSize(find.text('Offline workspace'));
        expect(
          headingSize.width,
          greaterThan(100),
          reason:
              'Heading crushed at ${size.width}x${size.height} @${scale}x (${headingSize.width})',
        );

        if (size.width == 320 || size.width == 480 || size.width == 640) {
          final shortcutsIcon = find.byTooltip('Keyboard shortcuts');
          final shortcutsBtn = find.widgetWithText(OutlinedButton, 'Shortcuts');
          final opener = shortcutsIcon.evaluate().isNotEmpty
              ? shortcutsIcon
              : shortcutsBtn;
          expect(opener, findsOneWidget);
          await tester.tap(opener);
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason:
                'Shortcuts dialog overflow at ${size.width}x${size.height} @${scale}x',
          );
          await tester.tap(find.widgetWithText(ElevatedButton, 'Close'));
          await tester.pumpAndSettle();
        }

        final card = find.descendant(
          of: find.byType(SliverList),
          matching: find.textContaining('LongUnbrokenTitle_'),
        );
        if (card.evaluate().isEmpty) {
          await tester.dragUntilVisible(
            card,
            find.byType(CustomScrollView).first,
            const Offset(0, -240),
          );
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(card);
        await tester.pumpAndSettle();
        expect(card.hitTestable(), findsOneWidget);
        await tester.tap(card);
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: 'Editor overflow at ${size.width}x${size.height} @${scale}x',
        );
        expect(find.widgetWithText(TextField, 'Title'), findsOneWidget);
        if (size.width == 320 && scale == 2.0) {
          final tagField =
              tester.getSize(find.widgetWithText(TextField, 'Add tag'));
          expect(
            tagField.width,
            greaterThan(200),
            reason: 'Add tag input must stack cleanly at 320px @2.0x',
          );
        }
        expect(store.writeCalls, 0);
      }
    }
  });

  testWidgets(
      'semantics expose switch names, unique prose block actions, card selection, header role, single image target, and 44px+ touch targets',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final semHandle = tester.ensureSemantics();
    try {
      final store = _A11yFakeStore(_seedMixed());
      await tester.pumpWidget(
        LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
      );
      await tester.pumpAndSettle();

      // Workspace heading has header semantics role.
      final headingSem = tester.getSemantics(find.text('Offline workspace'));
      expect(headingSem.flagsCollection.isHeader, isTrue);

      await tester.tap(find.byTooltip('Filter notes'));
      await tester.pumpAndSettle();
      // Open mixed note and verify selected card state.
      final card = find.descendant(
        of: find.byType(SliverList),
        matching: find.textContaining('LongUnbrokenTitle_'),
      );
      await tester.tap(card);
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Browse notes'));
      await tester.pumpAndSettle();
      final cardSem = tester.getSemantics(card);
      expect(cardSem.flagsCollection.isSelected, Tristate.isTrue);

      // Pinned and Important switches carry merged accessible labels and toggle via label tap.
      final switches = find.byType(Switch);
      expect(switches, findsNWidgets(2));
      expect(tester.getSemantics(switches.at(0)).label, contains('Pinned'));
      expect(tester.getSemantics(switches.at(1)).label, contains('Important'));
      final pinnedBefore = tester.widget<Switch>(switches.at(0)).value;
      await tester.ensureVisible(find.text('Pinned').last);
      await tester.tap(find.text('Pinned').last);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(switches.at(0)).value, isNot(pinnedBefore));

      // Prose block controls have distinct Body vs Text 2 tooltips.
      expect(find.byTooltip('Move Body up'), findsOneWidget);
      expect(find.byTooltip('Move Text 2 up'), findsOneWidget);
      expect(find.byTooltip('Remove Body'), findsOneWidget);
      expect(find.byTooltip('Remove Text 2'), findsOneWidget);

      // Format and block action controls meet 44x44 minimum target size.
      final boldSize = tester.getSize(find.byTooltip('Bold (Ctrl+B)'));
      expect(boldSize.width, greaterThanOrEqualTo(44));
      expect(boldSize.height, greaterThanOrEqualTo(44));
      final moveSize = tester.getSize(find.byTooltip('Move Body up'));
      expect(moveSize.width, greaterThanOrEqualTo(44));
      expect(moveSize.height, greaterThanOrEqualTo(44));

      // Filter/type chips use padded >=48px vertical tap targets.
      expect(
        tester.getSize(find.widgetWithText(ChoiceChip, 'All')).height,
        greaterThanOrEqualTo(48),
      );
      expect(
        tester.getSize(find.widgetWithText(FilterChip, 'Pinned')).height,
        greaterThanOrEqualTo(48),
      );

      // Image caption InkWell is excluded from focus and semantics so each image has one button stop.
      final captionInkWell = tester.widget<InkWell>(
        find
            .ancestor(
              of: find.textContaining('IMAGE 1 OF 3'),
              matching: find.byType(InkWell),
            )
            .first,
      );
      expect(captionInkWell.canRequestFocus, isFalse);
      expect(captionInkWell.excludeFromSemantics, isTrue);

      // Protected records never leak private text into semantics.
      expect(find.textContaining('locked-c44'), findsNothing);
      expect(store.writeCalls, 0);
    } finally {
      semHandle.dispose();
    }
  });

  testWidgets(
      'conflict liveRegion announces message separately from recovery buttons, empty search uses liveRegion, and over-limit words include text cue',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final semHandle = tester.ensureSemantics();
    try {
      final store = _A11yFakeStore(
        _seedMixed(),
        failUpdateWith: LocalStoreFailure.conflict,
      );
      await tester.pumpWidget(
        LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
      );
      await tester.pumpAndSettle();

      // Empty search result announces via liveRegion.
      await tester.enterText(
        find.widgetWithText(TextField, 'Search notes'),
        'no-such-match-xyz',
      );
      await tester.pumpAndSettle();
      final emptySem = tester.getSemantics(find.text('No matching notes.'));
      expect(emptySem.flagsCollection.isLiveRegion, isTrue);
      await tester.tap(find.byTooltip('Clear search'));
      await tester.pumpAndSettle();

      // Conflict save keeps recovery actions outside the liveRegion node.
      await tester.tap(find.textContaining('LongUnbrokenTitle_'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pumpAndSettle();

      final errText = find.textContaining('This note changed in another tab');
      expect(errText, findsOneWidget);
      expect(tester.getSemantics(errText).flagsCollection.isLiveRegion, isTrue);
      final reloadBtnSem = tester.getSemantics(
        find.widgetWithText(OutlinedButton, 'Reload newer version'),
      );
      expect(reloadBtnSem.flagsCollection.isLiveRegion, isFalse);

      // Over-limit word count adds non-color OVER LIMIT cue.
      final bodyField = find.widgetWithText(TextField, 'Body');
      final bodyCtrl = tester.widget<TextField>(bodyField).controller!;
      bodyCtrl.text = List<String>.generate(3005, (i) => 'w$i').join(' ');
      await tester.pump();
      expect(find.textContaining('OVER LIMIT'), findsOneWidget);
    } finally {
      semHandle.dispose();
    }
  });

  testWidgets(
      'reduced motion replaces indeterminate spinners and image viewer uses high-contrast focus borders',
      (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final imgBytes = base64Decode(_tinyJpeg);
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(320, 568),
          disableAnimations: true,
        ),
        child: MaterialApp(
          home: Scaffold(
            body: LocalNoteImageViewer(
              bytes: imgBytes,
              imageIndex: 1,
              imageCount: 3,
              onRemove: () {},
            ),
          ),
        ),
      ),
    );
    // Before async decode resolves, reduced motion shows static text instead of spinning indicator.
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Loading image…'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Resolve image and verify Escape closes cleanly without overflow at 320x568 @2.0x.
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 80)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Verify focused viewer control renders high-contrast light border (not low-contrast Signal).
    final closeBtn = tester.widget<IconButton>(
      find.descendant(
        of: find.byTooltip('Close image'),
        matching: find.byType(IconButton),
      ),
    );
    final focusedSide = closeBtn.style?.side?.resolve(
      <WidgetState>{WidgetState.focused},
    );
    expect(focusedSide, isNotNull);
    expect(focusedSide!.color, equals(AppColors.paper));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
  });

  testWidgets(
      'theme hintStyle uses slateData (>= 7.6:1 contrast) and dialog destructive defaults stay on safe Cancel',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _A11yFakeStore(_seedMixed());
    await tester.pumpWidget(
      LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    final theme = Theme.of(tester.element(find.byType(Scaffold)));
    expect(theme.inputDecorationTheme.hintStyle?.color, AppColors.slateData);

    // Delete dialog starts focus on safe Cancel button.
    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(find.text('Delete note?'), findsOneWidget);
    final cancelBtn = find.widgetWithText(TextButton, 'Cancel');
    expect(tester.widget<TextButton>(cancelBtn).autofocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Delete note?'), findsNothing);
    expect(store.writeCalls, 0);
  });

  testWidgets(
      'resize across 840/839 and 480/479 preserves unsaved draft, caret, checklist, tags, images, and search filter',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _A11yFakeStore(_seedMixed());
    await tester.pumpWidget(
      LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Filter notes'));
    await tester.pumpAndSettle();
    // Activate Pinned filter and open mixed note.
    await tester.tap(find.widgetWithText(FilterChip, 'Pinned'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();

    // Edit Body text, place caret mid-string, and toggle checklist done state.
    final bodyField = find.widgetWithText(TextField, 'Body');
    final bodyCtrl = tester.widget<TextField>(bodyField).controller!;
    bodyCtrl.value = const TextEditingValue(
      text: 'Edited across breakpoints',
      selection: TextSelection.collapsed(offset: 6),
    );
    await tester.pump();
    final firstCheck = find.byType(Checkbox).first;
    await tester.ensureVisible(firstCheck);
    await tester.tap(firstCheck);
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(firstCheck).value, isTrue);

    // Traverse desktop -> wide/narrow breakpoints -> desktop.
    for (final width in <double>[840, 839, 480, 479, 390, 1280]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    final afterCtrl = tester
        .widget<TextField>(find.widgetWithText(TextField, 'Body'))
        .controller!;
    expect(afterCtrl.text, 'Edited across breakpoints');
    expect(afterCtrl.selection, const TextSelection.collapsed(offset: 6));
    expect(tester.widget<Checkbox>(find.byType(Checkbox).first).value, isTrue);
    expect(find.text('#work'), findsOneWidget);
    expect(find.textContaining('IMAGE 1 OF 3'), findsOneWidget);
    await tester.tap(find.byTooltip('Browse notes'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilterChip>(find.widgetWithText(FilterChip, 'Pinned'))
          .selected,
      isTrue,
    );
    expect(store.writeCalls, 0);
  });

  testWidgets(
      'viewer Remove image opens confirmation defaulting to Cancel and Escape keeps image intact',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _A11yFakeStore(_seedMixed());
    await tester.pumpWidget(
      LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();

    final firstImgThumb = find.textContaining('IMAGE 1 OF 3');
    await tester.ensureVisible(firstImgThumb);
    await tester.tap(firstImgThumb);
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 80)),
    );
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byTooltip('Remove image'), findsOneWidget);

    await tester.tap(find.byTooltip('Remove image'));
    await tester.pumpAndSettle();
    expect(find.text('Remove image?'), findsOneWidget);
    final cancelBtn = find.widgetWithText(TextButton, 'Cancel');
    expect(tester.widget<TextButton>(cancelBtn).autofocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Remove image?'), findsNothing);
    expect(find.textContaining('IMAGE 1 OF 3'), findsOneWidget);
    expect(find.textContaining('IMAGE 3 OF 3'), findsOneWidget);
    expect(store.writeCalls, 0);
  });

  testWidgets(
      'R1 constrained 640x360 at 2.0x with keyboard insets 0/210/222/230 keeps editor usable, hit-testable, and actions reachable',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final store = _A11yFakeStore(_seedMixed());
    await tester.pumpWidget(
      LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();
    tester.platformDispatcher.textScaleFactorTestValue = 2.0;

    final body = find.widgetWithText(TextField, 'Body');
    await tester.ensureVisible(body);
    await tester.enterText(body, 'draft still editing');
    final bodyCtrl = tester.widget<TextField>(body).controller!;
    final bodyFocus = tester.widget<TextField>(body).focusNode!;
    bodyCtrl.selection = const TextSelection(baseOffset: 2, extentOffset: 8);
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(640, 360);
    for (final inset in <double>[0, 210, 222, 230, 0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pumpAndSettle();
      expect(
        tester.takeException(),
        isNull,
        reason: 'Overflow at 640x360 @2.0x inset=$inset',
      );
      expect(
        tester.getSize(find.byType(SingleChildScrollView).first).height,
        greaterThan(0),
        reason: 'Zero-height editor viewport at inset=$inset',
      );

      final bodyAfter = find.widgetWithText(TextField, 'Body');
      final afterCtrl = tester.widget<TextField>(bodyAfter).controller!;
      final afterFocus = tester.widget<TextField>(bodyAfter).focusNode!;
      expect(afterCtrl.text, 'draft still editing');
      expect(
        afterCtrl.selection,
        const TextSelection(baseOffset: 2, extentOffset: 8),
      );
      expect(afterFocus, same(bodyFocus));

      await tester.ensureVisible(bodyAfter);
      await tester.pumpAndSettle();
      final editorViewportBox = find
          .ancestor(
            of: bodyAfter,
            matching: find.byType(SingleChildScrollView),
          )
          .evaluate()
          .first
          .findRenderObject()! as RenderBox;
      final editorViewport = (editorViewportBox.localToGlobal(Offset.zero) &
              editorViewportBox.size)
          .intersect(Rect.fromLTWH(0, 0, 640, 360 - inset));
      final bodyRect = tester.getRect(bodyAfter);
      final visibleBody = bodyRect.intersect(editorViewport);
      expect(
        visibleBody.height,
        greaterThanOrEqualTo(48),
        reason: 'Body visible slice too small at inset=$inset: $visibleBody',
      );
      final hitResult = tester.hitTestOnBinding(visibleBody.center);
      final bodyRender = tester.renderObject(bodyAfter);
      final bodyHit = hitResult.path.any((entry) {
        if (entry.target == bodyRender) return true;
        if (entry.target is RenderObject) {
          var ro = entry.target as RenderObject;
          while (ro.parent != null) {
            ro = ro.parent!;
            if (ro == bodyRender) return true;
          }
        }
        return false;
      });
      expect(
        bodyHit,
        isTrue,
        reason:
            'Body input not hit-testable inside $editorViewport at inset=$inset',
      );

      // Verify Back and Save stay reachable via scrolling.
      final backBtn = find.byTooltip('Back to notes');
      await tester.ensureVisible(backBtn);
      await tester.pumpAndSettle();
      expect(
        backBtn.hitTestable(),
        findsOneWidget,
        reason: 'Back action unreachable at inset=$inset',
      );

      final saveBtn = find.widgetWithText(ElevatedButton, 'Save');
      await tester.ensureVisible(saveBtn);
      await tester.pumpAndSettle();
      expect(
        saveBtn.hitTestable(),
        findsOneWidget,
        reason: 'Save action unreachable at inset=$inset',
      );
    }
    expect(store.writeCalls, 0);
  });

  testWidgets(
      'R2 reduced motion preserves single visible and accessible busy label during loading, refresh, reload, and save including mid-operation toggles',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);

    final semHandle = tester.ensureSemantics();
    try {
      // 1. Initial loading under reduced motion.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      final store = _A11yFakeStore(_seedMixed());
      store.readGate = Completer<LocalNotesSnapshot>();
      await tester.pumpWidget(
        LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Loading local notes...'), findsOneWidget);
      expect(find.bySemanticsLabel('Loading local notes...'), findsOneWidget);

      store.readGate!.complete(LocalNotesSnapshot(store.records));
      store.readGate = null;
      await tester.pumpAndSettle();

      // 2. Refresh: toggle false -> true -> false mid-operation, then resolve with success.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: false);
      await tester.pump();
      store.readGate = Completer<LocalNotesSnapshot>();
      await tester.tap(find.text('Refresh'));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(
        find.bySemanticsLabel('Refreshing local notes…'),
        findsOneWidget,
      );

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('REFRESHING LOCAL NOTES…'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Refreshing local notes…'),
        findsOneWidget,
      );

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: false);
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      store.readGate!.complete(LocalNotesSnapshot(store.records));
      store.readGate = null;
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Refreshing local notes…'), findsNothing);

      // 3. Refresh failure clears busy feedback.
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      store.readGate = Completer<LocalNotesSnapshot>();
      await tester.tap(find.text('Refresh'));
      await tester.pump();
      expect(
        find.bySemanticsLabel('Refreshing local notes…'),
        findsOneWidget,
      );
      store.readGate!.completeError(
        const LocalStoreException(LocalStoreFailure.storageError),
      );
      store.readGate = null;
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Refreshing local notes…'), findsNothing);

      // 4. Save -> conflict -> Reload newer version under reduced motion.
      final mixedCard = find.textContaining('LongUnbrokenTitle_');
      await tester.ensureVisible(mixedCard);
      await tester.pumpAndSettle();
      await tester.tap(mixedCard);
      await tester.pumpAndSettle();
      store.updateGate = Completer<LocalNotesSnapshot>();
      await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.bySemanticsLabel('Saving note…'), findsOneWidget);
      store.updateGate!.completeError(
        const LocalStoreException(LocalStoreFailure.conflict),
      );
      store.updateGate = null;
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('Saving note…'), findsNothing);

      store.readGate = Completer<LocalNotesSnapshot>();
      await tester
          .tap(find.widgetWithText(OutlinedButton, 'Reload newer version'));
      await tester.pump();
      expect(
        find.bySemanticsLabel('Reloading newer version…'),
        findsOneWidget,
      );
      store.readGate!.complete(LocalNotesSnapshot(store.records));
      store.readGate = null;
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel('Reloading newer version…'),
        findsNothing,
      );
    } finally {
      semHandle.dispose();
    }
  });

  testWidgets(
      'R3 keyboard focus distinguishes unselected/selected chips, Reset zoom pill, and keeps narrow Shortcuts name non-duplicated',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final semHandle = tester.ensureSemantics();
    try {
      final store = _A11yFakeStore(_seedMixed());
      await tester.pumpWidget(
        LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
      );
      await tester.pumpAndSettle();

      Future<Material> focusAndReadChip(Finder chipFinder) async {
        final raw = find.descendant(
          of: chipFinder,
          matching: find.byType(RawChip),
        );
        final mat =
            find.descendant(of: raw, matching: find.byType(Material)).first;
        for (var i = 0; i < 32; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
          if (tester.getSemantics(chipFinder).flagsCollection.isFocused ==
              Tristate.isTrue) {
            return tester.widget<Material>(mat);
          }
        }
        fail('Could not focus chip $chipFinder via Tab');
      }

      // Selected ChoiceChip ("All") uses paper inner side + signal outer ring.
      final allChip = find.widgetWithText(ChoiceChip, 'All');
      final allMat = await focusAndReadChip(allChip);
      final allSide = (allMat.shape! as OutlinedBorder).side;
      expect(allSide.color, AppColors.paper);
      expect(allSide.width, 2.0);

      // Unselected ChoiceChip ("Notes") uses signal 2.5px border.
      final notesChip = find.widgetWithText(ChoiceChip, 'Notes');
      final notesMat = await focusAndReadChip(notesChip);
      final notesSide = (notesMat.shape! as OutlinedBorder).side;
      expect(notesSide.color, AppColors.signal);
      expect(notesSide.width, 2.5);

      await tester.tap(find.byTooltip('Filter notes'));
      await tester.pumpAndSettle();
      // Unselected FilterChip ("Pinned") uses signal 2.5px border.
      final pinnedChip = find.widgetWithText(FilterChip, 'Pinned');
      final pinnedUnselectedMat = await focusAndReadChip(pinnedChip);
      final pinnedUnselectedSide =
          (pinnedUnselectedMat.shape! as OutlinedBorder).side;
      expect(pinnedUnselectedSide.color, AppColors.signal);
      expect(pinnedUnselectedSide.width, 2.5);

      // Activate Pinned via Space/Enter and verify selected focused chip uses paper 2px side.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final pinnedRaw = find.descendant(
        of: pinnedChip,
        matching: find.byType(RawChip),
      );
      final pinnedSelectedMat = tester.widget<Material>(
        find.descendant(of: pinnedRaw, matching: find.byType(Material)).first,
      );
      final pinnedSelectedSide =
          (pinnedSelectedMat.shape! as OutlinedBorder).side;
      expect(pinnedSelectedSide.color, AppColors.paper);
      expect(pinnedSelectedSide.width, 2.0);

      // Open mixed note and verify focused InputChip ("#work") uses signal 2.5px border.
      await tester.tap(find.textContaining('LongUnbrokenTitle_'));
      await tester.pumpAndSettle();
      final workChip = find.widgetWithText(InputChip, '#work');
      final workRaw = find.descendant(
        of: workChip,
        matching: find.byType(RawChip),
      );
      final workMatFinder =
          find.descendant(of: workRaw, matching: find.byType(Material)).first;
      var focusedWork = false;
      for (var i = 0; i < 20; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        final m = tester.widget<Material>(workMatFinder);
        final s = (m.shape! as OutlinedBorder).side;
        if (s.color == AppColors.signal && s.width == 2.5) {
          focusedWork = true;
          break;
        }
      }
      expect(focusedWork, isTrue,
          reason: 'Focused InputChip must use 2.5px signal border');

      // Open image viewer, zoom in via keyboard, Tab to Reset zoom pill, verify inverted high-contrast focus.
      final imgThumb = find.textContaining('IMAGE 1 OF 3');
      await tester.ensureVisible(imgThumb);
      await tester.tap(imgThumb);
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 80)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      for (var i = 0; i < 8; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        if (tester
                .getSemantics(find.byTooltip('Zoom in'))
                .flagsCollection
                .isFocused ==
            Tristate.isTrue) {
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          break;
        }
      }
      var resetFocusedCorrectly = false;
      final pill = find.descendant(
        of: find.byTooltip('Reset zoom'),
        matching: find.byType(FilledButton),
      );
      final pillMatFinder =
          find.descendant(of: pill, matching: find.byType(Material)).first;
      for (var i = 0; i < 12; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        final m = tester.widget<Material>(pillMatFinder);
        final side = (m.shape! as OutlinedBorder).side;
        if (m.color == AtomicPalette.black &&
            side.color == AppColors.paper &&
            side.width == 2.0) {
          resetFocusedCorrectly = true;
          break;
        }
      }
      expect(
        resetFocusedCorrectly,
        isTrue,
        reason:
            'Focused Reset zoom pill must invert to #010101 fill with 2px #F6F6F6 border',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // Narrow 320px Shortcuts button has non-duplicated label before and after Escape.
      final cancelEditorBtn = find.widgetWithText(OutlinedButton, 'Cancel');
      await tester.ensureVisible(cancelEditorBtn);
      await tester.pumpAndSettle();
      await tester.tap(cancelEditorBtn);
      await tester.pumpAndSettle();
      tester.view.physicalSize = const Size(320, 568);
      await tester.pumpAndSettle();
      final narrowBtn = find.byTooltip('Keyboard shortcuts');
      expect(narrowBtn, findsOneWidget);
      expect(tester.getSemantics(narrowBtn).label, 'Keyboard shortcuts');
      await tester.tap(narrowBtn);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(tester.getSemantics(narrowBtn).label, 'Keyboard shortcuts');
      expect(store.writeCalls, 0);
    } finally {
      semHandle.dispose();
    }
  });

  ({
    Offset caretCenter,
    Rect viewport,
    bool hasPrimaryFocus,
    TextEditingValue value
  }) inspectCaretBeforeRecovery(
    WidgetTester tester,
    Finder bodyFinder,
    double viewportWidth,
    double usableHeight,
  ) {
    final tf = tester.widget<TextField>(bodyFinder);
    final edit = tester.state<EditableTextState>(
      find.descendant(of: bodyFinder, matching: find.byType(EditableText)),
    );
    final RenderEditable render = edit.renderEditable;
    final caretCenter = render.localToGlobal(
      render.getLocalRectForCaret(tf.controller!.selection.extent).center,
    );
    var bound = Rect.fromLTWH(0, 0, viewportWidth, usableHeight);
    for (final scroll in find
        .ancestor(of: bodyFinder, matching: find.byType(SingleChildScrollView))
        .evaluate()) {
      final box = scroll.findRenderObject()! as RenderBox;
      bound = bound.intersect(box.localToGlobal(Offset.zero) & box.size);
    }
    return (
      caretCenter: caretCenter,
      viewport: bound,
      hasPrimaryFocus: tf.focusNode!.hasPrimaryFocus,
      value: tf.controller!.value,
    );
  }

  for (final noteKind in <String>['new', 'mixed']) {
    for (final scale in <double>[1.0, 2.0]) {
      testWidgets(
          '260/259 fixed-width 1024px transition preserves focus, selection, composing, caret, and direct typing ($noteKind @$scale x)',
          (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetViewInsets);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        final store = _A11yFakeStore(_seedMixed(), allowWrites: true);
        await tester.pumpWidget(
          LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
        );
        await tester.pumpAndSettle();

        if (noteKind == 'new') {
          await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
          await tester.pumpAndSettle();
        } else {
          await tester.tap(find.byTooltip('Filter notes'));
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilterChip, 'Pinned'));
          await tester.pumpAndSettle();
          await tester.tap(find.textContaining('LongUnbrokenTitle_'));
          await tester.pumpAndSettle();
          await tester.tap(find.byTooltip('Browse notes'));
          await tester.pumpAndSettle();
        }

        tester.platformDispatcher.textScaleFactorTestValue = scale;
        tester.view.physicalSize = const Size(1024, 800);
        await tester.pumpAndSettle();

        final body = find.widgetWithText(TextField, 'Body');
        await tester.ensureVisible(body);
        await tester.tap(body);
        await tester.pumpAndSettle();
        final ctrl = tester.widget<TextField>(body).controller!;
        final focusBefore = tester.widget<TextField>(body).focusNode!;
        ctrl.value = const TextEditingValue(
          text: 'synthetic',
          selection: TextSelection.collapsed(offset: 9),
          composing: TextRange(start: 4, end: 9),
        );
        await tester.pumpAndSettle();

        for (final h in <double>[800, 500, 260, 259, 150, 500, 800]) {
          tester.view.physicalSize = Size(1024, h);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final bodyNow = find.widgetWithText(TextField, 'Body');
          final snap = inspectCaretBeforeRecovery(tester, bodyNow, 1024, h);
          expect(
            tester.widget<TextField>(bodyNow).focusNode,
            same(focusBefore),
          );
          expect(
            snap.hasPrimaryFocus,
            isTrue,
            reason: 'Focus lost at 1024x$h ($noteKind @$scale x)',
          );
          expect(
            snap.value.text,
            'synthetic',
            reason: 'Draft lost at 1024x$h',
          );
          expect(
            snap.value.selection,
            const TextSelection.collapsed(offset: 9),
            reason: 'Selection lost at 1024x$h',
          );
          expect(
            snap.value.composing,
            const TextRange(start: 4, end: 9),
            reason: 'Composing range lost at 1024x$h',
          );
          expect(
            snap.viewport.contains(snap.caretCenter),
            isTrue,
            reason:
                'Caret ${snap.caretCenter} outside ${snap.viewport} at 1024x$h ($noteKind @$scale x)',
          );
          if (noteKind == 'mixed') {
            expect(find.textContaining('IMAGE 1 OF 3'), findsOneWidget);
            expect(
              tester.widget<Checkbox>(find.byType(Checkbox).first).value,
              isFalse,
            );
            expect(
              tester
                  .widget<FilterChip>(find.widgetWithText(FilterChip, 'Pinned'))
                  .selected,
              isTrue,
            );
          }
        }

        // Type another character without clicking or tabbing into Body.
        final currentVal = tester.widget<TextField>(body).controller!.value;
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: '${currentVal.text}!',
            selection:
                TextSelection.collapsed(offset: currentVal.text.length + 1),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<TextField>(body).controller!.text,
          'synthetic!',
        );

        // Save via Ctrl+Enter and reload fresh widget tree to confirm persistence.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(store.writeCalls, 1);

        await tester.pumpWidget(
          LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
        );
        await tester.pumpAndSettle();
        final persisted = store.records.firstWhere(
          (r) => noteKind == 'new' ? r.id == 'created-1' : r.id == 'mixed-1',
        );
        expect(persisted.body, contains('synthetic!'));
      });
    }
  }

  for (final noteKind in <String>['new', 'mixed']) {
    for (final scale in <double>[1.0, 2.0]) {
      for (final mode in <String>['insets', 'resize']) {
        for (final size in <Size>[
          const Size(640, 360),
          const Size(1024, 360)
        ]) {
          testWidgets(
              'keyboard open/dismiss keeps caret visible and actions reachable ($noteKind @$scale x $mode ${size.width.toInt()}x${size.height.toInt()})',
              (tester) async {
            tester.view.devicePixelRatio = 1.0;
            tester.view.physicalSize = const Size(1280, 800);
            addTearDown(tester.view.resetDevicePixelRatio);
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetViewInsets);
            addTearDown(
              tester.platformDispatcher.clearTextScaleFactorTestValue,
            );

            final store = _A11yFakeStore(_seedMixed(), allowWrites: true);
            await tester.pumpWidget(
              LocalWorkspaceApp(
                key: UniqueKey(),
                storeFactory: () async => store,
              ),
            );
            await tester.pumpAndSettle();

            if (noteKind == 'new') {
              await tester
                  .tap(find.widgetWithText(ElevatedButton, 'Text note'));
            } else {
              await tester.tap(find.textContaining('LongUnbrokenTitle_'));
            }
            await tester.pumpAndSettle();

            tester.platformDispatcher.textScaleFactorTestValue = scale;
            tester.view.physicalSize = size;
            await tester.pumpAndSettle();

            final body = find.widgetWithText(TextField, 'Body');
            await tester.ensureVisible(body);
            await tester.tap(body);
            await tester.pumpAndSettle();
            final ctrl = tester.widget<TextField>(body).controller!;
            ctrl.value = const TextEditingValue(
              text: 'editing',
              selection: TextSelection.collapsed(offset: 7),
            );
            await tester.pumpAndSettle();
            await tester.ensureVisible(body);
            await tester.pumpAndSettle();

            for (final inset in <double>[
              0,
              100,
              101,
              210,
              222,
              230,
              101,
              100,
              0
            ]) {
              if (mode == 'insets') {
                tester.view.viewInsets = FakeViewPadding(bottom: inset);
              } else {
                tester.view.physicalSize =
                    Size(size.width, size.height - inset);
              }
              await tester.pumpAndSettle();
              await tester.pump(const Duration(milliseconds: 500));
              await tester.pumpAndSettle();
              expect(tester.takeException(), isNull);
              final snap = inspectCaretBeforeRecovery(
                tester,
                body,
                size.width,
                size.height - inset,
              );
              expect(snap.hasPrimaryFocus, isTrue);
              expect(snap.value.text, 'editing');
              expect(
                snap.value.selection,
                const TextSelection.collapsed(offset: 7),
              );
              expect(
                snap.viewport.contains(snap.caretCenter),
                isTrue,
                reason:
                    'Caret ${snap.caretCenter} outside ${snap.viewport} ($noteKind @$scale x $mode $size inset=$inset)',
              );
            }

            // Append without clicking/tabbing, then verify Back & Save reachability.
            tester.testTextInput.updateEditingValue(
              const TextEditingValue(
                text: 'editing!',
                selection: TextSelection.collapsed(offset: 8),
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.widget<TextField>(body).controller!.text, 'editing!');
            final saveBtn = find.widgetWithText(ElevatedButton, 'Save');
            await tester.ensureVisible(saveBtn);
            await tester.pumpAndSettle();
            expect(saveBtn.hitTestable(), findsOneWidget);
            if (size.width < 840) {
              final backBtn = find.byTooltip('Back to notes');
              await tester.ensureVisible(backBtn);
              await tester.pumpAndSettle();
              expect(backBtn.hitTestable(), findsOneWidget);
            }
            await tester.tap(saveBtn);
            await tester.pumpAndSettle();
            final saved = store.records.firstWhere(
              (r) =>
                  noteKind == 'new' ? r.id == 'created-1' : r.id == 'mixed-1',
            );
            expect(saved.body, contains('editing!'));
          });
        }
      }
    }
  }

  testWidgets(
      'transition preserves user scroll offset when caret stays visible and does not steal focus from Search or dialog',
      (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final store = _A11yFakeStore(_seedMixed());
    await tester.pumpWidget(
      LocalWorkspaceApp(key: UniqueKey(), storeFactory: () async => store),
    );
    await tester.pumpAndSettle();

    // Open mixed note and keep focus in Search notes across 800 -> 259 -> 800.
    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Browse notes'));
    await tester.pumpAndSettle();
    final searchField = find.widgetWithText(TextField, 'Search notes');
    await tester.tap(searchField);
    await tester.pumpAndSettle();
    final searchFocus = tester.widget<TextField>(searchField).focusNode!;
    expect(searchFocus.hasPrimaryFocus, isTrue);

    tester.view.physicalSize = const Size(1024, 259);
    await tester.pumpAndSettle();
    expect(searchFocus.hasPrimaryFocus, isTrue);
    tester.view.physicalSize = const Size(1024, 800);
    await tester.pumpAndSettle();
    expect(searchFocus.hasPrimaryFocus, isTrue);

    // Focus Body, scroll slightly while keeping caret visible, resize 800 -> 720, assert scroll unchanged.
    final body = find.widgetWithText(TextField, 'Body');
    await tester.tap(body);
    await tester.pumpAndSettle();
    final scroll = tester.state<ScrollableState>(
      find.ancestor(of: body, matching: find.byType(Scrollable)).first,
    );
    scroll.position.jumpTo(40);
    await tester.pumpAndSettle();
    final offsetBefore = scroll.position.pixels;
    tester.view.physicalSize = const Size(1024, 720);
    await tester.pumpAndSettle();
    expect(scroll.position.pixels, offsetBefore);

    // Open Delete dialog and resize 720 -> 259 -> 800: focus stays inside dialog.
    await tester.ensureVisible(find.widgetWithText(OutlinedButton, 'Delete'));
    await tester.tap(find.widgetWithText(OutlinedButton, 'Delete'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1024, 259);
    await tester.pumpAndSettle();
    expect(find.text('Delete note?'), findsOneWidget);
    expect(tester.widget<TextField>(body).focusNode!.hasPrimaryFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Delete note?'), findsNothing);
    expect(store.writeCalls, 0);
  });
}
