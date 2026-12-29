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
  }) : records = List<LocalNoteRecord>.of(seed);

  final List<LocalNoteRecord> records;
  final LocalStoreFailure? failUpdateWith;
  int writeCalls = 0; Completer<LocalNotesSnapshot>? reading;

  @override
  Future<LocalNotesSnapshot> readSnapshot() async =>
      reading == null ? LocalNotesSnapshot(records) : await reading!.future;

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    writeCalls++;
    throw const LocalStoreException(LocalStoreFailure.storageError);
  }

  @override
  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) async {
    writeCalls++;
    throw LocalStoreException(failUpdateWith ?? LocalStoreFailure.conflict);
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
  Future<_A11yFakeStore> open(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280,800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final store = _A11yFakeStore(_seedMixed());
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();
    return store;
  }

  testWidgets('observer active filter, focus and tag input reflow', (tester) async {
    final store = await open(tester);
    final search = find.widgetWithText(TextField,'Search notes');
    await tester.enterText(search,'no matches 8181');
    await tester.pumpAndSettle();
    expect(find.text('No matching notes.'),findsOneWidget);
    await tester.enterText(search,'LongUnbrokenTitle');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilterChip,'Pinned'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();
    final tag = find.widgetWithText(TextField,'Add tag');
    await tester.ensureVisible(tag);
    await tester.enterText(tag,'unsaved');
    await tester.pumpAndSettle();
    final node = tester.widget<TextField>(tag).focusNode!;
    final ctrl = tester.widget<TextField>(tag).controller!;
    ctrl.selection = const TextSelection(baseOffset:1,extentOffset:4);
    final lost=<int>[];
    for(final width in [1280,840,839,480,479,390,320,640,768,1024,1280]) {
      tester.view.physicalSize=Size(width.toDouble(),width==640 ? 360 : 800);
      await tester.pumpAndSettle();
      final rect = tester.getRect(tag);
      print('tag $width focus=${node.hasFocus} rect=$rect selection=${ctrl.selection} writes=${store.writeCalls}');
      if(!node.hasFocus || !tag.hitTestable().evaluate().isNotEmpty) lost.add(width);
      expect(ctrl.text,'unsaved');
      expect(ctrl.selection, const TextSelection(baseOffset:1,extentOffset:4));
    }
    expect(store.writeCalls,0);
    expect(tester.widget<TextField>(search).controller!.text, 'LongUnbrokenTitle');
    expect(lost,isEmpty);
  });

  testWidgets('observer actual keyboard focus on chips', (tester) async {
    final store = await open(tester);
    final all=find.widgetWithText(ChoiceChip,'All');
    final pin=find.widgetWithText(FilterChip,'Pinned');
    for(final target in [all,pin]){
      final raw = find.descendant(of:target,matching:find.byType(RawChip));
      final material = find.descendant(of:raw, matching:find.byType(Material)).first;

      for(int i=0;i<24;i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        if(tester.getSemantics(target).flagsCollection.isFocused == Tristate.isTrue) break;
      }
      final m=tester.widget<Material>(material);
      print('chip ${target==all?"All":"Pinned"} focused=${tester.getSemantics(target).flagsCollection.isFocused} resolved shape=${m.shape} fill=${m.color}');
    }
    expect(store.writeCalls,0);
  });

  testWidgets('observer keyboard only viewer and switch', (tester) async {
    final store = await open(tester);
    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();
    final sw=find.byType(Switch).first;
    await tester.ensureVisible(sw);
    final initial = tester.widget<Switch>(sw).value;
    await tester.tap(sw);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(sw).value,!initial);
    await tester.tap(find.text('Pinned').last);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(sw).value,initial);
    final img=find.textContaining('IMAGE 1 OF 3');
    await tester.ensureVisible(img);
    await tester.tap(img);
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    await tester.runAsync(()=>Future<void>.delayed(const Duration(milliseconds:350)));
    await tester.pumpAndSettle();
    for (int i=0;i<9;i++){
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final pill=find.descendant(of:find.byTooltip('Reset zoom'),matching:find.byType(FilledButton));
      final mat = find.descendant(of:pill,matching:find.byType(Material)).first;
      final m=tester.widget<Material>(mat);
      print('reset $i focused=${tester.getSemantics(pill).flagsCollection.isFocused} shape=${m.shape} fill=${m.color}');
      if (tester.getSemantics(find.byTooltip('Zoom in')).flagsCollection.isFocused == Tristate.isTrue) {
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        print('activated zoom via Enter');
      }
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(store.writeCalls,0);
  });
  testWidgets('observer busy semantics', (tester) async {
    final store=await open(tester);
    store.reading=Completer<LocalNotesSnapshot>();
    await tester.tap(find.text('Refresh'));
    await tester.pump();
    expect(find.byType(LinearProgressIndicator),findsOneWidget);
    print('ordinary busy label ${find.bySemanticsLabel(RegExp("Syncing|Refreshing|Working|Loading")).evaluate().length}');
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    tester.platformDispatcher.accessibilityFeaturesTestValue=const FakeAccessibilityFeatures(disableAnimations:true);
    await tester.pump();
    await tester.pump();
    print('reduced busy label ${find.bySemanticsLabel(RegExp("Syncing|Refreshing|Working|Loading")).evaluate().length}, progress ${find.byType(LinearProgressIndicator).evaluate().length}');
    store.reading!.complete(LocalNotesSnapshot(store.records));
    await tester.pumpAndSettle();
  });
  for(final inset in [0,210,222,230]){
  testWidgets('observer constrained $inset keyboard and large text', (tester) async {
    await open(tester);
    await tester.tap(find.textContaining('LongUnbrokenTitle_'));
    await tester.pumpAndSettle();
    tester.platformDispatcher.textScaleFactorTestValue=2.0;
    final body=find.widgetWithText(TextField,'Body');
    await tester.ensureVisible(body);
    await tester.enterText(body,'draft still editing');
    await tester.pumpAndSettle();
    tester.view.physicalSize=const Size(640,360);
    tester.view.viewInsets=FakeViewPadding(bottom:inset.toDouble());
    await tester.pumpAndSettle();
    print('header ${tester.getRect(find.text("OFFLINE WORKSPACE"))}');
    print('editor viewport ${tester.getRect(find.byType(SingleChildScrollView).first)}');
    expect(tester.takeException(),isNull);
    expect(tester.getSize(find.byType(SingleChildScrollView).first).height,greaterThan(0));
  });
  }
}

