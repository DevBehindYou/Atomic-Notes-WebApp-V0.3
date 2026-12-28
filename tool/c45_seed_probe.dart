import 'dart:convert';
import 'dart:js_interop';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:cryptography/dart.dart';

@JS('window.location.pathname')
external JSString get _pathname;

@JS('window.fetch')
external JSPromise<JSAny?> _fetch(JSString url, JSObject init);

const String kC45MixedId = '00000000-0000-4000-8000-00000000c451';
const String kC45PlainId = '00000000-0000-4000-8000-00000000c452';
const String kC45TodoId = '00000000-0000-4000-8000-00000000c453';
const String kC45LockedId = '00000000-0000-4000-8000-00000000c454';
const String kC45UnsupportedId = '00000000-0000-4000-8000-00000000c455';

// Valid tiny 1x1 baseline JPEG matching native NoteImageContent.decode.
const String _kTinyJpegBase64 =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==';

Future<void> _report(String role, Map<String, Object?> payload) async {
  await _fetch(
    '/probe-done?role=$role'.toJS,
    <String, Object?>{
      'method': 'POST',
      'headers': <String, String>{'Content-Type': 'application/json'},
      'body': jsonEncode(payload),
    }.jsify()! as JSObject,
  ).toDart;
}

Future<void> _seed() async {
  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final before = await store.read();
    const ts4 = '2026-12-28T04:00:00.000Z';
    const ts3 = '2026-12-28T03:00:00.000Z';
    const ts2 = '2026-12-28T02:00:00.000Z';
    const ts1 = '2026-12-28T01:00:00.000Z';
    const ts0 = '2026-12-28T00:00:00.000Z';

    final mixedBody = jsonEncode(<String, Object>{
      'v': 2,
      'tags': <String>['alpha'],
      'blocks': <Map<String, Object>>[
        <String, Object>{
          'text': 'First prose line\nsecond line',
          'checklist': false,
          'done': false,
          'styles': <List<int>>[
            <int>[0, 5, LocalNoteTextStyle.bold],
          ],
        },
        <String, Object>{
          'text': 'Second prose block',
          'checklist': false,
          'done': false,
          'styles': <Object>[],
        },
        <String, Object>{
          'text': 'Review contrast ratios',
          'checklist': true,
          'done': false,
          'styles': <Object>[],
        },
        <String, Object>{
          'text': '',
          'checklist': false,
          'done': false,
          'styles': <Object>[],
          'image': _kTinyJpegBase64,
        },
      ],
    });

    await store.commit(before, <ProfileNote>[
      ProfileNote(
        id: kC45MixedId,
        kind: NoteKind.text,
        title: 'A11y Mixed Note',
        body: mixedBody,
        items: const <({String text, bool done})>[
          (text: kLocalRichFormatMarker, done: false),
        ],
        pinned: true,
        important: false,
        createdAt: ts4,
        updatedAt: ts4,
        dirty: true,
      ),
      ProfileNote(
        id: kC45PlainId,
        kind: NoteKind.text,
        title: 'A11y Plain Note',
        body: 'Plain body #beta',
        items: const <({String text, bool done})>[],
        createdAt: ts3,
        updatedAt: ts3,
        dirty: true,
      ),
      ProfileNote(
        id: kC45TodoId,
        kind: NoteKind.todo,
        title: 'A11y Checklist Note',
        body: '',
        items: const <({String text, bool done})>[
          (text: 'Verify keyboard focus', done: true),
        ],
        createdAt: ts2,
        updatedAt: ts2,
        dirty: true,
      ),
      ProfileNote(
        id: kC45LockedId,
        kind: NoteKind.text,
        title: 'LOCKED-SENTINEL-C45',
        body: 'LOCKED-SENTINEL-BODY-C45',
        remoteProtected: true,
        createdAt: ts1,
        updatedAt: ts1,
        dirty: false,
      ),
      ProfileNote(
        id: kC45UnsupportedId,
        kind: NoteKind.text,
        title: 'Future C45 note',
        body: '{"v":3,"tags":["secret-v3-c45"],"blocks":[]}',
        items: const <({String text, bool done})>[
          (text: 'atomic-notes:rich-document:v3', done: false),
        ],
        createdAt: ts0,
        updatedAt: ts0,
        dirty: true,
      ),
    ]);
  } finally {
    store.close();
  }
  await _report('seed', <String, Object?>{'ok': true});
}

Future<void> _inspect() async {
  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final snap = await store.read();
    final mixed = snap.notes[kC45MixedId];
    final locked = snap.notes[kC45LockedId];
    final v3 = snap.notes[kC45UnsupportedId];
    var mixedImageCount = 0;
    var mixedHasEditedDraft = false;
    var mixedChecklistDone = false;
    var mixedTagCount = 0;
    if (mixed != null &&
        mixed.items.length == 1 &&
        mixed.items.single.text == kLocalRichFormatMarker) {
      final doc = LocalNoteDocument.fromFields(
        kind: mixed.kind,
        body: mixed.body,
        items: <LocalTodoItem>[
          for (final i in mixed.items)
            LocalTodoItem(text: i.text, done: i.done),
        ],
      );
      mixedTagCount = doc.tags.length;
      for (final line in doc.lines) {
        if (line.isImage) {
          mixedImageCount++;
        } else {
          if (line.text.contains('C45-RESIZE-!OK')) {
            mixedHasEditedDraft = true;
          }
          if (line.isChecklist && line.done) {
            mixedChecklistDone = true;
          }
        }
      }
    }
    await _report('inspect', <String, Object?>{
      'ok': true,
      'noteCount': snap.notes.length,
      'mixedImageCount': mixedImageCount,
      'mixedHasEditedDraft': mixedHasEditedDraft,
      'mixedChecklistDone': mixedChecklistDone,
      'mixedTagCount': mixedTagCount,
      'mixedPinned': mixed?.pinned ?? false,
      'mixedImportant': mixed?.important ?? false,
      'lockedPreserved': locked != null && locked.remoteProtected,
      'v3Preserved': v3 != null &&
          v3.items.length == 1 &&
          v3.items.single.text == 'atomic-notes:rich-document:v3',
    });
  } finally {
    store.close();
  }
}

Future<void> _digest() async {
  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final snap = await store.read();
    final rows = snap.notes.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    final canonical = <Map<String, Object?>>[
      for (final n in rows)
        <String, Object?>{
          'id': n.id,
          'kind': n.kind.name,
          'updatedAt': n.updatedAt,
          'contentSig': n.contentSig,
          'deleted': n.deleted,
          'pinned': n.pinned,
          'important': n.important,
          'locked': n.locked,
        },
    ];
    final hash =
        const DartSha256().hashSync(utf8.encode(jsonEncode(canonical))).bytes;
    final hex =
        [for (final b in hash) b.toRadixString(16).padLeft(2, '0')].join();
    await _report('digest', <String, Object?>{
      'ok': true,
      'noteCount': snap.notes.length,
      'digest': hex,
    });
  } finally {
    store.close();
  }
}

Future<void> main() async {
  try {
    final path = _pathname.toDart;
    if (path == '/seed') {
      await _seed();
    } else if (path == '/digest') {
      await _digest();
    } else if (path == '/inspect') {
      await _inspect();
    } else {
      await _report('unknown', <String, Object?>{'ok': false});
    }
  } catch (error) {
    await _report('error', <String, Object?>{
      'ok': false,
      'type': error.runtimeType.toString(),
    });
  }
}
