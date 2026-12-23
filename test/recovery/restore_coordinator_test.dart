import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:atomic_notes_webapp/recovery/import_validator.dart';
import 'package:atomic_notes_webapp/recovery/restore_coordinator.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

const _time = '2026-11-08T09:00:00.000Z';
const _vault = ArchiveVault(
  encVersion: 1,
  kdfMemory: 65536,
  kdfIterations: 3,
  kdfParallelism: 1,
);

String _id(String letter) =>
    '${letter * 8}-${letter * 4}-4${letter * 3}-8${letter * 3}-${letter * 12}';
final _a = _id('a'), _b = _id('b'), _c = _id('c'), _d = _id('d');
final _e = _id('e'), _f = _id('f');

PortableNote _note(String id, String title) =>
    PortableNote(id: id, title: title, createdAt: _time, updatedAt: _time);

Map<String, Object?> _localMap(PortableNote note) => {
      ...note.toPortable(),
      'dirty': false,
      'remoteProtected': false,
      'writeRetry': false,
      'serverVersion': 3,
      'syncedSig': note.contentSig,
    };

Map<String, Map<String, Object?>> _device() => {
      _a: _localMap(_note(_a, 'A')),
      _b: _localMap(_note(_b, 'B on device')),
      _c: _localMap(_note(_c, 'C on device')),
      _d: _localMap(_note(_d, 'D only here')),
    };

List<ArchiveSource> _sources({String b = 'B in archive'}) => [
      ArchiveSource(_note(_a, 'A')),
      ArchiveSource(_note(_b, b)),
      ArchiveSource(_note(_c, 'C in archive')),
      ArchiveSource(_note(_e, 'E new')),
      ArchiveSource(_note(_f, 'F new')),
    ];

final _choices = {
  _b: ConflictChoice.useArchive,
  _c: ConflictChoice.keepDevice,
};

Future<Uint8List> _archive({
  ArchiveKey? key,
  List<ArchiveSource>? sources,
}) async {
  final target = MemoryExportTarget();
  await ExportWriter(clock: () => DateTime.utc(2026, 11, 8, 9))
      .write(target, sources ?? _sources(), key: key, vault: _vault);
  return target.committed!;
}

class _Crash implements Exception {
  const _Crash();
}

class _Store implements RestoreStore {
  _Store(this.target);
  final Map<String, Map<String, Object?>> target;
  Map<String, Object?>? marker;
  final staging = <String, Map<String, Map<String, Object?>>>{};
  final backups = <String, Map<String, Map<String, Object?>?>>{};
  int calls = 0;
  int? failAt;
  final writes = <String>[];

  void _boundary() {
    calls++;
    if (failAt != null && calls == failAt) throw const _Crash();
  }

  @override
  Future<Map<String, Object?>?> current(String id) async {
    _boundary();
    final value = target[id];
    return value == null ? null : Map.of(value);
  }

  @override
  Future<RestoreMarker?> readMarker() async {
    _boundary();
    return marker == null ? null : RestoreMarker.fromJson(marker!);
  }

  @override
  Future<void> writeMarker(RestoreMarker value) async {
    _boundary();
    writes.add('marker:${value.phase.name}');
    marker = jsonDecode(jsonEncode(value.toJson())) as Map<String, Object?>;
  }

  @override
  Future<void> clearMarker() async {
    _boundary();
    writes.add('clearMarker');
    marker = null;
  }

  @override
  Future<void> stage(String op, String id, Map<String, Object?> record) async {
    _boundary();
    writes.add('stage');
    (staging[op] ??= {})[id] = Map.of(record);
  }

  @override
  Future<Map<String, Object?>?> staged(String op, String id) async {
    _boundary();
    return staging[op]?[id];
  }

  @override
  Future<void> discardStaged(String op) async {
    _boundary();
    writes.add('discardStaged');
    staging.remove(op);
  }

  @override
  Future<bool> hasBackup(String op, String id) async {
    _boundary();
    return backups[op]?.containsKey(id) ?? false;
  }

  @override
  Future<void> backup(String op, String id, Map<String, Object?>? prev) async {
    _boundary();
    writes.add('backup');
    (backups[op] ??= {})[id] = prev == null ? null : Map.of(prev);
  }

  @override
  Future<void> put(String id, Map<String, Object?> record) async {
    _boundary();
    writes.add('put:$id');
    target[id] = Map.of(record);
  }
}

class _View implements LocalNotesView {
  _View(this.store);
  final _Store store;

  @override
  PortableNote? byId(String id) {
    final value = store.target[id];
    if (value == null) return null;
    return PortableNote(
      id: value['id'] as String,
      kind: NoteKind.values.byName(value['kind'] as String),
      title: value['title'] as String,
      body: value['body'] as String,
      items: [
        for (final item in value['items'] as List)
          (
            text: (item as Map)['t'] as String,
            done: item['d'] as bool,
          ),
      ],
      pinned: value['pinned'] as bool,
      important: value['important'] as bool,
      deleted: value['deleted'] as bool,
      createdAt: value['createdAt'] as String,
      updatedAt: value['updatedAt'] as String,
      payload: value['payload'] as String?,
    );
  }
}

Future<ImportPreview> _approve(List<int> bytes, {ArchiveKey? key}) =>
    ImportValidator.inspect(
      ArchiveByteSource.bytes(bytes),
      local: _View(_Store(_device())),
      unlock: key == null ? null : (_) async => key,
    );

ArchiveKey _key([int seed = 1]) {
  final random = Random(seed);
  return ArchiveKey.forTesting(
    SecretKey(List<int>.generate(32, (_) => random.nextInt(256))),
    List<int>.generate(16, (_) => random.nextInt(256)),
  );
}

void _expectRestored(_Store store, Map<String, Map<String, Object?>> device) {
  expect(store.target[_a], device[_a]);
  expect(store.target[_b]!['title'], 'B in archive');
  expect(store.target[_b]!['dirty'], isTrue);
  expect(store.target[_b]!['serverVersion'], 0);
  expect(store.target[_c], device[_c]);
  expect(store.target[_d], device[_d]);
  expect(store.target[_e]!['title'], 'E new');
  expect(store.target[_f]!['title'], 'F new');
  final backup = store.backups.values.single;
  expect(backup[_b], device[_b]);
  expect(backup.containsKey(_e) && backup[_e] == null, isTrue);
  expect(store.marker, isNull);
  expect(store.staging, isEmpty);
}

void main() {
  test('restores new and chosen notes, keeps the rest, preserves replaced',
      () async {
    final device = _device();
    final store = _Store(_device());
    final bytes = await _archive();
    final result = await RestoreCoordinator(store, random: Random(1)).restore(
      () => ArchiveByteSource.bytes(bytes),
      approved: await _approve(bytes),
      local: _View(store),
      choices: _choices,
    );
    expect(result.written, [_e, _f, _b]);
    expect(result.kept, [_c]);
    _expectRestored(store, device);
  });

  group('preflight, digest binding, and cancellation leave device untouched',
      () {
    test(
        'missing conflict choice, sealed row, or wrong password refuses cleanly',
        () async {
      final device = _device();
      final store = _Store(_device());
      final bytes = await _archive();
      await expectLater(
        RestoreCoordinator(store).restore(
          () => ArchiveByteSource.bytes(bytes),
          approved: await _approve(bytes),
          local: _View(store),
          choices: {_b: ConflictChoice.useArchive},
        ),
        throwsA(isA<RestoreRefused>()),
      );

      final sealedBytes = await _archive(sources: [
        ..._sources(),
        ArchiveSource(
          PortableNote(
            id: _id('9'),
            createdAt: _time,
            updatedAt: _time,
            payload: 'sealed',
          ),
        ),
      ]);
      final sealedPreview = await _approve(sealedBytes);
      expect(sealedPreview.canRestore, isFalse);
      await expectLater(
        RestoreCoordinator(store).restore(
          () => ArchiveByteSource.bytes(sealedBytes),
          approved: sealedPreview,
          local: _View(store),
          choices: _choices,
        ),
        throwsA(isA<RestoreRefused>()),
      );

      final encBytes = await _archive(key: _key());
      await expectLater(
        RestoreCoordinator(store).restore(
          () => ArchiveByteSource.bytes(encBytes),
          approved: await _approve(encBytes, key: _key()),
          local: _View(store),
          choices: _choices,
          key: _key(2),
        ),
        throwsA(isA<ArchiveFormatException>()),
      );

      expect(store.writes, isEmpty);
      expect(store.target, device);
    });

    test('changed archive digest between preview and staging refuses cleanly',
        () async {
      final device = _device();
      final store = _Store(_device());
      final original = await _archive();
      final other = await _archive(sources: _sources(b: 'B swapped in'));
      var opens = 0;
      await expectLater(
        RestoreCoordinator(store).restore(
          () => ArchiveByteSource.bytes(opens++ == 0 ? original : other),
          approved: await _approve(original),
          local: _View(store),
          choices: _choices,
        ),
        throwsA(isA<RestoreRefused>()),
      );
      expect(opens, 2);
      expect(store.writes, isEmpty);
      expect(store.target, device);
    });

    test('cancel during staging cleans up marker and leaves target untouched',
        () async {
      final device = _device();
      final cancel = ExportCancel();
      final store = _Store(_device());
      final bytes = await _archive();
      final origStage = store.stage;
      final cancellingStore = _CancelAfterFirstStage(store, cancel, origStage);
      await expectLater(
        RestoreCoordinator(cancellingStore).restore(
          () => ArchiveByteSource.bytes(bytes),
          approved: await _approve(bytes),
          local: _View(store),
          choices: _choices,
          cancel: cancel,
        ),
        throwsA(isA<RestoreCancelled>()),
      );
      expect(store.marker, isNull);
      expect(store.staging, isEmpty);
      expect(store.target, device);
    });

    test('unfinished restore must be resumed first', () async {
      final device = _device();
      final store = _Store(_device())
        ..marker = const RestoreMarker(
          operationId: 'op',
          phase: RestorePhase.staging,
          ids: [],
        ).toJson();
      final bytes = await _archive();
      await expectLater(
        RestoreCoordinator(store).restore(
          () => ArchiveByteSource.bytes(bytes),
          approved: await _approve(bytes),
          local: _View(store),
          choices: _choices,
        ),
        throwsA(isA<RestoreRefused>()),
      );
      expect(store.writes, isEmpty);
      expect(store.target, device);
    });
  });

  group('crash recovery at every persistence boundary', () {
    test('leaves old target or a restore that resume finishes', () async {
      final bytes = await _archive();
      final probe = _Store(_device());
      await RestoreCoordinator(probe).restore(
        () => ArchiveByteSource.bytes(bytes),
        approved: await _approve(bytes),
        local: _View(probe),
        choices: _choices,
      );
      final boundaries = probe.calls;
      expect(boundaries, greaterThan(15));

      for (var k = 1; k <= boundaries; k++) {
        final device = _device();
        final store = _Store(_device())..failAt = k;
        await expectLater(
          RestoreCoordinator(store).restore(
            () => ArchiveByteSource.bytes(bytes),
            approved: await _approve(bytes),
            local: _View(store),
            choices: _choices,
          ),
          throwsA(isA<_Crash>()),
          reason: 'boundary $k',
        );
        final committed = store.writes.contains('marker:committing');
        if (!committed) {
          expect(store.target, device, reason: 'boundary $k');
        }
        store.failAt = null;
        await RestoreCoordinator(store).resume();
        if (committed) {
          _expectRestored(store, device);
        } else {
          expect(store.target, device, reason: 'boundary $k undone');
          expect(store.marker, isNull);
          expect(store.staging, isEmpty);
        }
      }
    });

    test('a crash during resume is itself resumable', () async {
      final bytes = await _archive();
      Future<void> run(_Store store) async => RestoreCoordinator(store).restore(
            () => ArchiveByteSource.bytes(bytes),
            approved: await _approve(bytes),
            local: _View(store),
            choices: _choices,
          );
      var crashAt = 0;
      for (var k = 1; crashAt == 0 && k < 200; k++) {
        final attempt = _Store(_device())..failAt = k;
        try {
          await run(attempt);
        } on _Crash {
          if (attempt.writes.contains('put:$_e')) crashAt = k;
        }
      }
      expect(crashAt, greaterThan(0));
      final device = _device();
      final crashed = _Store(_device())..failAt = crashAt;
      await expectLater(run(crashed), throwsA(isA<_Crash>()));
      var resumeCrashes = 0;
      for (var j = 1; crashed.marker != null && j < 50; j++) {
        crashed
          ..calls = 0
          ..failAt = j;
        try {
          await RestoreCoordinator(crashed).resume();
        } on _Crash {
          resumeCrashes++;
        }
      }
      expect(resumeCrashes, greaterThan(3));
      _expectRestored(crashed, device);
    });
  });
}

class _CancelAfterFirstStage implements RestoreStore {
  _CancelAfterFirstStage(this._inner, this._cancel, this._stageFn);
  final _Store _inner;
  final ExportCancel _cancel;
  final Future<void> Function(String, String, Map<String, Object?>) _stageFn;

  @override
  Future<void> backup(String op, String id, Map<String, Object?>? prev) =>
      _inner.backup(op, id, prev);
  @override
  Future<void> clearMarker() => _inner.clearMarker();
  @override
  Future<Map<String, Object?>?> current(String id) => _inner.current(id);
  @override
  Future<void> discardStaged(String op) => _inner.discardStaged(op);
  @override
  Future<bool> hasBackup(String op, String id) => _inner.hasBackup(op, id);
  @override
  Future<void> put(String id, Map<String, Object?> record) =>
      _inner.put(id, record);
  @override
  Future<RestoreMarker?> readMarker() => _inner.readMarker();
  @override
  Future<void> stage(String op, String id, Map<String, Object?> record) async {
    await _stageFn(op, id, record);
    _cancel.cancel();
  }

  @override
  Future<Map<String, Object?>?> staged(String op, String id) =>
      _inner.staged(op, id);
  @override
  Future<void> writeMarker(RestoreMarker marker) => _inner.writeMarker(marker);
}
