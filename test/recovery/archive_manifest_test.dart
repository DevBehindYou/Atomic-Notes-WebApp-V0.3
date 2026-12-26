import 'dart:convert';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/recovery/mobile_archive_vectors.dart';

const _created = '2026-11-01T09:30:00.000Z';
const _updated = '2026-11-02T18:05:07.123Z';
const _vault = ArchiveVault(
  encVersion: 1,
  kdfMemory: 65536,
  kdfIterations: 3,
  kdfParallelism: 1,
);

PortableNote _note(
  String id, {
  bool deleted = false,
  String createdAt = _created,
  String updatedAt = _updated,
}) =>
    PortableNote(
      id: id,
      title: 'Plan',
      body: 'First line',
      deleted: deleted,
      createdAt: createdAt,
      updatedAt: updatedAt,
    );

List<PortableNote> _fixtures() => [
      _note('11111111-1111-4111-8111-111111111111'),
      PortableNote(
        id: '22222222-2222-4222-8222-222222222222',
        kind: NoteKind.todo,
        items: const [
          (text: 'Buy milk', done: false),
          (text: 'Ship', done: true),
        ],
        pinned: true,
        important: true,
        createdAt: '2026-11-01T09:30:00.000123Z',
        updatedAt: '2026-11-02T18:05:07.123456Z',
      ),
      PortableNote(
        id: '33333333-3333-4333-8333-333333333333',
        title: 'Rich',
        body: jsonEncode({
          'v': 2,
          'tags': ['work', '\u{1F468}\u{200D}\u{1F469}'],
          'blocks': [
            {
              'text': 'Text then image',
              'checklist': false,
              'done': false,
              'styles': [
                [0, 4, 1],
              ],
            },
            {
              'text': '',
              'checklist': false,
              'done': false,
              'styles': const [],
              'image': mobileSyntheticTinyJpegBase64,
            },
          ],
        }),
        items: const [(text: 'atomic-notes:rich-document:v2', done: false)],
        createdAt: _created,
        updatedAt: _updated,
      ),
      _note('44444444-4444-4444-8444-444444444444', deleted: true),
      PortableNote(
        id: '55555555-5555-4555-8555-555555555555',
        createdAt: _created,
        updatedAt: _updated,
        payload: 'synthetic-sealed-vault-payload',
      ),
    ];

Map<String, Object?> _manifestJson() {
  final entries = [
    for (final note in _fixtures()) ArchiveNoteCodec.encode(note).$2,
  ];
  return ArchiveManifest(
    createdAt: '2026-11-07T00:00:00.000Z',
    entries: entries,
    vault: _vault,
  ).toJson();
}

List<int> _bytes(Object? json) => utf8.encode(jsonEncode(json));

void _rejects(Object? json, String code) => expect(
      () => ArchiveManifest.parse(_bytes(json)),
      throwsA(
        isA<ArchiveFormatException>().having((e) => e.code, 'code', code),
      ),
    );

void main() {
  group('golden round trip', () {
    test('every stored shape survives encode, manifest, and decode', () {
      final contents = <String, Uint8List>{};
      final entries = <ArchiveEntry>[];
      final fixtures = _fixtures();
      for (final note in fixtures) {
        final (bytes, entry) = ArchiveNoteCodec.encode(note);
        contents[entry.path] = bytes;
        entries.add(entry);
      }
      final manifest = ArchiveManifest(
        createdAt: '2026-11-07T00:00:00.000Z',
        entries: entries,
        vault: _vault,
      );
      final parsed = ArchiveManifest.parse(manifest.encode());
      expect(parsed.toJson(), manifest.toJson());
      expect(parsed.vault!.kdfMemory, 65536);

      for (var i = 0; i < parsed.entries.length; i++) {
        final entry = parsed.entries[i];
        final restored = ArchiveNoteCodec.decode(contents[entry.path]!, entry);
        expect(restored.payload, fixtures[i].payload);
        expect(restored.note.toPortable(), fixtures[i].toPortable());
        expect(restored.note.createdAt, fixtures[i].createdAt);
        expect(restored.note.updatedAt, fixtures[i].updatedAt);
      }
    });

    test('entry format matches pinned App C11 bytes exactly', () {
      final (bytes, entry) = ArchiveNoteCodec.encode(
          _note('11111111-1111-4111-8111-111111111111'));
      expect(utf8.decode(bytes), mobilePinnedEntryJson);
      expect(entry.toJson(), {
        'id': '11111111-1111-4111-8111-111111111111',
        'path': 'notes/11111111-1111-4111-8111-111111111111.json',
        'kind': 'text',
        'deleted': false,
        'sealed': false,
        'bytes': bytes.length,
        'sha256': ArchiveNoteCodec.sha256Hex(bytes),
        'updatedAt': '2026-11-02T18:05:07.123Z',
      });
    });

    test('UTC timestamp normalization preserves microseconds and rejects local',
        () {
      expect(
        parseArchiveUtcTimestamp('2026-11-02T18:05:07Z', 't'),
        '2026-11-02T18:05:07.000Z',
      );
      expect(
        parseArchiveUtcTimestamp('2026-11-02T18:05:07+00:00', 't'),
        '2026-11-02T18:05:07.000Z',
      );
      expect(
        parseArchiveUtcTimestamp('2026-11-02T18:05:07.123000Z', 't'),
        '2026-11-02T18:05:07.123Z',
      );
      expect(
        parseArchiveUtcTimestamp('2026-11-02T18:05:07.123456Z', 't'),
        '2026-11-02T18:05:07.123456Z',
      );
      for (final bad in [
        '2026-11-02T18:05:07',
        '2026-11-02T18:05:07+02:00',
        '2026-02-30T00:00:00.000Z',
        '2026-11-02T18:05:07.1234567Z',
      ]) {
        expect(
          () => parseArchiveUtcTimestamp(bad, 't'),
          throwsA(
            isA<ArchiveFormatException>()
                .having((e) => e.code, 'code', 'malformed'),
          ),
        );
      }
    });

    test('no device sync state, token, or key material is written', () {
      final all = utf8.decode([
        ...ArchiveManifest(
          createdAt: '2026-11-07T00:00:00.000Z',
          entries: const [],
          vault: _vault,
        ).encode(),
        for (final note in _fixtures()) ...ArchiveNoteCodec.encode(note).$1,
      ]);
      for (final forbidden in [
        'syncedSig',
        'serverVersion',
        'remoteProtected',
        'writeRetry',
        'dirty',
        'token',
        'verifier',
        'phrase',
      ]) {
        expect(all, isNot(contains(forbidden)));
      }
    });
  });

  group('manifest rejection', () {
    test('newer major version or unknown requirement is unsupported', () {
      _rejects({..._manifestJson(), 'version': 2}, 'unsupported_version');
      _rejects({
        ..._manifestJson(),
        'requires': ['delta-entries'],
      }, 'unsupported_version');
      _rejects({..._manifestJson(), 'format': 'zip'}, 'malformed');
    });

    test('unknown fields are refused except under ext', () {
      _rejects({..._manifestJson(), 'sessionToken': 'x'}, 'unknown_field');
      final json = _manifestJson();
      (json['entries'] as List).first['token'] = 'x';
      _rejects(json, 'unknown_field');
      expect(
        ArchiveManifest.parse(_bytes({
          ..._manifestJson(),
          'ext': {'futureOptionalData': true},
        })).entries,
        hasLength(5),
      );
    });

    test('duplicate note ids are refused including case variants', () {
      final json = _manifestJson();
      final entries = json['entries'] as List;
      entries.add(Map<String, Object>.from(entries.first as Map));
      _rejects(json, 'duplicate_id');
      final upper = Map<String, Object>.from(entries.first as Map);
      upper['id'] = (upper['id'] as String).toUpperCase();
      upper['path'] = 'notes/${upper['id']}.json';
      _rejects({
        ..._manifestJson(),
        'entries': [entries.first, upper],
      }, 'duplicate_id');
    });

    test('paths are derived from id and traversal is refused', () {
      for (final path in [
        '../notes/11111111-1111-4111-8111-111111111111.json',
        '/notes/11111111-1111-4111-8111-111111111111.json',
        r'notes\11111111-1111-4111-8111-111111111111.json',
        'notes/22222222-2222-4222-8222-222222222222.json',
        'notes/11111111-1111-4111-8111-111111111111.json/../../x',
      ]) {
        final json = _manifestJson();
        (json['entries'] as List).first['path'] = path;
        _rejects(json, path.length > 64 ? 'malformed' : 'invalid_path');
      }
    });

    test('invalid ids, sizes, checksums, and dates are refused', () {
      Map<String, Object?> withFirst(String key, Object? value) {
        final json = _manifestJson();
        (json['entries'] as List).first[key] = value;
        return json;
      }

      _rejects(withFirst('id', '../../etc'), 'invalid_id');
      _rejects(withFirst('bytes', 0), 'malformed');
      _rejects(
          withFirst('bytes', ArchiveLimits.maxEntryBytes + 1), 'malformed');
      _rejects(withFirst('bytes', 1.5), 'malformed');
      _rejects(withFirst('sha256', 'A' * 64), 'malformed');
      _rejects(withFirst('updatedAt', '2026-11-02T18:05:07'), 'malformed');
      _rejects(withFirst('kind', 'image'), 'malformed');
    });

    test('expansion bombs are bounded before any entry is read', () {
      final template =
          Map<String, Object?>.of((_manifestJson()['entries'] as List).first);
      List<Map<String, Object?>> entries(int count, int bytes) => [
            for (var i = 0; i < count; i++)
              {
                ...template,
                'id':
                    '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
                'path':
                    'notes/00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}.json',
                'bytes': bytes,
              },
          ];
      _rejects({
        ..._manifestJson(),
        'entries': entries(257, ArchiveLimits.maxEntryBytes),
      }, 'limit_exceeded');
      _rejects({
        ..._manifestJson(),
        'entries': entries(ArchiveLimits.maxEntries + 1, 10),
      }, 'limit_exceeded');
      expect(
        () => ArchiveManifest.parse(
          List.filled(ArchiveLimits.maxManifestBytes + 1, 0x20),
        ),
        throwsA(
          isA<ArchiveFormatException>()
              .having((e) => e.code, 'code', 'too_large'),
        ),
      );
    });

    test('sealed entries require vault parameters and reject extra fields', () {
      _rejects({..._manifestJson(), 'vault': null}, 'malformed');
      _rejects({
        ..._manifestJson(),
        'vault': {
          'encVersion': 1,
          'kdf': {'memory': 65536, 'iterations': 3, 'parallelism': 1},
          'key': 'x',
        },
      }, 'unknown_field');
      _rejects({
        ..._manifestJson(),
        'vault': {
          'encVersion': 2,
          'kdf': {'memory': 65536, 'iterations': 3, 'parallelism': 1},
        },
      }, 'malformed');
    });

    test('malformed JSON and invalid UTF-8 are refused', () {
      expect(
        () => ArchiveManifest.parse(utf8.encode('{"format":')),
        throwsA(
          isA<ArchiveFormatException>()
              .having((e) => e.code, 'code', 'malformed'),
        ),
      );
      expect(
        () => ArchiveManifest.parse([0xff, 0xfe]),
        throwsA(
          isA<ArchiveFormatException>()
              .having((e) => e.code, 'code', 'malformed'),
        ),
      );
    });
  });

  group('entry verification', () {
    final (bytes, entry) =
        ArchiveNoteCodec.encode(_note('11111111-1111-4111-8111-111111111111'));

    void rejectsEntry(List<int> content, ArchiveEntry against, String code) =>
        expect(
          () => ArchiveNoteCodec.decode(content, against),
          throwsA(
            isA<ArchiveFormatException>().having((e) => e.code, 'code', code),
          ),
        );

    test('size and checksum are verified before decoding', () {
      rejectsEntry([...bytes, 0x20], entry, 'invalid_size');
      final flipped = List<int>.of(bytes)..[10] ^= 1;
      rejectsEntry(flipped, entry, 'invalid_checksum');
    });

    test('content must agree with its manifest record', () {
      ArchiveEntry against(List<int> content, {bool deleted = false}) =>
          ArchiveEntry(
            id: entry.id,
            kind: entry.kind,
            deleted: deleted,
            sealed: false,
            bytes: content.length,
            sha256: ArchiveNoteCodec.sha256Hex(content),
            updatedAt: entry.updatedAt,
          );
      rejectsEntry(bytes, against(bytes, deleted: true), 'malformed');
      final extra = utf8.encode(
        utf8.decode(bytes).replaceFirst('"id"', '"syncedSig":"x","id"'),
      );
      rejectsEntry(extra, against(extra), 'unknown_field');
    });

    test('sealed entry carries only its payload and rejects invalid ids', () {
      expect(
        () => PortableNote(
          id: '66666666-6666-4666-8666-666666666666',
          title: 'Leak',
          createdAt: _created,
          updatedAt: _updated,
          payload: 'payload',
        ),
        throwsA(isA<ArchiveFormatException>()),
      );
      expect(
        () => PortableNote(
          id: 'not-a-uuid',
          createdAt: _created,
          updatedAt: _updated,
        ),
        throwsA(
          isA<ArchiveFormatException>()
              .having((e) => e.code, 'code', 'invalid_id'),
        ),
      );
    });
  });
}
