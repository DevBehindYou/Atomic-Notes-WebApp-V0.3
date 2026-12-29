import 'dart:convert';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_note_rich_controller.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_search.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// 18 distinct valid 1x1 baseline JPEGs (unique APP0/COM marker per image so each
// gets a distinct base64 payload and cache key).
final List<String> _distinctJpegs = List<String>.generate(18, (idx) {
  final base = base64Decode(
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==',
  );
  final out = BytesBuilder(copy: false)
    ..add(base.sublist(0, 2))
    ..add(<int>[0xff, 0xfe, 0x00, 0x06, 0x43, 0x34, 0x34, idx])
    ..add(base.sublist(2));
  return base64Encode(out.toBytes());
});

final class _PerfFakeStore implements LocalNotesStore {
  _PerfFakeStore(List<LocalNoteRecord> seed) {
    for (final r in seed) {
      records[r.id] = r;
    }
  }

  final Map<String, LocalNoteRecord> records = <String, LocalNoteRecord>{};
  int writeCalls = 0;

  @override
  Future<LocalNotesSnapshot> readSnapshot() async =>
      LocalNotesSnapshot(records.values.toList());

  @override
  Future<LocalNotesSnapshot> createNote(LocalNoteDraft draft) async {
    writeCalls++;
    throw UnimplementedError();
  }

  @override
  Future<LocalNotesSnapshot> updateNote({
    required LocalNoteRecord expected,
    required LocalNoteDraft draft,
  }) async {
    writeCalls++;
    throw UnimplementedError();
  }

  @override
  Future<LocalNotesSnapshot> deleteNote({
    required LocalNoteRecord expected,
  }) async {
    writeCalls++;
    throw UnimplementedError();
  }

  @override
  void close() {}
}

String _longBody() => List<String>.generate(2940, (i) => 'word$i').join(' ');

List<LocalNoteRecord> _buildCorpus() {
  final out = <LocalNoteRecord>[];
  String iso(int m) => DateTime.utc(2026, 12, 27, 12)
      .subtract(Duration(minutes: m))
      .toIso8601String();
  for (var g = 0; g < 6; g++) {
    final ts = iso(g);
    final body = jsonEncode(<String, Object>{
      'v': 2,
      'tags': <String>['gallery$g'],
      'blocks': <Map<String, Object>>[
        <String, Object>{
          'text': 'Gallery $g #alpha',
          'checklist': false,
          'done': false,
          'styles': <Object>[],
        },
        <String, Object>{
          'text': '',
          'checklist': false,
          'done': false,
          'styles': <Object>[],
          'image': _distinctJpegs[g * 3],
        },
        <String, Object>{
          'text': '',
          'checklist': false,
          'done': false,
          'styles': <Object>[],
          'image': _distinctJpegs[g * 3 + 1],
        },
        <String, Object>{
          'text': '',
          'checklist': false,
          'done': false,
          'styles': <Object>[],
          'image': _distinctJpegs[g * 3 + 2],
        },
      ],
    });
    out.add(
      LocalNoteRecord(
        id: 'g-$g',
        kind: NoteKind.text,
        title: 'Gallery3 #$g',
        body: body,
        items: const <LocalTodoItem>[
          LocalTodoItem(text: kLocalRichFormatMarker),
        ],
        pinned: g == 0,
        important: false,
        deleted: false,
        createdAt: ts,
        updatedAt: ts,
        locked: false,
        unsupported: false,
        contentSig: 'sig_g_$g',
      ),
    );
  }
  final longTs = iso(10);
  out.add(
    LocalNoteRecord(
      id: 'long-1',
      kind: NoteKind.text,
      title: 'Longform 2940w',
      body: jsonEncode(<String, Object>{
        'v': 2,
        'tags': <String>['longform'],
        'blocks': <Map<String, Object>>[
          <String, Object>{
            'text': _longBody(),
            'checklist': false,
            'done': false,
            'styles': <List<int>>[
              <int>[0, 12, LocalNoteTextStyle.bold],
            ],
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': _distinctJpegs[17],
          },
        ],
      }),
      items: const <LocalTodoItem>[
        LocalTodoItem(text: kLocalRichFormatMarker),
      ],
      pinned: true,
      important: false,
      deleted: false,
      createdAt: longTs,
      updatedAt: longTs,
      locked: false,
      unsupported: false,
      contentSig: 'sig_long',
    ),
  );
  for (var i = 0; i < 93; i++) {
    final ts = iso(20 + i);
    out.add(
      LocalNoteRecord(
        id: 'n-$i',
        kind: NoteKind.text,
        title: 'Plain $i',
        body: 'Body $i #beta',
        items: const <LocalTodoItem>[],
        pinned: false,
        important: false,
        deleted: false,
        createdAt: ts,
        updatedAt: ts,
        locked: false,
        unsupported: false,
        contentSig: 'sig_n_$i',
      ),
    );
  }
  return out;
}

void main() {
  test(
      'search index reuses unchanged projections across 1-note snapshot update',
      () {
    final corpus = _buildCorpus();
    final snap1 = LocalNotesSnapshot(corpus);
    final idx1 =
        LocalWorkspaceSearchIndex.fromSnapshot(snap1, snapshotRevision: 1);

    final updated = List<LocalNoteRecord>.of(corpus);
    final changed = updated[50];
    updated[50] = LocalNoteRecord(
      id: changed.id,
      kind: changed.kind,
      title: 'Plain updated',
      body: 'Updated body',
      items: const <LocalTodoItem>[],
      pinned: false,
      important: false,
      deleted: false,
      createdAt: changed.createdAt,
      updatedAt: '2026-12-27T13:00:00.000Z',
      locked: false,
      unsupported: false,
      contentSig: 'sig_n_updated',
    );
    final snap2 = LocalNotesSnapshot(updated);
    final sw = Stopwatch()..start();
    final idx2 = LocalWorkspaceSearchIndex.fromSnapshot(
      snap2,
      snapshotRevision: 2,
      previous: idx1,
    );
    sw.stop();

    var reusedCount = 0;
    for (final rec in snap2.visibleNotes) {
      if (rec.id == changed.id) {
        expect(
          identical(idx1.projectionFor(changed), idx2.projectionFor(rec)),
          isFalse,
        );
      } else if (identical(idx1.projectionFor(rec), idx2.projectionFor(rec))) {
        reusedCount++;
      }
    }
    expect(reusedCount, 99);
    expect(idx2.indexedEditableCount, 100);
    // ignore: avoid_print
    print(
      'C44_INDEX_REUSE reused=$reusedCount/99 update1_us=${sw.elapsedMicroseconds}',
    );
  });

  test('LocalRichNoteController caches styles until text or flags mutate', () {
    final ctrl = LocalRichNoteController(
      text: _longBody(),
      styles: const <LocalStyleRun>[
        LocalStyleRun(0, 12, LocalNoteTextStyle.bold),
      ],
    );
    final first = ctrl.styles;
    final second = ctrl.styles;
    expect(identical(first, second), isTrue);

    // Selection-only move keeps the exact cached list instance.
    ctrl.selection = const TextSelection.collapsed(offset: 10);
    expect(identical(ctrl.styles, first), isTrue);

    // Non-collapsed style toggle invalidates and reflects the change.
    ctrl.selection = const TextSelection(baseOffset: 0, extentOffset: 5);
    ctrl.toggleStyle(LocalNoteTextStyle.italic);
    final third = ctrl.styles;
    expect(identical(third, first), isFalse);
    expect(
      third.first.flags,
      LocalNoteTextStyle.bold | LocalNoteTextStyle.italic,
    );
    ctrl.dispose();
  });

  testWidgets(
      'image cache stays empty after 20 repeated viewer/editor cycles across distinct 3-image notes',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _PerfFakeStore(_buildCorpus());
    final cache = PaintingBinding.instance.imageCache;
    cache.clear();
    cache.clearLiveImages();

    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    final samples = <String>[
      'warm=(${cache.currentSize},${cache.currentSizeBytes},${cache.liveImageCount})',
    ];
    for (var c = 1; c <= 20; c++) {
      final g = (c - 1) % 6;
      await tester.enterText(
        find.widgetWithText(TextField, 'Search notes'),
        'Gallery3 #$g',
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(SliverList),
          matching: find.text('Gallery3 #$g'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 120)),
      );
      await tester.pumpAndSettle();

      final preview = find.bySemanticsLabel(RegExp(r'Image 1 of 3'));
      await tester.ensureVisible(preview);
      await tester.pumpAndSettle();
      expect(preview.hitTestable(), findsOneWidget);
      await tester.tap(preview);
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 180)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Zoom in'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Close image'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.widgetWithText(OutlinedButton, 'Cancel'));
      await tester.tap(find.widgetWithText(OutlinedButton, 'Cancel'));
      await tester.pumpAndSettle();

      if (c == 1 || c == 5 || c == 10 || c == 20) {
        samples.add(
          'c$c=(${cache.currentSize},${cache.currentSizeBytes},${cache.liveImageCount})',
        );
        expect(cache.currentSize, 0, reason: 'Retained cache entries at c$c');
        expect(cache.liveImageCount, 0, reason: 'Live cache entries at c$c');
      }
    }
    // ignore: avoid_print
    print(
        'C44_IMAGE_CACHE_AFTER ${samples.join(' ')} writes=${store.writeCalls}');
    expect(store.writeCalls, 0);
  });

  testWidgets(
      'caret moves and typing in focused 2940-word note do not rebuild image widgets while word count and toolbar update',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _PerfFakeStore(_buildCorpus());
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Search notes'),
      'Longform 2940w',
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(SliverList),
        matching: find.text('Longform 2940w'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 120)),
    );
    await tester.pumpAndSettle();

    // Focus the prose block cleanly via its FocusNode so _activeBlockIndex == 0.
    final bodyField = find.widgetWithText(TextField, 'Body');
    final tf = tester.widget<TextField>(bodyField);
    tf.focusNode!.requestFocus();
    await tester.pumpAndSettle();
    final ctrl = tf.controller!;

    // Caret moves between bold range (offset 2) and unstyled range (offset 50)
    // must update toolbar Bold without rebuilding the Image widget.
    var prevImg = tester.widget<Image>(find.byType(Image).first);
    var imgRebuilds = 0;
    for (var i = 0; i < 10; i++) {
      ctrl.selection = TextSelection.collapsed(offset: i.isEven ? 2 : 50);
      await tester.pump();
      final currImg = tester.widget<Image>(find.byType(Image).first);
      if (!identical(currImg, prevImg)) {
        imgRebuilds++;
        prevImg = currImg;
      }
      final boldBtn = tester.widget<IconButton>(
        find.descendant(
          of: find.byTooltip('Bold (Ctrl+B)'),
          matching: find.byType(IconButton),
        ),
      );
      expect(boldBtn.isSelected, i.isEven);
    }
    expect(imgRebuilds, 0);

    // Typing a word updates the word-count badge without rebuilding Image.
    final beforeWords = find.textContaining('2942 / 3000 MAX');
    expect(beforeWords, findsOneWidget);
    ctrl.value = TextEditingValue(
      text: '${ctrl.text} extra',
      selection: TextSelection.collapsed(offset: ctrl.text.length + 6),
    );
    await tester.pump();
    expect(find.textContaining('2943 / 3000 MAX'), findsOneWidget);
    expect(
      identical(tester.widget<Image>(find.byType(Image).first), prevImg),
      isTrue,
    );
    // ignore: avoid_print
    print('C44_SELECTION_IMAGE_REBUILDS=$imgRebuilds/10');
  });

  testWidgets(
      'splitting a multiline block keeps split-action visibility, focus, and caret synchronized when newlines are added and removed',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = _PerfFakeStore(_buildCorpus());
    await tester.pumpWidget(LocalWorkspaceApp(storeFactory: () async => store));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();

    final body = find.widgetWithText(TextField, 'Body');
    await tester.tap(body);
    await tester.pumpAndSettle();
    final bodyField = tester.widget<TextField>(body);
    final bodyCtrl = bodyField.controller!;
    final bodyFocus = bodyField.focusNode!;
    bodyCtrl.value = const TextEditingValue(
      text: 'one\ntwo',
      selection: TextSelection.collapsed(offset: 3),
    );
    await tester.pumpAndSettle();

    final splitButtons = find.byTooltip('Split block at cursor');
    expect(splitButtons, findsOneWidget);
    await tester.ensureVisible(splitButtons);
    await tester.tap(splitButtons);
    await tester.pumpAndSettle();

    final text2 = find.widgetWithText(TextField, 'Text 2');
    final text2Field = tester.widget<TextField>(text2);
    final text2Ctrl = text2Field.controller!;
    final text2Focus = text2Field.focusNode!;
    expect(bodyCtrl.text, 'one');
    expect(text2Ctrl.text, '\ntwo');
    expect(text2Focus.hasFocus, isTrue);
    expect(splitButtons, findsOneWidget);

    // Reintroduce a newline in the split head: both blocks must offer split,
    // and Body keeps focus and caret position.
    bodyFocus.requestFocus();
    await tester.pumpAndSettle();
    bodyCtrl.value = const TextEditingValue(
      text: 'one\nagain',
      selection: TextSelection.collapsed(offset: 4),
    );
    await tester.pumpAndSettle();
    expect(bodyFocus.hasFocus, isTrue);
    expect(bodyCtrl.selection, const TextSelection.collapsed(offset: 4));
    expect(splitButtons, findsNWidgets(2));

    // Remove the newline from Body: only the tail block remains eligible while
    // Body keeps focus and caret.
    bodyCtrl.value = const TextEditingValue(
      text: 'one again',
      selection: TextSelection.collapsed(offset: 3),
    );
    await tester.pumpAndSettle();
    expect(bodyFocus.hasFocus, isTrue);
    expect(bodyCtrl.selection, const TextSelection.collapsed(offset: 3));
    expect(splitButtons, findsOneWidget);

    // Move to the tail block and remove its newline: zero split controls remain
    // while Text 2 retains focus and caret.
    text2Focus.requestFocus();
    await tester.pumpAndSettle();
    text2Ctrl.value = const TextEditingValue(
      text: 'two',
      selection: TextSelection.collapsed(offset: 2),
    );
    await tester.pumpAndSettle();
    expect(text2Focus.hasFocus, isTrue);
    expect(text2Ctrl.selection, const TextSelection.collapsed(offset: 2));
    expect(splitButtons, findsNothing);
    expect(store.writeCalls, 0);
  });
}
