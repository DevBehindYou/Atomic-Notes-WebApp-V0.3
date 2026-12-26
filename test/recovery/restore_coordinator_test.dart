import 'dart:async';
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
  final reconciliations = <String, Map<String, Map<String, Object?>>>{};
  int calls = 0;
  int? failAt;
  final writes = <String>[];
  final activeLocks = <String>{};
  Future<void> Function(RestoreMarker?)? onReadMarker;
  Future<void> Function(RestoreMarker)? afterClaimMarker;
  void Function(String id)? beforePut;

  void _boundary() {
    calls++;
    if (failAt != null && calls == failAt) throw const _Crash();
  }

  Map<String, Object?> _cloneMarker(RestoreMarker value) =>
      jsonDecode(jsonEncode(value.toJson())) as Map<String, Object?>;

  bool _markerMatches(RestoreMarker expected) {
    if (marker == null) return false;
    return RestoreCoordinator.canonicalRecordJson(marker) ==
        RestoreCoordinator.canonicalRecordJson(expected.toJson());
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
    final decoded = marker == null ? null : RestoreMarker.fromJson(marker!);
    await onReadMarker?.call(decoded);
    return decoded;
  }

  @override
  Future<bool> claimMarker(RestoreMarker value) async {
    _boundary();
    if (marker != null) {
      writes.add('claimMarker:refused');
      return false;
    }
    writes.add('claimMarker:${value.phase.name}');
    marker = _cloneMarker(value);
    await afterClaimMarker?.call(value);
    return true;
  }

  @override
  Future<bool> transitionMarker(
    RestoreMarker expected,
    RestoreMarker next,
  ) async {
    _boundary();
    if (!_markerMatches(expected)) {
      writes.add('transitionMarker:refused');
      return false;
    }
    writes.add('marker:${next.phase.name}');
    marker = _cloneMarker(next);
    return true;
  }

  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) async {
    _boundary();
    if (!_markerMatches(expected)) {
      writes.add('clearMarker:refused');
      return false;
    }
    writes.add('clearMarker');
    marker = null;
    return true;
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
  Future<StagingLockResult<T>> withStagingLock<T>(
    String op,
    Future<T> Function() action,
  ) async {
    _boundary();
    if (activeLocks.contains(op)) {
      return StagingLockResult<T>.busy();
    }
    activeLocks.add(op);
    try {
      return StagingLockResult<T>.acquired(await action());
    } finally {
      activeLocks.remove(op);
    }
  }

  @override
  Future<void> discardStaged(String op) async {
    _boundary();
    writes.add('discardStaged');
    staging.remove(op);
  }

  @override
  Future<void> discardBackups(String op) async {
    _boundary();
    writes.add('discardBackups');
    backups.remove(op);
    reconciliations.remove(op);
  }

  @override
  Future<BackupEntry?> readBackup(String op, String id) async {
    _boundary();
    final map = backups[op];
    if (map == null || !map.containsKey(id)) return null;
    final prev = map[id];
    return BackupEntry(prev == null ? null : Map.of(prev));
  }

  @override
  Future<void> backup(String op, String id, Map<String, Object?>? prev) async {
    _boundary();
    final map = backups[op] ??= {};
    if (map.containsKey(id)) return;
    writes.add('backup');
    map[id] = prev == null ? null : Map.of(prev);
  }

  @override
  Future<void> recordReconciliation(
    String op,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  }) async {
    _boundary();
    final map = reconciliations[op] ??= {};
    if (map.containsKey(id)) return;
    writes.add('reconcile:$id');
    map[id] = {
      'outcome': outcome,
      'staged': Map.of(stagedRecord),
    };
  }

  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) async {
    _boundary();
    beforePut?.call(id);
    if (!RestoreCoordinator.restoreRecordsEqual(target[id], expected)) {
      writes.add('put:refused:$id');
      return false;
    }
    writes.add('put:$id');
    target[id] = Map.of(record);
    return true;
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

  group('atomic marker ownership and newer-edit preservation', () {
    test('RestoreMarker accepts legacy 3-field JSON and validates progress',
        () {
      final legacy = RestoreMarker.fromJson({
        'operationId': 'op-legacy',
        'phase': 'committing',
        'ids': [_a, _b],
      });
      expect(legacy.appliedIds, isEmpty);
      expect(legacy.preservedIds, isEmpty);
      expect(legacy.toJson().keys,
          unorderedEquals(['operationId', 'phase', 'ids']));

      final withProgress = legacy.withProgress(appliedIds: [_a]);
      expect(
        RestoreMarker.fromJson(withProgress.toJson()).appliedIds,
        [_a],
      );
      expect(
        () => RestoreMarker.fromJson({
          'operationId': 'op',
          'phase': 'committing',
          'ids': [_a],
          'appliedIds': [_a],
          'preservedIds': [_a],
        }),
        throwsFormatException,
      );
    });

    test('concurrent admission lets only one restore claim and finish',
        () async {
      final store = _Store(_device());
      final bytesA = await _archive(sources: [ArchiveSource(_note(_e, 'A'))]);
      final bytesB = await _archive(sources: [ArchiveSource(_note(_f, 'B'))]);
      final approvedA = await _approve(bytesA);
      final approvedB = await _approve(bytesB);

      final bSawEmpty = Completer<void>();
      final allowB = Completer<void>();
      final aClaimed = Completer<void>();
      final allowA = Completer<void>();
      var readCount = 0;

      final storeA = _HookStore(
        store,
        afterClaim: (_) async {
          aClaimed.complete();
          await allowA.future;
        },
      );
      final storeB = _HookStore(
        store,
        onRead: (m) async {
          if (readCount++ == 0) {
            expect(m, isNull);
            bSawEmpty.complete();
            await allowB.future;
          }
        },
      );

      final futureB = RestoreCoordinator(storeB, random: Random(2)).restore(
        () => ArchiveByteSource.bytes(bytesB),
        approved: approvedB,
        local: _View(store),
      );
      await bSawEmpty.future;
      final futureA = RestoreCoordinator(storeA, random: Random(1)).restore(
        () => ArchiveByteSource.bytes(bytesA),
        approved: approvedA,
        local: _View(store),
      );
      await aClaimed.future;
      final markerA = RestoreMarker.fromJson(store.marker!);

      allowB.complete();
      await expectLater(futureB, throwsA(isA<RestoreRefused>()));
      // B was refused cleanly without modifying A's marker or notes.
      expect(RestoreMarker.fromJson(store.marker!).operationId,
          markerA.operationId);
      expect(store.target[_f], isNull);

      allowA.complete();
      final resultA = await futureA;
      expect(resultA.operationId, markerA.operationId);
      expect(resultA.written, [_e]);
      expect(store.marker, isNull);
      expect(store.target[_e]!['title'], 'A');
    });

    test('stale clear and transition cannot mutate another operation marker',
        () async {
      final store = _Store(_device());
      const active = RestoreMarker(
        operationId: 'active-op',
        phase: RestorePhase.committing,
        ids: ['id-1'],
      );
      expect(await store.claimMarker(active), isTrue);
      expect(
        await store.clearMarkerIfMatches(
          const RestoreMarker(
            operationId: 'other-op',
            phase: RestorePhase.committing,
            ids: ['id-1'],
          ),
        ),
        isFalse,
      );
      expect(
        await store.transitionMarker(
          const RestoreMarker(
            operationId: 'active-op',
            phase: RestorePhase.staging,
            ids: ['id-1'],
          ),
          active.withProgress(phase: RestorePhase.cleanup),
        ),
        isFalse,
      );
      expect(RestoreMarker.fromJson(store.marker!).operationId, 'active-op');
    });

    test('resume preserves newer edit after unrecorded put and never replays',
        () async {
      final device = _device();
      final store = _Store(device);
      const op = 'interrupted-unrecorded';
      final firstStaged = RestoreCoordinator.restoreRecord(
          ArchivedNote(_note(_b, 'B from archive'), null));
      final secondStaged = RestoreCoordinator.restoreRecord(
          ArchivedNote(_note(_e, 'E new'), null));
      final originalB = Map<String, Object?>.of(device[_b]!);

      final staging = RestoreMarker(
        operationId: op,
        phase: RestorePhase.staging,
        ids: [_b, _e],
      );
      expect(await store.claimMarker(staging), isTrue);
      await store.stage(op, _b, firstStaged);
      await store.stage(op, _e, secondStaged);
      expect(
        await store.transitionMarker(
          staging,
          staging.withProgress(phase: RestorePhase.committing),
        ),
        isTrue,
      );
      await store.backup(op, _b, originalB);
      expect(
        await store.putIfMatches(_b, expected: originalB, record: firstStaged),
        isTrue,
      );
      // Crash before marker progress recorded; another tab edits _b.
      store.target[_b] = {
        ..._note(_b, 'B newer unsynced edit').toPortable(),
        'dirty': true,
        'remoteProtected': false,
        'writeRetry': false,
        'serverVersion': 0,
        'syncedSig': '',
      };

      final resumed = await RestoreCoordinator(store).resume();
      expect(resumed, op);
      expect(store.target[_b]!['title'], 'B newer unsynced edit');
      expect(store.target[_b]!['dirty'], isTrue);
      expect(store.target[_e]!['title'], 'E new');
      expect(store.backups[op]![_b], originalB);
      expect(store.reconciliations[op]![_b]!['outcome'], 'preservedNewerEdit');
      expect(store.marker, isNull);
      expect(store.staging, isEmpty);

      // Repeat resume after another edit stays a no-op.
      store.target[_b]!['title'] = 'B third edit';
      expect(await RestoreCoordinator(store).resume(), isNull);
      expect(store.target[_b]!['title'], 'B third edit');
    });

    test('concurrent edit before putIfMatches is preserved and recorded',
        () async {
      final device = _device();
      final store = _Store(device);
      const op = 'race-at-put';
      final firstStaged = RestoreCoordinator.restoreRecord(
          ArchivedNote(_note(_b, 'B from archive'), null));
      final marker = RestoreMarker(
        operationId: op,
        phase: RestorePhase.committing,
        ids: [_b],
      );
      expect(await store.claimMarker(marker), isTrue);
      await store.stage(op, _b, firstStaged);
      await store.backup(op, _b, device[_b]);
      store.beforePut = (id) {
        if (id == _b) {
          store.target[_b] = {
            ..._note(_b, 'B racing edit').toPortable(),
            'dirty': true,
            'remoteProtected': false,
            'writeRetry': false,
            'serverVersion': 0,
            'syncedSig': '',
          };
        }
      };

      expect(await RestoreCoordinator(store).resume(), op);
      expect(store.target[_b]!['title'], 'B racing edit');
      expect(store.backups[op]![_b]!['title'], 'B on device');
      expect(store.reconciliations[op]![_b]!['outcome'], 'preservedNewerEdit');
      expect(store.marker, isNull);
    });

    test(
        'late-note edit after committing starts keeps edit and original backup',
        () async {
      final device = _device();
      final store = _Store(device);
      final bytes = await _archive(sources: [
        ArchiveSource(_note(_b, 'B archive')),
        ArchiveSource(_note(_c, 'C archive')),
      ]);
      final approved = await _approve(bytes);
      var interrupted = false;
      store.beforePut = (id) {
        if (id == _c && !interrupted) {
          interrupted = true;
          store.target[_c] = {
            ..._note(_c, 'C newer unsynced').toPortable(),
            'dirty': true,
            'remoteProtected': false,
            'writeRetry': false,
            'serverVersion': 0,
            'syncedSig': '',
          };
          throw const _Crash();
        }
      };
      await expectLater(
        RestoreCoordinator(store).restore(
          () => ArchiveByteSource.bytes(bytes),
          approved: approved,
          local: _View(store),
          choices: {
            _b: ConflictChoice.useArchive,
            _c: ConflictChoice.useArchive,
          },
        ),
        throwsA(isA<_Crash>()),
      );
      final op = RestoreMarker.fromJson(store.marker!).operationId;
      expect(await RestoreCoordinator(store).resume(), op);
      expect(store.target[_b]!['title'], 'B archive');
      expect(store.target[_c]!['title'], 'C newer unsynced');
      expect(store.target[_c]!['dirty'], isTrue);
      expect(store.backups[op]![_c]!['title'], 'C on device');
      expect(store.reconciliations[op]![_c]!['outcome'], 'preservedNewerEdit');
      expect(store.marker, isNull);
    });

    test('missing backup baseline on existing note never overwrites on resume',
        () async {
      final device = _device();
      final store = _Store(device);
      const op = 'missing-baseline';
      final marker = RestoreMarker(
        operationId: op,
        phase: RestorePhase.committing,
        ids: [_e, _b],
      );
      expect(await store.claimMarker(marker), isTrue);
      await store.stage(
        op,
        _e,
        RestoreCoordinator.restoreRecord(
            ArchivedNote(_note(_e, 'E new'), null)),
      );
      await store.stage(
        op,
        _b,
        RestoreCoordinator.restoreRecord(
          ArchivedNote(_note(_b, 'B archive'), null),
        ),
      );

      expect(await RestoreCoordinator(store).resume(), op);
      expect(store.target[_e]!['title'], 'E new');
      expect(store.target[_b]!['title'], 'B on device');
      expect(
        store.reconciliations[op]![_b]!['outcome'],
        'preservedMissingBaseline',
      );
      expect(store.marker, isNull);
    });

    test('resume refuses active staging lock and clears abandoned staging',
        () async {
      final store = _Store(_device());
      const op = 'active-staging-op';
      final marker = RestoreMarker(
        operationId: op,
        phase: RestorePhase.staging,
        ids: [_e],
      );
      expect(await store.claimMarker(marker), isTrue);
      await store.stage(
        op,
        _e,
        RestoreCoordinator.restoreRecord(ArchivedNote(_note(_e, 'E'), null)),
      );
      await store.backup(op, _e, null);
      store.activeLocks.add(op);
      await expectLater(
        RestoreCoordinator(store).resume(),
        throwsA(isA<RestoreRefused>()),
      );
      expect(store.marker, isNotNull);
      expect(store.staging[op]?[_e], isNotNull);
      expect(store.backups[op]?.containsKey(_e), isTrue);

      store.activeLocks.remove(op);
      expect(await RestoreCoordinator(store).resume(), isNull);
      expect(store.marker, isNull);
      expect(store.staging, isEmpty);
      expect(store.backups, isEmpty);
    });

    test(
        'edit after review and before backup keeps newer edit and review backup',
        () async {
      final device = _device();
      final originalB = Map<String, Object?>.of(device[_b]!);
      final store = _Store(device);
      final bytes = await _archive(sources: [
        ArchiveSource(_note(_b, 'B archive')),
        ArchiveSource(_note(_e, 'E new')),
      ]);
      final approved = await _approve(bytes);
      final reviewedRecords = <String, Map<String, Object?>?>{
        _b: Map.of(originalB),
        _e: null,
      };
      final stagedStore = _StageHookStore(
        store,
        afterStage: (id) async {
          if (id == _b) {
            store.target[_b] = {
              ..._note(_b, 'B edited during staging').toPortable(),
              'dirty': true,
              'remoteProtected': false,
              'writeRetry': false,
              'serverVersion': 0,
              'syncedSig': '',
            };
          } else if (id == _e) {
            store.target[_e] = {
              ..._note(_e, 'E created during staging').toPortable(),
              'dirty': true,
              'remoteProtected': false,
              'writeRetry': false,
              'serverVersion': 0,
              'syncedSig': '',
            };
          }
        },
      );
      final result = await RestoreCoordinator(stagedStore).restore(
        () => ArchiveByteSource.bytes(bytes),
        approved: approved,
        local: _View(store),
        choices: {_b: ConflictChoice.useArchive},
        reviewedRecords: reviewedRecords,
      );
      expect(result.written, isEmpty);
      expect(result.preserved, unorderedEquals([_e, _b]));
      expect(store.target[_b]!['title'], 'B edited during staging');
      expect(store.target[_b]!['dirty'], isTrue);
      expect(store.backups[result.operationId]![_b], originalB);
      expect(store.target[_e]!['title'], 'E created during staging');
      expect(store.target[_e]!['dirty'], isTrue);
      expect(
        store.backups[result.operationId]!.containsKey(_e) &&
            store.backups[result.operationId]![_e] == null,
        isTrue,
      );
      expect(
        store.reconciliations[result.operationId]![_b]!['outcome'],
        'preservedNewerEdit',
      );
      expect(
        store.reconciliations[result.operationId]![_e]!['outcome'],
        'preservedNewerEdit',
      );
      expect(store.marker, isNull);
    });

    test('local edit between inspect and restore refuses before staging',
        () async {
      final device = _device();
      final store = _Store(device);
      final bytes =
          await _archive(sources: [ArchiveSource(_note(_b, 'B arch'))]);
      final approved = await _approve(bytes);
      // Mutate target after approval before calling restore().
      store.target[_b]!['title'] = 'B changed before restore';
      await expectLater(
        RestoreCoordinator(store).restore(
          () => ArchiveByteSource.bytes(bytes),
          approved: approved,
          local: _View(store),
          choices: {_b: ConflictChoice.useArchive},
        ),
        throwsA(isA<RestoreRefused>()),
      );
      expect(store.writes, isEmpty);
      expect(store.marker, isNull);
    });

    test('active commit lock blocks competing resume and keeps marker intact',
        () async {
      final store = _Store(_device());
      const op = 'active-commit-op';
      final marker = RestoreMarker(
        operationId: op,
        phase: RestorePhase.committing,
        ids: [_e],
      );
      expect(await store.claimMarker(marker), isTrue);
      await store.stage(
        op,
        _e,
        RestoreCoordinator.restoreRecord(ArchivedNote(_note(_e, 'E'), null)),
      );
      await store.backup(op, _e, null);
      store.activeLocks.add(op);
      await expectLater(
        RestoreCoordinator(store).resume(),
        throwsA(isA<RestoreRefused>()),
      );
      expect(RestoreMarker.fromJson(store.marker!).operationId, op);
      expect(store.staging[op]?[_e], isNotNull);
      expect(store.target[_e], isNull);

      // Once the owning lock releases (crash/close), resume finishes cleanly.
      store.activeLocks.remove(op);
      expect(await RestoreCoordinator(store).resume(), op);
      expect(store.target[_e]!['title'], 'E');
      expect(store.marker, isNull);
    });

    test('active cleanup lock blocks competing resume until released',
        () async {
      final store = _Store(_device());
      const op = 'active-cleanup-op';
      final marker = RestoreMarker(
        operationId: op,
        phase: RestorePhase.cleanup,
        ids: [_e],
      );
      expect(await store.claimMarker(marker), isTrue);
      await store.stage(
        op,
        _e,
        RestoreCoordinator.restoreRecord(ArchivedNote(_note(_e, 'E'), null)),
      );
      store.activeLocks.add(op);
      await expectLater(
        RestoreCoordinator(store).resume(),
        throwsA(isA<RestoreRefused>()),
      );
      expect(RestoreMarker.fromJson(store.marker!).operationId, op);
      expect(store.staging[op]?[_e], isNotNull);

      store.activeLocks.remove(op);
      expect(await RestoreCoordinator(store).resume(), op);
      expect(store.staging, isEmpty);
      expect(store.marker, isNull);
    });
  });
}

class _StageHookStore implements RestoreStore {
  _StageHookStore(this._inner, {this.afterStage});
  final _Store _inner;
  final Future<void> Function(String id)? afterStage;

  @override
  Future<Map<String, Object?>?> current(String id) => _inner.current(id);
  @override
  Future<RestoreMarker?> readMarker() => _inner.readMarker();
  @override
  Future<bool> claimMarker(RestoreMarker marker) => _inner.claimMarker(marker);
  @override
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next) =>
      _inner.transitionMarker(expected, next);
  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) =>
      _inner.clearMarkerIfMatches(expected);
  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
    String op,
    Future<T> Function() action,
  ) =>
      _inner.withStagingLock(op, action);
  @override
  Future<void> stage(String op, String id, Map<String, Object?> record) async {
    await _inner.stage(op, id, record);
    await afterStage?.call(id);
  }

  @override
  Future<Map<String, Object?>?> staged(String op, String id) =>
      _inner.staged(op, id);
  @override
  Future<void> discardStaged(String op) => _inner.discardStaged(op);
  @override
  Future<void> discardBackups(String op) => _inner.discardBackups(op);
  @override
  Future<BackupEntry?> readBackup(String op, String id) =>
      _inner.readBackup(op, id);
  @override
  Future<void> backup(String op, String id, Map<String, Object?>? prev) =>
      _inner.backup(op, id, prev);
  @override
  Future<void> recordReconciliation(
    String op,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  }) =>
      _inner.recordReconciliation(
        op,
        id,
        stagedRecord,
        observedRecord,
        outcome: outcome,
      );
  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) =>
      _inner.putIfMatches(id, expected: expected, record: record);
}

class _HookStore implements RestoreStore {
  _HookStore(this._inner, {this.onRead, this.afterClaim});
  final _Store _inner;
  final Future<void> Function(RestoreMarker?)? onRead;
  final Future<void> Function(RestoreMarker)? afterClaim;

  @override
  Future<Map<String, Object?>?> current(String id) => _inner.current(id);
  @override
  Future<RestoreMarker?> readMarker() async {
    final m = await _inner.readMarker();
    await onRead?.call(m);
    return m;
  }

  @override
  Future<bool> claimMarker(RestoreMarker marker) async {
    final claimed = await _inner.claimMarker(marker);
    if (claimed) await afterClaim?.call(marker);
    return claimed;
  }

  @override
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next) =>
      _inner.transitionMarker(expected, next);
  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) =>
      _inner.clearMarkerIfMatches(expected);
  @override
  Future<void> stage(String op, String id, Map<String, Object?> record) =>
      _inner.stage(op, id, record);
  @override
  Future<Map<String, Object?>?> staged(String op, String id) =>
      _inner.staged(op, id);
  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
    String op,
    Future<T> Function() action,
  ) =>
      _inner.withStagingLock(op, action);
  @override
  Future<void> discardStaged(String op) => _inner.discardStaged(op);
  @override
  Future<void> discardBackups(String op) => _inner.discardBackups(op);
  @override
  Future<BackupEntry?> readBackup(String op, String id) =>
      _inner.readBackup(op, id);
  @override
  Future<void> backup(String op, String id, Map<String, Object?>? prev) =>
      _inner.backup(op, id, prev);
  @override
  Future<void> recordReconciliation(
    String op,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  }) =>
      _inner.recordReconciliation(
        op,
        id,
        stagedRecord,
        observedRecord,
        outcome: outcome,
      );
  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) =>
      _inner.putIfMatches(id, expected: expected, record: record);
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
  Future<bool> claimMarker(RestoreMarker marker) => _inner.claimMarker(marker);
  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) =>
      _inner.clearMarkerIfMatches(expected);
  @override
  Future<Map<String, Object?>?> current(String id) => _inner.current(id);
  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
    String op,
    Future<T> Function() action,
  ) =>
      _inner.withStagingLock(op, action);
  @override
  Future<void> discardStaged(String op) => _inner.discardStaged(op);
  @override
  Future<void> discardBackups(String op) => _inner.discardBackups(op);
  @override
  Future<BackupEntry?> readBackup(String op, String id) =>
      _inner.readBackup(op, id);
  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) =>
      _inner.putIfMatches(id, expected: expected, record: record);
  @override
  Future<RestoreMarker?> readMarker() => _inner.readMarker();
  @override
  Future<void> recordReconciliation(
    String op,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  }) =>
      _inner.recordReconciliation(
        op,
        id,
        stagedRecord,
        observedRecord,
        outcome: outcome,
      );
  @override
  Future<void> stage(String op, String id, Map<String, Object?> record) async {
    await _stageFn(op, id, record);
    _cancel.cancel();
  }

  @override
  Future<Map<String, Object?>?> staged(String op, String id) =>
      _inner.staged(op, id);
  @override
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next) =>
      _inner.transitionMarker(expected, next);
}
