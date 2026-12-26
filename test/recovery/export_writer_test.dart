import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/recovery/mobile_archive_vectors.dart';

final _time = DateTime.utc(2026, 11, 7, 10);
const _timeIso = '2026-11-07T10:00:00.000Z';
const _vault = ArchiveVault(
  encVersion: 1,
  kdfMemory: 65536,
  kdfIterations: 3,
  kdfParallelism: 1,
);

List<ArchiveSource> _sources() => [
      for (var i = 1; i <= 3; i++)
        ArchiveSource(
          PortableNote(
            id: '0000000$i-0000-4000-8000-00000000000$i',
            title: 'Note $i',
            body: 'Body $i ${'x' * (i * 100)}',
            createdAt: _timeIso,
            updatedAt: _timeIso,
          ),
        ),
      ArchiveSource(
        PortableNote(
          id: '00000009-0000-4000-8000-000000000009',
          createdAt: _timeIso,
          updatedAt: _timeIso,
          payload: 'sealed-vault-payload',
        ),
      ),
    ];

ArchiveKey _key([int seed = 1]) {
  final random = Random(seed);
  return ArchiveKey.forTesting(
    SecretKey(List<int>.generate(32, (_) => random.nextInt(256))),
    List<int>.generate(16, (_) => random.nextInt(256)),
  );
}

class _LimitedMemoryTarget extends MemoryExportTarget {
  _LimitedMemoryTarget({this.budget = 1 << 30, this.onWrite});
  final int budget;
  final void Function(int written)? onWrite;
  int written = 0;
  int largestWrite = 0;
  bool aborted = false;

  @override
  Future<void> write(List<int> bytes) async {
    onWrite?.call(written);
    if (written + bytes.length > budget) {
      throw StateError('Simulated quota failure');
    }
    written += bytes.length;
    largestWrite = max(largestWrite, bytes.length);
    await super.write(bytes);
  }

  @override
  Future<void> abort() async {
    aborted = true;
    await super.abort();
  }
}

typedef _Read = ({
  ArchiveHeader header,
  ArchiveManifest manifest,
  List<ArchivedNote> notes,
});

Future<_Read> _read(List<int> bytes, {ArchiveKey? key}) async {
  final reader = ArchiveReader(ArchiveByteSource.bytes(bytes));
  final header = await reader.readHeader();
  if (key != null) reader.useKey(key);
  final manifest = await reader.readManifest();
  final notes = [
    for (final entry in manifest.entries) await reader.readEntry(entry),
  ];
  await reader.readTrailer(manifest);
  return (header: header, manifest: manifest, notes: notes);
}

Matcher _code(String code) => throwsA(
      isA<ArchiveFormatException>().having((e) => e.code, 'code', code),
    );

void main() {
  Future<Uint8List> export({ArchiveKey? key}) async {
    final target = MemoryExportTarget();
    await ExportWriter(clock: () => _time)
        .write(target, _sources(), key: key, vault: _vault);
    return target.committed!;
  }

  group('round trip and cross-platform compatibility', () {
    test('plain export reads back in order with exact byte count', () async {
      final target = MemoryExportTarget();
      final result = await ExportWriter(clock: () => _time)
          .write(target, _sources(), vault: _vault);
      expect(result.bytesWritten, target.committed!.length);
      final read = await _read(target.committed!);
      expect(read.header.encrypted, isFalse);
      expect(read.manifest.toJson(), result.manifest.toJson());
      final sources = _sources();
      for (var i = 0; i < read.notes.length; i++) {
        expect(read.notes[i].note.toPortable(), sources[i].note.toPortable());
        expect(read.notes[i].payload, sources[i].note.payload);
      }
    });

    test('reads independently encoded mobile plain and encrypted ATNA fixtures',
        () async {
      final plainBytes = base64Decode(mobilePlainArchiveBase64);
      final plain = await _read(plainBytes);
      expect(plain.header.encrypted, isFalse);
      expect(plain.notes, hasLength(5));
      expect(
        utf8.decode(ArchiveNoteCodec.encode(plain.notes[0].note).$1),
        mobilePinnedEntryJson,
      );
      expect(plain.notes[1].note.pinned, isTrue);
      expect(plain.notes[1].note.important, isTrue);
      expect(plain.notes[1].note.updatedAt, '2026-11-02T18:05:07.123456Z');
      expect(plain.notes[1].note.items.map((i) => (i.text, i.done)).toList(), [
        ('Buy milk', false),
        ('Ship', true),
        ('Verify', false),
      ]);
      expect(plain.notes[4].note.deleted, isTrue);

      final encBytes = base64Decode(mobileEncryptedArchiveBase64);
      final key = ArchiveKey.forTesting(
        SecretKey(mobileTestKeyBytes),
        mobileTestSaltBytes,
      );
      final enc = await _read(encBytes, key: key);
      expect(enc.header.encrypted, isTrue);
      expect(enc.header.salt, mobileTestSaltBytes);
      expect(enc.notes.map((n) => n.note.id).toList(),
          plain.notes.map((n) => n.note.id).toList());
      for (var i = 0; i < enc.notes.length; i++) {
        expect(
            enc.notes[i].note.toPortable(), plain.notes[i].note.toPortable());
      }
    });

    test('encrypted export needs the same key and stores no plaintext or key',
        () async {
      final key = _key();
      final bytes = await export(key: key);
      final read = await _read(bytes, key: key);
      expect(read.header.encrypted, isTrue);
      expect(read.header.salt, key.salt);
      expect(
        read.notes.map((n) => n.note.title),
        ['Note 1', 'Note 2', 'Note 3', ''],
      );
      final text = latin1.decode(bytes);
      expect(text, isNot(contains('Note 1')));
      expect(text, isNot(contains('sealed-vault-payload')));
      final keyBytes = await key.key.extractBytes();
      expect(_indexOf(bytes, keyBytes), -1);

      final reader = ArchiveReader(ArchiveByteSource.bytes(bytes));
      await reader.readHeader();
      await expectLater(reader.readManifest(), _code('key_required'));
      await expectLater(
        _read(bytes, key: _key(2)),
        _code('authentication_failed'),
      );
    });

    test('real Argon2id 65536/3/1 export password round-trips from header',
        () async {
      final key = await ArchiveKey.create(
        'correct horse battery',
        random: Random(7),
      );
      final bytes = await export(key: key);
      final reader = ArchiveReader(ArchiveByteSource.bytes(bytes));
      final header = await reader.readHeader();
      expect(
        [header.memory, header.iterations, header.parallelism],
        [65536, 3, 1],
      );
      final again = await ArchiveKey.derive(
        'correct horse battery',
        header.salt!,
        memory: header.memory,
        iterations: header.iterations,
        parallelism: header.parallelism,
      );
      expect((await _read(bytes, key: again)).notes, hasLength(4));
      final wrong = await ArchiveKey.derive(
        'wrong password',
        header.salt!,
        memory: header.memory,
        iterations: header.iterations,
        parallelism: header.parallelism,
      );
      await expectLater(
        _read(bytes, key: wrong),
        _code('authentication_failed'),
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('tamper, truncation, and KDF safety', () {
    test('any changed byte of an encrypted archive is detected', () async {
      final key = _key();
      final bytes = await export(key: key);
      for (final i in [
        for (var i = 0; i < bytes.length; i += 37) i,
        bytes.length - 1,
      ]) {
        final changed = Uint8List.fromList(bytes)..[i] ^= 0x01;
        await expectLater(
          _read(changed, key: key),
          throwsA(isA<ArchiveFormatException>()),
          reason: 'byte $i',
        );
      }
    });

    test('a changed entry in a plain archive fails its checksum', () async {
      final bytes = await export();
      final at = _indexOf(bytes, utf8.encode('Body 2'));
      final changed = Uint8List.fromList(bytes)..[at] ^= 0x01;
      await expectLater(_read(changed), _code('invalid_checksum'));
    });

    test('reordered frames are refused in both modes', () async {
      for (final key in [null, _key()]) {
        final bytes = await export(key: key);
        final headerLength = key == null ? 6 : 32;
        final frames = _frames(bytes, headerLength: headerLength);
        final swapped = [
          ...bytes.sublist(0, headerLength),
          ...frames[0],
          ...frames[2],
          ...frames[1],
          ...frames.skip(3).expand((f) => f),
        ];
        await expectLater(
          _read(swapped, key: key),
          throwsA(isA<ArchiveFormatException>()),
        );
      }
    });

    test('truncated archive or trailing bytes are refused', () async {
      for (final key in [null, _key()]) {
        final bytes = await export(key: key);
        for (final cut in [3, 20, bytes.length ~/ 2, bytes.length - 1]) {
          await expectLater(
            _read(bytes.sublist(0, cut), key: key),
            throwsA(isA<ArchiveFormatException>()),
            reason: 'cut at $cut',
          );
        }
        final frames = _frames(bytes, headerLength: key == null ? 6 : 32);
        final withoutTrailer =
            bytes.sublist(0, bytes.length - frames.last.length);
        await expectLater(_read(withoutTrailer, key: key), _code('truncated'));
        await expectLater(_read([...bytes, 0], key: key), _code('malformed'));
      }
    });

    test('bad magic, hostile lengths, and unsupported KDF are refused early',
        () async {
      await expectLater(
        _read(utf8.encode('PK\u0003\u0004 not ours')),
        _code('malformed'),
      );
      final plain = await export();
      final huge = Uint8List.fromList(plain)
        ..setRange(6, 10, [0xff, 0xff, 0xff, 0xff]);
      await expectLater(_read(huge), _code('limit_exceeded'));

      final encrypted = await export(key: _key());
      Uint8List withParams(int memory, int iterations, int parallelism) {
        final params = ByteData(9)
          ..setUint32(0, memory)
          ..setUint32(4, iterations)
          ..setUint8(8, parallelism);
        return Uint8List.fromList(encrypted)
          ..setRange(7, 16, params.buffer.asUint8List());
      }

      for (final (memory, iterations, parallelism) in [
        (1 << 22, 3, 1),
        (65536, 64, 1),
        (65536, 3, 16),
        (8, 1, 1),
        (65535, 3, 1),
      ]) {
        final reader = ArchiveReader(
          ArchiveByteSource.bytes(
            withParams(memory, iterations, parallelism),
          ),
        );
        await expectLater(reader.readHeader(), _code('unsupported_kdf'));
        await expectLater(
          ArchiveKey.derive(
            'password',
            List.filled(16, 1),
            memory: memory,
            iterations: iterations,
            parallelism: parallelism,
          ),
          _code('unsupported_kdf'),
        );
      }
    });
  });

  group('atomicity and cancellation', () {
    test('write failure or cancel leaves prior committed export untouched',
        () async {
      final previous = Uint8List.fromList(utf8.encode('previous export'));
      final limited = _LimitedMemoryTarget(budget: 200)..committed = previous;
      await expectLater(
        ExportWriter(clock: () => _time)
            .write(limited, _sources(), vault: _vault),
        throwsA(isA<ExportFailed>()),
      );
      expect(limited.aborted, isTrue);
      expect(limited.committed, previous);

      final cancel = ExportCancel();
      final target = _LimitedMemoryTarget(onWrite: (w) {
        if (w > 200) cancel.cancel();
      })
        ..committed = previous;
      await expectLater(
        ExportWriter(clock: () => _time)
            .write(target, _sources(), vault: _vault, cancel: cancel),
        throwsA(isA<ExportCancelled>()),
      );
      expect(target.aborted, isTrue);
      expect(target.committed, previous);
    });

    test(
        'invalid export refuses before opening target and writes one frame at a time',
        () async {
      final target = _LimitedMemoryTarget();
      await expectLater(
        ExportWriter(clock: () => _time).write(target, _sources()),
        _code('malformed'),
      );
      expect(target.committed, isNull);
      expect(target.written, 0);

      await ExportWriter(clock: () => _time)
          .write(target, _sources(), key: _key(), vault: _vault);
      expect(target.largestWrite, lessThan(4096));
    });

    test('source list mutation after start does not alter export', () async {
      final sources = _sources();
      final target = _LimitedMemoryTarget(onWrite: (_) {
        sources.clear();
      });
      await ExportWriter(clock: () => _time)
          .write(target, sources, vault: _vault);
      expect((await _read(target.committed!)).notes, hasLength(4));
    });
  });
}

int _indexOf(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var match = true;
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) return i;
  }
  return -1;
}

List<List<int>> _frames(List<int> bytes, {required int headerLength}) {
  final frames = <List<int>>[];
  var offset = headerLength;
  while (offset < bytes.length) {
    final length =
        ByteData.sublistView(Uint8List.fromList(bytes), offset, offset + 4)
            .getUint32(0);
    frames.add(bytes.sublist(offset, offset + 4 + length));
    offset += 4 + length;
  }
  return frames;
}
