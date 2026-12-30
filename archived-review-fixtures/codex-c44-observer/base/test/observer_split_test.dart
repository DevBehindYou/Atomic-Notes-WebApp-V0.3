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
  testWidgets('observer a split head regains its split action on a new newline',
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
    final controller = tester.widget<TextField>(body).controller!;
    controller.value = const TextEditingValue(
      text: 'one\ntwo',
      selection: TextSelection.collapsed(offset: 3),
    );
    await tester.pumpAndSettle();
    final split = find.byTooltip('Split block at cursor');
    expect(split, findsOneWidget);
    await tester.ensureVisible(split);
    await tester.tap(split);
    await tester.pumpAndSettle();
    expect(controller.text, 'one');
    expect(tester.widget<TextField>(find.widgetWithText(TextField, 'Text 2'))
      .controller!.text, '\ntwo');
    expect(split, findsOneWidget);
    tester.widget<TextField>(body).focusNode!.requestFocus();
    await tester.pumpAndSettle();
    controller.value = const TextEditingValue(
      text: 'one\nagain',
      selection: TextSelection.collapsed(offset: 4),
    );
    await tester.pumpAndSettle();
    print('two multiline blocks, visible split actions=${split.evaluate().length}');
    expect(split, findsNWidgets(2));
  });

}
