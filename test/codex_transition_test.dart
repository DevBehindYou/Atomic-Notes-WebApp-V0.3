import 'package:flutter/rendering.dart' show RenderEditable;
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

  for(final mode in ['insets','resize']){
  for(final size in [const Size(640,360),const Size(839,360),const Size(840,360),const Size(1024,360),const Size(320,568)]){
    testWidgets('caret visibility boundaries $mode $size',(tester) async{
      final store=await open(tester);
      await tester.tap(find.textContaining('LongUnbrokenTitle_'));
      await tester.pumpAndSettle();
      tester.platformDispatcher.textScaleFactorTestValue=2.0;
      tester.view.physicalSize=size;
      await tester.pumpAndSettle();
      final body=find.widgetWithText(TextField,'Body');
      await tester.ensureVisible(body);
      await tester.enterText(body,'editing');
      await tester.pumpAndSettle();
            // Only align once after shortening the old multi-line prose, before measuring.
      await tester.ensureVisible(body);
      await tester.pumpAndSettle();
      final misses=<int>[];
      var phase=-1;
      for(final inset in <int>[0,210,222,230,0]){
                phase++;
        if(mode=='insets'){
          tester.view.viewInsets=FakeViewPadding(bottom:inset.toDouble());
        } else {
          tester.view.physicalSize=Size(size.width,size.height-inset);
        }
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds:500));
        await tester.pumpAndSettle();
        final w=tester.widget<TextField>(body);
        final edit=tester.state<EditableTextState>(find.descendant(of:body,matching:find.byType(EditableText)));
        final RenderEditable render=edit.renderEditable;
        final pos=render.localToGlobal(render.getLocalRectForCaret(w.controller!.selection.extent).center);
                var bound=Rect.fromLTWH(0,0,size.width,size.height-inset);
        for(final scroll in find.ancestor(of:body,matching:find.byType(SingleChildScrollView)).evaluate()){
          final box=scroll.findRenderObject() as RenderBox;
          bound=bound.intersect(box.localToGlobal(Offset.zero)&box.size);
        }
        print('$mode phase=$phase size=$size inset=$inset focus=${w.focusNode!.hasFocus} caret=$pos body=${tester.getRect(body)} viewport=$bound');
        if(!bound.contains(pos)||!w.focusNode!.hasFocus) misses.add(phase);
        expect(w.controller!.text,'editing');
        expect(tester.takeException(),isNull);
      }
      expect(store.writeCalls,0);
      expect(misses,isEmpty);
    });
  }
}
}
