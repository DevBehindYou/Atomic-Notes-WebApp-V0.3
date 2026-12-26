import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:atomic_notes_webapp/recovery/import_validator.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/recovery/mobile_archive_vectors.dart';

const _time = '2026-11-07T10:00:00.000Z';
const _vault = ArchiveVault(
  encVersion: 1,
  kdfMemory: 65536,
  kdfIterations: 3,
  kdfParallelism: 1,
);
const _secretTitle = 'Private title that must not leak';

String _id(int i) => '0000000$i-0000-4000-8000-00000000000$i';

PortableNote _plain(
  int i, {
  String? title,
  String body = 'Body',
  bool deleted = false,
  bool pinned = false,
  bool important = false,
}) =>
    PortableNote(
      id: _id(i),
      title: title ?? '$_secretTitle $i',
      body: body,
      pinned: pinned,
      important: important,
      deleted: deleted,
      createdAt: _time,
      updatedAt: _time,
    );

/// Builds a valid baseline JPEG padded via a COM segment to [targetBytes].
String _jpegOfSize(int targetBytes) {
  final base = Uint8List.fromList(base64Decode(mobileSyntheticTinyJpegBase64));
  final extra = targetBytes - base.length;
  expect(extra, greaterThanOrEqualTo(4));
  final comLen = extra - 2; // includes 2-byte length field
  final com = Uint8List(extra)
    ..[0] = 0xff
    ..[1] = 0xfe
    ..[2] = (comLen >> 8) & 0xff
    ..[3] = comLen & 0xff;
  // Insert COM right before EOI (2 bytes) / SOS (13 bytes from end).
  final insertAt = base.length - 13;
  final out = BytesBuilder()
    ..add(base.sublist(0, insertAt))
    ..add(com)
    ..add(base.sublist(insertAt));
  return base64Encode(out.toBytes());
}

PortableNote _richNote(int i,
        {required List<Map<String, Object?>> blocks,
        List<String> tags = const []}) =>
    PortableNote(
      id: _id(i),
      title: 'Rich $i',
      body: jsonEncode({'v': 2, 'tags': tags, 'blocks': blocks}),
      items: const [
        (text: ArchiveNoteContentValidator.richFormatMarker, done: false)
      ],
      createdAt: _time,
      updatedAt: _time,
    );

Future<Uint8List> _archive(
  List<ArchiveSource> sources, {
  ArchiveKey? key,
}) async {
  final target = MemoryExportTarget();
  await ExportWriter(clock: () => DateTime.utc(2026, 11, 7, 10))
      .write(target, sources, key: key, vault: _vault);
  return target.committed!;
}

Uint8List _raw(Object? manifest, List<List<int>> entries) {
  final out = BytesBuilder()..add([0x41, 0x54, 0x4e, 0x41, 1, 0]);
  void frame(List<int> payload) {
    out.add((ByteData(4)..setUint32(0, payload.length)).buffer.asUint8List());
    out.add(payload);
  }

  frame(utf8.encode(jsonEncode(manifest)));
  for (final e in entries) {
    frame(e);
  }
  frame(utf8.encode(jsonEncode({'entries': entries.length})));
  return out.toBytes();
}

class _Local implements LocalNotesView {
  _Local([List<PortableNote> notes = const []])
      : notes = {for (final n in notes) n.id: n};
  final Map<String, PortableNote> notes;
  int reads = 0;

  @override
  PortableNote? byId(String id) {
    reads++;
    return notes[id];
  }
}

ArchiveKey _key([int seed = 1]) {
  final random = Random(seed);
  return ArchiveKey.forTesting(
    SecretKey(List<int>.generate(32, (_) => random.nextInt(256))),
    List<int>.generate(16, (_) => random.nextInt(256)),
  );
}

Matcher _code(String code) => throwsA(
      isA<ArchiveFormatException>().having((e) => e.code, 'code', code),
    );

Future<ImportPreview> _inspect(
  List<int> bytes, {
  _Local? local,
  ArchiveKey? key,
}) =>
    ImportValidator.inspect(
      ArchiveByteSource.bytes(bytes),
      local: local ?? _Local(),
      unlock: key == null ? null : (_) async => key,
    );

void main() {
  group('valid cross-platform archives', () {
    test(
        'mobile plain fixture validates counts, tags, JPEG, task-lines, and tombstone',
        () async {
      final preview = await _inspect(base64Decode(mobilePlainArchiveBase64));
      expect(preview.locked, isFalse);
      expect(preview.encrypted, isFalse);
      expect(
        [
          preview.total,
          preview.live,
          preview.deleted,
          preview.checklists,
          preview.images,
          preview.sealed,
        ],
        [5, 4, 1, 1, 1, 0],
      );
      expect(preview.issues, isEmpty);
      expect(preview.canRestore, isTrue);
      expect(preview.digest, hasLength(64));
    });

    test(
        'mobile archive with sealed row reports sealed_unsupported and blocks restore',
        () async {
      final preview =
          await _inspect(base64Decode(mobileArchiveWithSealedBase64));
      expect(preview.total, 6);
      expect(preview.sealed, 1);
      expect(preview.issues.single.code, 'sealed_unsupported');
      expect(preview.canRestore, isFalse);
    });

    test('comparison distinguishes identical, added, and conflicting notes',
        () async {
      final bytes = await _archive([
        ArchiveSource(_plain(1)),
        ArchiveSource(_plain(2, deleted: true)),
        ArchiveSource(
          PortableNote(
            id: _id(3),
            kind: NoteKind.todo,
            items: const [(text: 'Task', done: true)],
            pinned: true,
            important: true,
            createdAt: _time,
            updatedAt: _time,
          ),
        ),
      ]);
      final local = _Local([
        _plain(1),
        _plain(3, title: 'Changed locally'),
      ]);
      final preview = await _inspect(bytes, local: local);
      expect(preview.unchanged, [_id(1)]);
      expect(preview.added, [_id(2)]);
      expect(preview.conflicts, [_id(3)]);
      expect(preview.canRestore, isTrue);
    });

    test('locked preview reveals nothing and never touches local notes',
        () async {
      final key = _key();
      final bytes = await _archive([ArchiveSource(_plain(1))], key: key);
      final local = _Local([_plain(1)]);
      final locked = await _inspect(bytes, local: local);
      expect(locked.locked, isTrue);
      expect(locked.encrypted, isTrue);
      expect(locked.canRestore, isFalse);
      expect(
        [
          locked.total,
          locked.added,
          locked.issues,
          locked.digest,
          locked.localPreimages,
        ],
        [0, isEmpty, isEmpty, isNull, isEmpty],
      );
      expect(local.reads, 0);
      final unlocked = await _inspect(bytes, local: local, key: key);
      expect(unlocked.total, 1);
      expect(unlocked.unchanged, [_id(1)]);
      expect(unlocked.canRestore, isTrue);
    });
  });

  group('rich document, JPEG, future marker, and size validation', () {
    test(
        'malformed JPEG, >60 KiB single JPEG, >180 KB total, and rich v3 are refused',
        () async {
      final badMagic = base64Encode(List<int>.filled(64, 7));
      final over60k = _jpegOfSize(60 * 1024 + 1);
      final fortySixK = _jpegOfSize(46 * 1024);
      final fiftyK = _jpegOfSize(50 * 1024);

      final bytes = await _archive([
        // 1: malformed JPEG bytes
        ArchiveSource(
          _richNote(1, blocks: [
            {
              'text': '',
              'checklist': false,
              'done': false,
              'styles': const [],
              'image': badMagic
            },
          ]),
        ),
        // 2: single image over 60 KiB
        ArchiveSource(
          _richNote(2, blocks: [
            {
              'text': '',
              'checklist': false,
              'done': false,
              'styles': const [],
              'image': over60k
            },
          ]),
        ),
        // 3: 4 images totaling 188,416 B (> 180 KB cap, body <= 262,144)
        ArchiveSource(
          _richNote(3, blocks: [
            for (var k = 0; k < 4; k++)
              {
                'text': '',
                'checklist': false,
                'done': false,
                'styles': const [],
                'image': fortySixK
              },
          ]),
        ),
        // 4: 4 images totaling 204,800 B (base64 body > 262,144)
        ArchiveSource(
          _richNote(4, blocks: [
            for (var k = 0; k < 4; k++)
              {
                'text': '',
                'checklist': false,
                'done': false,
                'styles': const [],
                'image': fiftyK
              },
          ]),
        ),
        // 5: unknown future rich-document:v3 marker
        ArchiveSource(
          PortableNote(
            id: _id(5),
            title: 'Future',
            body: '{"v":3,"tags":[],"blocks":[]}',
            items: const [(text: 'atomic-notes:rich-document:v3', done: false)],
            createdAt: _time,
            updatedAt: _time,
          ),
        ),
        // 6: title over 300 UTF-16 units
        ArchiveSource(_plain(6, title: 'T' * 301)),
        // 7: body over 262144 UTF-16 units
        ArchiveSource(_plain(7, body: 'x' * 262145)),
      ]);

      final preview = await _inspect(bytes);
      expect(preview.canRestore, isFalse);
      expect(
        {for (final i in preview.issues) i.id: i.code},
        {
          _id(1): 'unsupported_format',
          _id(2): 'unsupported_format',
          _id(3): 'unsupported_format',
          _id(4): 'too_large',
          _id(5): 'unsupported_format',
          _id(6): 'title_too_long',
          _id(7): 'too_large',
        },
      );
      for (final issue in preview.issues) {
        expect(issue.message, isNot(contains('T' * 20)));
      }
    });

    test(
        'legacy rich-document:v2 with 4 tiny valid JPEGs <= 180 KB is preserved',
        () async {
      final note = _richNote(
        1,
        tags: ['work', '\u{1F468}\u{200D}\u{1F469}'],
        blocks: [
          for (var k = 0; k < 4; k++)
            {
              'text': '',
              'checklist': false,
              'done': false,
              'styles': const [],
              'image': mobileSyntheticTinyJpegBase64,
            },
        ],
      );
      final preview = await _inspect(await _archive([ArchiveSource(note)]));
      expect(preview.canRestore, isTrue);
      expect(preview.images, 4);
      expect(preview.issues, isEmpty);
    });

    test(
        'wrong password, version mismatch, duplicate ids, and corruption fail closed',
        () async {
      final local = _Local([_plain(1)]);
      final encrypted = await _archive([ArchiveSource(_plain(1))], key: _key());
      await expectLater(
        _inspect(encrypted, local: local, key: _key(2)),
        _code('authentication_failed'),
      );
      expect(local.reads, 0);

      final plain = await _archive([ArchiveSource(_plain(1))]);
      await expectLater(
        _inspect(Uint8List.fromList(plain)..[4] = 2),
        _code('unsupported_version'),
      );
      final manifest = ArchiveManifest(
        createdAt: _time,
        entries: const [],
        vault: _vault,
      ).toJson()
        ..['version'] = 2;
      await expectLater(
        _inspect(_raw(manifest, [])),
        _code('unsupported_version'),
      );

      final (entryBytes, entry) = ArchiveNoteCodec.encode(_plain(1));
      final dup = ArchiveManifest(
        createdAt: _time,
        entries: [entry, entry],
        vault: _vault,
      );
      await expectLater(
        _inspect(_raw(dup.toJson(), [entryBytes, entryBytes])),
        _code('duplicate_id'),
      );
    });
  });
}
