import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store_web.dart';
import 'package:cryptography/dart.dart';

@JS('window.location.pathname')
external JSString get _pathname;

@JS('window.fetch')
external JSPromise<JSAny?> _fetch(JSString url, JSObject init);

const String kLegacyTodoId = '00000000-0000-4000-8000-00000000c431';
const String kNativeRichId = '00000000-0000-4000-8000-00000000c432';
const String kMalformedV3Id = '00000000-0000-4000-8000-00000000c433';
const String kLockedId = '00000000-0000-4000-8000-00000000c434';

// Valid tiny 1x1 baseline JPEG matching native NoteImageContent.decode.
const String _kTinyJpegBase64 =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==';

Future<void> _report(String role, Map<String, Object?> payload) async {
  final body = jsonEncode(payload);
  await _fetch(
    '/probe-done?role=$role'.toJS,
    <String, Object?>{
      'method': 'POST',
      'headers': <String, String>{'Content-Type': 'application/json'},
      'body': body,
    }.jsify()! as JSObject,
  ).toDart;
}

String _sha256Hex(List<int> bytes) {
  final digest = const DartSha256().hashSync(bytes).bytes;
  return [for (final b in digest) b.toRadixString(16).padLeft(2, '0')].join();
}

Future<void> _seed() async {
  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final before = await store.read();
    final nativeBody = jsonEncode(<String, Object>{
      'v': 2,
      'tags': <String>['Native'],
      'blocks': <Map<String, Object>>[
        <String, Object>{
          'text': 'Golden prose',
          'checklist': false,
          'done': false,
          'styles': <List<int>>[
            <int>[0, 6, LocalNoteTextStyle.bold | LocalNoteTextStyle.heading],
          ],
        },
        <String, Object>{
          'text': 'Verified check',
          'checklist': true,
          'done': true,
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
    const ts1 = '2026-12-27T01:00:00.000Z';
    const ts2 = '2026-12-27T02:00:00.000Z';
    const ts3 = '2026-12-27T03:00:00.000Z';
    const ts4 = '2026-12-27T04:00:00.000Z';
    await store.commit(before, <ProfileNote>[
      ProfileNote(
        id: kLegacyTodoId,
        kind: NoteKind.todo,
        title: 'Legacy checklist',
        body: '',
        items: const <({String text, bool done})>[
          (text: 'First task', done: true),
          (text: 'Second task', done: false),
        ],
        pinned: true,
        important: true,
        createdAt: ts4,
        updatedAt: ts4,
        dirty: true,
      ),
      ProfileNote(
        id: kNativeRichId,
        kind: NoteKind.text,
        title: 'Native golden',
        body: nativeBody,
        items: const <({String text, bool done})>[
          (text: kLocalRichFormatMarker, done: false),
        ],
        createdAt: ts3,
        updatedAt: ts3,
        dirty: true,
      ),
      ProfileNote(
        id: kMalformedV3Id,
        kind: NoteKind.text,
        title: 'Future note',
        body: '{"v":3,"tags":["secret-v3"],"blocks":[]}',
        items: const <({String text, bool done})>[
          (text: 'atomic-notes:rich-document:v3', done: false),
        ],
        createdAt: ts2,
        updatedAt: ts2,
        dirty: true,
      ),
      ProfileNote(
        id: kLockedId,
        kind: NoteKind.text,
        title: 'LOCKED-C43-TITLE',
        body: 'LOCKED-C43-BODY',
        remoteProtected: true,
        createdAt: ts1,
        updatedAt: ts1,
        dirty: false,
      ),
    ]);
  } finally {
    store.close();
  }
  await _report('seed', <String, Object?>{'ok': true});
}

Future<void> _inspect(String role) async {
  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final snap = await store.read();
    final legacy = snap.notes[kLegacyTodoId];
    final native = snap.notes[kNativeRichId];
    final v3 = snap.notes[kMalformedV3Id];
    final locked = snap.notes[kLockedId];

    var legacyConverted = false;
    var legacyTagCount = 0;
    var legacyHasBold = false;
    var legacyHasDoneCheck = false;
    var legacyHasConvertedProse = false;
    var legacyImageCount = 0;
    var legacyImageRawBytes = 0;
    String? legacyImageSha256;
    var legacySecondEdit = false;

    if (legacy != null &&
        legacy.kind == NoteKind.text &&
        legacy.items.length == 1 &&
        legacy.items.single.text == kLocalRichFormatMarker) {
      legacyConverted = true;
      final doc = LocalNoteDocument.fromFields(
        kind: legacy.kind,
        body: legacy.body,
        items: <LocalTodoItem>[
          for (final item in legacy.items)
            LocalTodoItem(text: item.text, done: item.done),
        ],
      );
      legacyTagCount = doc.tags.length;
      for (final line in doc.lines) {
        if (line.isImage) {
          legacyImageCount++;
          final raw = Uint8List.fromList(base64Decode(line.imageBase64!));
          legacyImageRawBytes = raw.length;
          legacyImageSha256 = _sha256Hex(raw);
        } else {
          if (line.styles
              .any((r) => (r.flags & LocalNoteTextStyle.bold) != 0)) {
            legacyHasBold = true;
          }
          if (line.isChecklist && line.done) {
            legacyHasDoneCheck = true;
          }
          if (!line.isChecklist && line.text.contains('Second task')) {
            legacyHasConvertedProse = true;
          }
          if (line.text.contains('Second edit ok')) {
            legacySecondEdit = true;
          }
        }
      }
    }

    var nativeEdited = false;
    if (native != null &&
        native.items.length == 1 &&
        native.items.single.text == kLocalRichFormatMarker) {
      nativeEdited = native.body.contains('Golden prose');
    }

    final v3Preserved = v3 != null &&
        v3.items.length == 1 &&
        v3.items.single.text == 'atomic-notes:rich-document:v3' &&
        v3.body == '{"v":3,"tags":["secret-v3"],"blocks":[]}';
    final lockedPreserved = locked != null && locked.remoteProtected;

    await _report(role, <String, Object?>{
      'ok': true,
      'noteCount': snap.notes.length,
      'legacyConverted': legacyConverted,
      'legacyPinned': legacy?.pinned ?? false,
      'legacyImportant': legacy?.important ?? false,
      'legacyTagCount': legacyTagCount,
      'legacyHasBold': legacyHasBold,
      'legacyHasDoneCheck': legacyHasDoneCheck,
      'legacyHasConvertedProse': legacyHasConvertedProse,
      'legacyImageCount': legacyImageCount,
      'legacyImageRawBytes': legacyImageRawBytes,
      'legacyImageSha256': legacyImageSha256,
      'legacySecondEdit': legacySecondEdit,
      'nativeValid': nativeEdited,
      'v3Preserved': v3Preserved,
      'lockedPreserved': lockedPreserved,
    });
  } finally {
    store.close();
  }
}

Future<void> _externalEdit() async {
  final store = await LocalProfileNotesStore.open();
  try {
    final snap = await store.readSnapshot();
    final target = snap.byId(kLegacyTodoId);
    if (target == null) {
      throw StateError('Missing target note');
    }
    final doc = LocalNoteDocument.fromRecord(target);
    doc.insertTextAfter(doc.lines.length - 1);
    doc.replaceText(doc.lines.length - 1, 'External tab update');
    final draft = doc.toDraft(
      id: target.id,
      title: 'Legacy checklist external',
      pinned: target.pinned,
      important: target.important,
    );
    await store.updateNote(expected: target, draft: draft);
  } finally {
    store.close();
  }
  await _report('external', <String, Object?>{'ok': true});
}

Future<void> main() async {
  final path = _pathname.toDart;
  final role = path == '/seed'
      ? 'seed'
      : path == '/external'
          ? 'external'
          : path.startsWith('/inspect-')
              ? path.substring(1)
              : 'inspect';
  try {
    if (role == 'seed') {
      await _seed();
    } else if (role == 'external') {
      await _externalEdit();
    } else {
      await _inspect(role);
    }
  } catch (error) {
    await _report(role, <String, Object?>{
      'ok': false,
      'errorType': error.runtimeType.toString(),
    });
  }
}
