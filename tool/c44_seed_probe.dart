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

@JS('window.location.search')
external JSString get _search;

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

String _sha256Hex(List<int> bytes) {
  final digest = const DartSha256().hashSync(bytes).bytes;
  return [for (final b in digest) b.toRadixString(16).padLeft(2, '0')].join();
}

String _idFor(int idx) =>
    '00000000-0000-4000-8000-${idx.toRadixString(16).padLeft(12, '0')}';

/// Extracts a deterministic base64 JPEG list posted by the Python harness (real
/// valid baseline JPEGs with distinct pixel patterns <= 60,000 raw bytes each).
Future<List<String>> _fetchImages() async {
  final resp = await _fetch(
    '/fixtures/images.json'.toJS,
    <String, Object?>{'method': 'GET'}.jsify()! as JSObject,
  ).toDart;
  final jsResp = resp! as _FetchResponse;
  final text = (await jsResp.text().toDart).toDart;
  final decoded = jsonDecode(text) as List<dynamic>;
  return decoded.cast<String>();
}

extension type _FetchResponse._(JSObject _) implements JSObject {
  external JSPromise<JSString> text();
}

String _near3000WordBody() {
  final buf = StringBuffer();
  for (var i = 0; i < 2940; i++) {
    if (i > 0) buf.write(i % 24 == 0 ? '\n' : ' ');
    buf.write('word$i');
  }
  return buf.toString();
}

String _digestNotes(
  Iterable<ProfileNote> notes, {
  String? excludeId,
}) {
  final sorted = notes.where((n) => n.id != excludeId).toList()
    ..sort((a, b) => a.id.compareTo(b.id));
  final canonical = <Map<String, Object?>>[
    for (final n in sorted)
      <String, Object?>{
        'id': n.id,
        'kind': n.kind.name,
        'title': n.title,
        'body': n.body,
        'items': <Map<String, Object?>>[
          for (final i in n.items) <String, Object?>{'t': i.text, 'd': i.done},
        ],
        'pinned': n.pinned,
        'important': n.important,
        'deleted': n.deleted,
        'locked': n.locked,
        'contentSig': n.contentSig,
        'updatedAt': n.updatedAt,
      },
  ];
  return _sha256Hex(utf8.encode(jsonEncode(canonical)));
}

String _isoFor(int minutesAgo) => DateTime.utc(2026, 12, 27, 12, 0, 0)
    .subtract(Duration(minutes: minutesAgo))
    .toIso8601String();

Future<void> _seed() async {
  final images = await _fetchImages();
  if (images.length < 18) {
    throw StateError('Expected >= 18 distinct synthetic JPEGs');
  }
  for (final img in images) {
    final decoded = LocalNoteImageContent.decode(
      img,
      maxBytes: kLocalMaxNewImageBytes,
    );
    if (decoded.isEmpty || decoded.length > kLocalMaxNewImageBytes) {
      throw StateError('Invalid synthetic JPEG');
    }
  }

  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final before = await store.read();
    final batch = <ProfileNote>[];

    // 1. 6 distinct 3-image mixed notes (18 unique images) + 2 repeated-image 3-image notes.
    for (var g = 0; g < 6; g++) {
      final ts = _isoFor(g);
      final b0 = images[g * 3];
      final b1 = images[g * 3 + 1];
      final b2 = images[g * 3 + 2];
      final body = jsonEncode(<String, Object>{
        'v': 2,
        'tags': <String>['gallery$g', if (g.isEven) '🚀' else 'किं'],
        'blocks': <Map<String, Object>>[
          <String, Object>{
            'text': 'Gallery note $g intro with styled heading and #alpha.',
            'checklist': false,
            'done': false,
            'styles': <List<int>>[
              <int>[
                0,
                12,
                LocalNoteTextStyle.bold | LocalNoteTextStyle.heading
              ],
            ],
          },
          <String, Object>{
            'text': 'Verify photo set $g',
            'checklist': true,
            'done': g.isEven,
            'styles': <Object>[],
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': b0,
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': b1,
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': b2,
          },
        ],
      });
      batch.add(
        ProfileNote(
          id: _idFor(100 + g),
          createdAt: ts,
          updatedAt: ts,
          kind: NoteKind.text,
          title: 'Gallery3 #$g',
          body: body,
          items: const <({String text, bool done})>[
            (text: kLocalRichFormatMarker, done: false),
          ],
          pinned: g == 0,
          important: g < 2,
        ),
      );
    }

    // 2 repeated-image 3-image notes (shares images[0..2] with Gallery3 #0).
    for (var r = 0; r < 2; r++) {
      final ts = _isoFor(10 + r);
      final body = jsonEncode(<String, Object>{
        'v': 2,
        'tags': <String>['shared'],
        'blocks': <Map<String, Object>>[
          <String, Object>{
            'text': 'Shared image note $r referencing cached thumbnails.',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': images[0],
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': images[1],
          },
          <String, Object>{
            'text': '',
            'checklist': false,
            'done': false,
            'styles': <Object>[],
            'image': images[2],
          },
        ],
      });
      batch.add(
        ProfileNote(
          id: _idFor(110 + r),
          createdAt: ts,
          updatedAt: ts,
          kind: NoteKind.text,
          title: 'Shared3 #$r',
          body: body,
          items: const <({String text, bool done})>[
            (text: kLocalRichFormatMarker, done: false),
          ],
        ),
      );
    }

    // 1 near-3,000-word mixed note with styles, tag, checklist, and 1 image.
    final longTs = _isoFor(15);
    final longText = _near3000WordBody();
    final longBody = jsonEncode(<String, Object>{
      'v': 2,
      'tags': <String>['longform', 'alpha'],
      'blocks': <Map<String, Object>>[
        <String, Object>{
          'text': longText,
          'checklist': false,
          'done': false,
          'styles': <List<int>>[
            <int>[0, 12, LocalNoteTextStyle.bold],
            <int>[15, 28, LocalNoteTextStyle.italic],
          ],
        },
        <String, Object>{
          'text': 'Review longform draft',
          'checklist': true,
          'done': false,
          'styles': <Object>[],
        },
        <String, Object>{
          'text': '',
          'checklist': false,
          'done': false,
          'styles': <Object>[],
          'image': images[17],
        },
      ],
    });
    batch.add(
      ProfileNote(
        id: _idFor(120),
        createdAt: longTs,
        updatedAt: longTs,
        kind: NoteKind.text,
        title: 'Longform 2940w',
        body: longBody,
        items: const <({String text, bool done})>[
          (text: kLocalRichFormatMarker, done: false),
        ],
        pinned: true,
      ),
    );

    // Remaining 91 editable notes (total 100 editable): mix of plain, legacy to-do,
    // styled, tagged, and multilingual (Devanagari / Japanese / emoji).
    var nextId = 130;
    for (var i = 0; i < 91; i++) {
      final ts = _isoFor(20 + i);
      final mod = i % 5;
      if (mod == 0) {
        batch.add(
          ProfileNote(
            id: _idFor(nextId++),
            createdAt: ts,
            updatedAt: ts,
            kind: NoteKind.todo,
            title: 'Legacy todo $i',
            body: '',
            items: <({String text, bool done})>[
              (text: 'Task A $i', done: i.isEven),
              (text: 'Task B $i', done: false),
              (text: 'Task C $i', done: i % 3 == 0),
            ],
            important: i % 10 == 0,
          ),
        );
      } else if (mod == 1) {
        final richBody = jsonEncode(<String, Object>{
          'v': 2,
          'tags': <String>[if (i % 2 == 0) 'work' else 'हिंदी'],
          'blocks': <Map<String, Object>>[
            <String, Object>{
              'text': 'Styled note $i with 日本語 and café #alpha',
              'checklist': false,
              'done': false,
              'styles': <List<int>>[
                <int>[0, 6, LocalNoteTextStyle.bold],
              ],
            },
          ],
        });
        batch.add(
          ProfileNote(
            id: _idFor(nextId++),
            createdAt: ts,
            updatedAt: ts,
            kind: NoteKind.text,
            title: 'Styled #$i',
            body: richBody,
            items: const <({String text, bool done})>[
              (text: kLocalRichFormatMarker, done: false),
            ],
          ),
        );
      } else {
        batch.add(
          ProfileNote(
            id: _idFor(nextId++),
            createdAt: ts,
            updatedAt: ts,
            kind: NoteKind.text,
            title: 'Plain note $i',
            body:
                'Routine note $i body text with URL https://example.test/$i/#work and #beta.',
          ),
        );
      }
    }

    // Control rows: 1 locked, 1 unsupported rich v3, 2 deleted tombstones.
    final ctlTs = _isoFor(300);
    batch.add(
      ProfileNote(
        id: _idFor(901),
        createdAt: ctlTs,
        updatedAt: ctlTs,
        kind: NoteKind.text,
        title: 'locked-c44-secret',
        body: 'locked-c44-body',
        remoteProtected: true,
      ),
    );
    batch.add(
      ProfileNote(
        id: _idFor(902),
        createdAt: ctlTs,
        updatedAt: ctlTs,
        kind: NoteKind.text,
        title: 'Future v3',
        body: jsonEncode(<String, Object>{
          'v': 3,
          'tags': <String>[],
          'blocks': <Object>[],
        }),
        items: const <({String text, bool done})>[
          (text: 'atomic-notes:rich-document:v3', done: false),
        ],
      ),
    );
    for (var t = 0; t < 2; t++) {
      batch.add(
        ProfileNote(
          id: _idFor(903 + t),
          createdAt: ctlTs,
          updatedAt: ctlTs,
          kind: NoteKind.text,
          title: 'Tombstone $t',
          body: 'deleted-c44-body-$t',
          deleted: true,
        ),
      );
    }

    final after = await store.commit(before, batch);
    final totalImageBytes = images.fold<int>(
      0,
      (sum, b64) => sum + base64Decode(b64).length,
    );
    await _report('seed', <String, Object?>{
      'ok': true,
      'editableCount': 100,
      'lockedCount': 1,
      'unsupportedCount': 1,
      'deletedCount': 2,
      'distinctImages': images.length,
      'distinctImageBytes': totalImageBytes,
      'digest': _digestNotes(after.notes.values),
      'otherNotesDigest':
          _digestNotes(after.notes.values, excludeId: _idFor(120)),
    });
  } finally {
    store.close();
  }
}

Future<void> _inspect(String role) async {
  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final snap = await store.read();
    final visible = snap.notes.values.where((n) => !n.deleted).toList();
    final deleted = snap.notes.values.where((n) => n.deleted).length;
    final locked = visible.where((n) => n.locked).length;
    final longform = snap.notes[_idFor(120)];
    var longformBlockCount = 0;
    var longformImageCount = 0;
    var longformChecklistDone = false;
    var longformHasEditedText = false;
    var longformHasCaretMarker = false;
    if (longform != null) {
      try {
        final decoded = jsonDecode(longform.body) as Map<String, dynamic>;
        final blocks =
            (decoded['blocks'] as List<dynamic>? ?? const <dynamic>[])
                .cast<Map<String, dynamic>>();
        longformBlockCount = blocks.length;
        for (final blk in blocks) {
          final img = blk['image'];
          if (img is String && img.isNotEmpty) {
            longformImageCount++;
          }
          if (blk['checklist'] == true && blk['done'] == true) {
            longformChecklistDone = true;
          }
        }
        if (blocks.isNotEmpty) {
          final text = blocks.first['text'];
          if (text is String) {
            longformHasEditedText =
                text.contains('c44edit') || text.contains('c44eXdit');
            longformHasCaretMarker = text.contains('c44eXdit');
          }
        }
      } catch (_) {
        // Leave false/0 if body cannot be parsed as rich-document v2.
      }
    }
    await _report(role, <String, Object?>{
      'ok': true,
      'visibleCount': visible.length,
      'deletedCount': deleted,
      'lockedCount': locked,
      'digest': _digestNotes(snap.notes.values),
      'otherNotesDigest':
          _digestNotes(snap.notes.values, excludeId: _idFor(120)),
      'longformBlockCount': longformBlockCount,
      'longformImageCount': longformImageCount,
      'longformChecklistDone': longformChecklistDone,
      'longformHasEditedText': longformHasEditedText,
      'longformHasCaretMarker': longformHasCaretMarker,
    });
  } finally {
    store.close();
  }
}

Future<void> main() async {
  final path = _pathname.toDart;
  final search = _search.toDart;
  final role = path == '/seed'
      ? 'seed'
      : (search.contains('role=inspect-final')
          ? 'inspect-final'
          : (search.contains('role=inspect-after')
              ? 'inspect-after'
              : 'inspect'));
  try {
    if (path == '/seed') {
      await _seed();
    } else if (path == '/inspect') {
      await _inspect(role);
    } else {
      await _report('error', <String, Object?>{'ok': false, 'error': 'path'});
    }
  } catch (err) {
    await _report(role, <String, Object?>{
      'ok': false,
      'error': err.toString().substring(
            0,
            err.toString().length.clamp(0, 180),
          ),
    });
  }
}
