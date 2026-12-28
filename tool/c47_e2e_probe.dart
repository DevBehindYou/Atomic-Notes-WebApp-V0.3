import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:atomic_notes_webapp/database/note.dart' show NoteKind;
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/local_note_document.dart';
import 'package:atomic_notes_webapp/platform/local_notes_store.dart';
import 'package:atomic_notes_webapp/recovery/archive_manifest.dart';
import 'package:atomic_notes_webapp/recovery/browser_backup_adapter.dart';
import 'package:atomic_notes_webapp/recovery/export_writer.dart';
import 'package:atomic_notes_webapp/recovery/import_validator.dart';
import 'package:atomic_notes_webapp/recovery/restore_coordinator.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

@JS('window.location.href')
external JSString get _href;

@JS('window.fetch')
external JSPromise<_JsResponse> _fetch(JSString url, JSObject init);

// Deterministic synthetic IDs and namespaces (no real account identifiers).
const String kC47ConflictNoteId = '00000000-0000-4000-8000-00000000c471';
const String kC47RetryNoteId = '00000000-0000-4000-8000-00000000c472';
const String kC47ArchiveSourceId = '00000000-0000-4000-8000-00000000c473';
const String kC47TargetKeepId = '00000000-0000-4000-8000-00000000c474';
const String kC47GuardKeepId = '00000000-0000-4000-8000-00000000c475';

const String _kArchiveTargetOwner = 'c47-archive-target-synthetic:v1';
const String _kArchiveGuardOwner = 'c47-archive-guard-synthetic:v1';

const String _kCreated = '2026-12-28T09:00:00.000123Z';
const String _kUpdated = '2026-12-28T10:15:30.654321Z';

const ArchiveVault _kVault = ArchiveVault(
  encVersion: 1,
  kdfMemory: 65536,
  kdfIterations: 3,
  kdfParallelism: 1,
);

const List<int> _kTestKey = <int>[
  0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, //
  16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31,
];
const List<int> _kTestSalt = <int>[
  100, 101, 102, 103, 104, 105, 106, 107, //
  108, 109, 110, 111, 112, 113, 114, 115,
];

// Valid tiny 1x1 baseline JPEG matching native NoteImageContent.decode.
const String _kTinyJpegBase64 =
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==';

void _require(bool condition, String reason) {
  if (!condition) throw StateError(reason);
}

String _sha256Hex(List<int> bytes) {
  final digest = const DartSha256().hashSync(bytes).bytes;
  return [for (final b in digest) b.toRadixString(16).padLeft(2, '0')].join();
}

Future<void> _report(String role, Map<String, Object?> payload) async {
  await _fetch(
    '/probe-done?role=${Uri.encodeQueryComponent(role)}'.toJS,
    <String, Object?>{
      'method': 'POST',
      'headers': <String, String>{'Content-Type': 'application/json'},
      'body': jsonEncode(payload),
    }.jsify()! as JSObject,
  ).toDart;
}

Future<void> _postAtna(String plainB64, String encryptedB64) async {
  final resp = await _fetch(
    '/verify-atna'.toJS,
    <String, Object?>{
      'method': 'POST',
      'headers': <String, String>{'Content-Type': 'application/json'},
      'body': jsonEncode(<String, String>{
        'plain': plainB64,
        'encrypted': encryptedB64,
      }),
    }.jsify()! as JSObject,
  ).toDart;
  _require(resp.ok, 'independent_atna_verification_failed');
}

extension type _JsResponse(JSObject _) implements JSObject {
  external bool get ok;
}

class _SimulatedCrash implements Exception {
  const _SimulatedCrash();
}

final class _CrashableStage implements RestoreStore {
  _CrashableStage(
    this.inner, {
    this.crashOnStageAt,
    this.crashAfterPutAt,
  });

  final BrowserRestoreStageStore inner;
  final int? crashOnStageAt;
  final int? crashAfterPutAt;
  int _stages = 0;
  int _puts = 0;

  @override
  Future<Map<String, Object?>?> current(String id) => inner.current(id);
  @override
  Future<RestoreMarker?> readMarker() => inner.readMarker();
  @override
  Future<bool> claimMarker(RestoreMarker marker) => inner.claimMarker(marker);
  @override
  Future<bool> transitionMarker(RestoreMarker expected, RestoreMarker next) =>
      inner.transitionMarker(expected, next);
  @override
  Future<bool> clearMarkerIfMatches(RestoreMarker expected) =>
      inner.clearMarkerIfMatches(expected);
  @override
  Future<Map<String, Object?>?> staged(String op, String id) =>
      inner.staged(op, id);
  @override
  Future<void> discardStaged(String op) => inner.discardStaged(op);
  @override
  Future<StagingLockResult<T>> withStagingLock<T>(
    String op,
    Future<T> Function() action,
  ) =>
      inner.withStagingLock(op, action);
  @override
  Future<void> discardBackups(String op) => inner.discardBackups(op);
  @override
  Future<BackupEntry?> readBackup(String op, String id) =>
      inner.readBackup(op, id);
  @override
  Future<void> backup(String op, String id, Map<String, Object?>? prev) =>
      inner.backup(op, id, prev);
  @override
  Future<void> recordReconciliation(
    String op,
    String id,
    Map<String, Object?> stagedRecord,
    Map<String, Object?> observedRecord, {
    String outcome = 'preservedNewerEdit',
  }) =>
      inner.recordReconciliation(
        op,
        id,
        stagedRecord,
        observedRecord,
        outcome: outcome,
      );

  @override
  Future<void> stage(String op, String id, Map<String, Object?> record) async {
    _stages++;
    if (crashOnStageAt != null && _stages == crashOnStageAt) {
      throw const _SimulatedCrash();
    }
    await inner.stage(op, id, record);
  }

  @override
  Future<bool> putIfMatches(
    String id, {
    required Map<String, Object?>? expected,
    required Map<String, Object?> record,
  }) async {
    final wrote =
        await inner.putIfMatches(id, expected: expected, record: record);
    if (wrote) {
      _puts++;
      if (crashAfterPutAt != null && _puts == crashAfterPutAt) {
        throw const _SimulatedCrash();
      }
    }
    return wrote;
  }
}

String _snapshotDigest(ProfileSnapshot snap) {
  final rows = snap.notes.values.toList()..sort((a, b) => a.id.compareTo(b.id));
  final canonical = <Map<String, Object?>>[
    for (final n in rows)
      <String, Object?>{
        'id': n.id,
        'kind': n.kind.name,
        'updatedAt': n.updatedAt,
        'contentSig': n.contentSig,
        'dirty': n.dirty,
        'deleted': n.deleted,
        'pinned': n.pinned,
        'important': n.important,
        'locked': n.locked,
      },
  ];
  return _sha256Hex(utf8.encode(jsonEncode(canonical)));
}

Map<String, Object?> _summarizeSnapshot(ProfileSnapshot snap) {
  final active = snap.notes.values.where((n) => !n.deleted).toList()
    ..sort((a, b) => a.id.compareTo(b.id));
  var totalImages = 0;
  var totalImageBytes = 0;
  var maxTagCount = 0;
  var anyBold = false;
  var anyChecklistDone = false;
  var anyChecklistOpen = false;
  var anyDirty = false;
  var hasE2eText = false;
  var hasRetryText = false;
  var hasTabAWins = false;
  var hasTabBStale = false;
  var hasTabAOriginal = false;
  var hasTabBCopy = false;
  var hasFocusTypedText = false;
  var originalHasTabAOriginal = false;
  var copyHasTabBCopy = false;
  var imageSha256 = '';

  for (final note in active) {
    if (note.dirty) anyDirty = true;
    final isRich = note.items.length == 1 &&
        note.items.single.text == kLocalRichFormatMarker;
    if (isRich) {
      final doc = LocalNoteDocument.fromFields(
        kind: note.kind,
        body: note.body,
        items: <LocalTodoItem>[
          for (final item in note.items)
            LocalTodoItem(text: item.text, done: item.done),
        ],
      );
      if (doc.tags.length > maxTagCount) maxTagCount = doc.tags.length;
      for (final line in doc.lines) {
        if (line.isImage && line.imageBase64 != null) {
          final bytes = base64Decode(line.imageBase64!);
          totalImages++;
          totalImageBytes += bytes.length;
          if (imageSha256.isEmpty) imageSha256 = _sha256Hex(bytes);
        } else {
          if (line.styles
              .any((s) => (s.flags & LocalNoteTextStyle.bold) != 0)) {
            anyBold = true;
          }
          if (line.isChecklist && line.done) anyChecklistDone = true;
          if (line.isChecklist && !line.done) anyChecklistOpen = true;
          if (line.text.contains('C47 prose line')) hasE2eText = true;
          if (line.text.contains('pending-retry')) hasRetryText = true;
          if (line.text.contains('tab-a-wins')) hasTabAWins = true;
          if (line.text.contains('tab-b-stale')) hasTabBStale = true;
          if (line.text.contains('tab-a-original')) {
            hasTabAOriginal = true;
            if (note.id == kC47ConflictNoteId) originalHasTabAOriginal = true;
          }
          if (line.text.contains('tab-b-copy')) {
            hasTabBCopy = true;
            if (note.id != kC47ConflictNoteId) copyHasTabBCopy = true;
          }
          if (line.text.contains('C47 focus dra!ft')) hasFocusTypedText = true;
        }
      }
    } else {
      if (note.body.contains('C47 prose line')) hasE2eText = true;
      if (note.body.contains('pending-retry')) hasRetryText = true;
      if (note.body.contains('tab-a-wins')) hasTabAWins = true;
      if (note.body.contains('tab-b-stale')) hasTabBStale = true;
      if (note.body.contains('tab-a-original')) {
        hasTabAOriginal = true;
        if (note.id == kC47ConflictNoteId) originalHasTabAOriginal = true;
      }
      if (note.body.contains('tab-b-copy')) {
        hasTabBCopy = true;
        if (note.id != kC47ConflictNoteId) copyHasTabBCopy = true;
      }
      if (note.body.contains('C47 focus dra!ft')) hasFocusTypedText = true;
      for (final item in note.items) {
        if (item.done) {
          anyChecklistDone = true;
        } else {
          anyChecklistOpen = true;
        }
      }
    }
  }

  return <String, Object?>{
    'ok': true,
    'recordCount': active.length,
    'totalStoredCount': snap.notes.length,
    'digest': _snapshotDigest(snap),
    'imageCount': totalImages,
    'imageRawBytes': totalImageBytes,
    'imageSha256': imageSha256,
    'tagCount': maxTagCount,
    'hasBold': anyBold,
    'hasChecklistDone': anyChecklistDone,
    'hasChecklistOpen': anyChecklistOpen,
    'hasDirty': anyDirty,
    'hasE2eText': hasE2eText,
    'hasRetryText': hasRetryText,
    'hasTabAWins': hasTabAWins,
    'hasTabBStale': hasTabBStale,
    'hasTabAOriginal': hasTabAOriginal,
    'hasTabBCopy': hasTabBCopy,
    'originalHasTabAOriginal': originalHasTabAOriginal,
    'copyHasTabBCopy': copyHasTabBCopy,
    'hasFocusTypedText': hasFocusTypedText,
  };
}

String _mixedBody({
  required String tag,
  required String prose,
  required String checkText,
  required bool checkDone,
}) =>
    jsonEncode(<String, Object>{
      'v': 2,
      'tags': <String>[tag],
      'blocks': <Map<String, Object>>[
        <String, Object>{
          'text': prose,
          'checklist': false,
          'done': false,
          'styles': <List<int>>[
            <int>[0, prose.length.clamp(0, 4), LocalNoteTextStyle.bold],
          ],
        },
        <String, Object>{
          'text': checkText,
          'checklist': true,
          'done': checkDone,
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

Future<void> _seedSingle(ProfileNote note, String role) async {
  const ctx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final store = await ProfileStore.open(ctx);
  try {
    final before = await store.read();
    await store.commit(before, <ProfileNote>[note]);
    await _report(role, _summarizeSnapshot(await store.read()));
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
    await _report(role, _summarizeSnapshot(snap));
  } finally {
    store.close();
  }
}

Future<void> _runArchiveRoundtrip(String role) async {
  const srcCtx = BrowserOwnerContext(
    owner: kLocalWorkspaceOwner,
    epoch: kLocalWorkspaceEpoch,
  );
  final srcStore = await ProfileStore.open(srcCtx);
  String sourceDigestBefore = '';
  String sourceDigestAfter = '';
  String plainB64 = '';
  String encryptedB64 = '';
  bool stagingCrashPreservedPrior = false;
  bool stagingResumeClearedMarker = false;
  bool commitCrashEnteredCommitting = false;
  bool commitResumeFinishedExact = false;
  bool commitResumeClearedMarker = false;
  bool backupEntryPreserved = false;
  bool targetRestoredExact = false;
  bool corruptRestoreRefused = false;
  bool outboxGuardRefused = false;
  bool rejectedRestorePreservedPrior = false;
  int exportedRawImageBytes = 0;

  try {
    final empty = await srcStore.read();
    await srcStore.commit(empty, <ProfileNote>[
      ProfileNote(
        id: kC47ArchiveSourceId,
        kind: NoteKind.text,
        title: 'C47 Archive Mixed',
        body: _mixedBody(
          tag: 'archive',
          prose: 'Archive prose line',
          checkText: 'Archive check',
          checkDone: true,
        ),
        items: const <({String text, bool done})>[
          (text: kLocalRichFormatMarker, done: false),
        ],
        pinned: true,
        important: true,
        createdAt: _kCreated,
        updatedAt: _kUpdated,
        dirty: true,
      ),
    ]);
    final srcSnapBefore = await srcStore.read();
    sourceDigestBefore = _snapshotDigest(srcSnapBefore);

    final srcAdapter = BrowserBackupAdapter(
      store: srcStore,
      expectedOwner: kLocalWorkspaceOwner,
    );
    final plainTarget = MemoryExportTarget();
    await srcAdapter.exportArchive(plainTarget, vault: _kVault);
    final encTarget = MemoryExportTarget();
    await srcAdapter.exportArchive(
      encTarget,
      key: ArchiveKey.forTesting(SecretKey(_kTestKey), _kTestSalt),
      vault: _kVault,
    );
    final plainBytes = plainTarget.committed!;
    final encBytes = encTarget.committed!;
    plainB64 = base64Encode(plainBytes);
    encryptedB64 = base64Encode(encBytes);
    await _postAtna(plainB64, encryptedB64);

    // Import into second disposable namespace: staging interruption -> resume -> commit interruption -> resume.
    final tgtStore = await ProfileStore.open(
      const BrowserOwnerContext(owner: _kArchiveTargetOwner, epoch: 1),
    );
    final tgtStage = await BrowserRestoreStageStore.open(
      profileStore: tgtStore,
      expectedOwner: _kArchiveTargetOwner,
    );
    try {
      final tgtEmpty = await tgtStore.read();
      await tgtStore.commit(tgtEmpty, <ProfileNote>[
        ProfileNote(
          id: kC47TargetKeepId,
          title: 'Device only',
          body: 'Keep intact',
          createdAt: _kCreated,
          updatedAt: _kUpdated,
        ),
      ]);

      // Phase A: staging interruption.
      final stageCrashAdapter = BrowserBackupAdapter(
        store: tgtStore,
        expectedOwner: _kArchiveTargetOwner,
        stageStore: _CrashableStage(tgtStage, crashOnStageAt: 1),
      );
      final previewA =
          await stageCrashAdapter.inspect(ArchiveByteSource.bytes(plainBytes));
      _require(previewA.canRestore, 'archive_preview_not_restorable');
      var crashedStage = false;
      try {
        await stageCrashAdapter.restore(
          () => ArchiveByteSource.bytes(plainBytes),
          approved: previewA,
        );
      } on _SimulatedCrash {
        crashedStage = true;
      }
      _require(crashedStage, 'did_not_crash_in_staging');
      final markerA = await tgtStage.readMarker();
      _require(markerA?.phase == RestorePhase.staging, 'marker_not_staging');
      final snapAfterStageCrash = await tgtStore.read();
      stagingCrashPreservedPrior = snapAfterStageCrash.notes.length == 1 &&
          snapAfterStageCrash.notes.containsKey(kC47TargetKeepId);

      final resumeAdapterA = BrowserBackupAdapter(
        store: tgtStore,
        expectedOwner: _kArchiveTargetOwner,
        stageStore: tgtStage,
      );
      final resumedA = await resumeAdapterA.resume();
      stagingResumeClearedMarker =
          resumedA == null && await tgtStage.readMarker() == null;

      // Phase B: committing interruption.
      final commitCrashAdapter = BrowserBackupAdapter(
        store: tgtStore,
        expectedOwner: _kArchiveTargetOwner,
        stageStore: _CrashableStage(tgtStage, crashAfterPutAt: 1),
      );
      final previewB =
          await commitCrashAdapter.inspect(ArchiveByteSource.bytes(plainBytes));
      var crashedCommit = false;
      try {
        await commitCrashAdapter.restore(
          () => ArchiveByteSource.bytes(plainBytes),
          approved: previewB,
        );
      } on _SimulatedCrash {
        crashedCommit = true;
      }
      _require(crashedCommit, 'did_not_crash_in_commit');
      final markerB = await tgtStage.readMarker();
      commitCrashEnteredCommitting = markerB?.phase == RestorePhase.committing;
      _require(commitCrashEnteredCommitting, 'marker_not_committing');

      final resumeAdapterB = BrowserBackupAdapter(
        store: tgtStore,
        expectedOwner: _kArchiveTargetOwner,
        stageStore: tgtStage,
      );
      final finishedOp = await resumeAdapterB.resume();
      commitResumeFinishedExact = finishedOp == markerB!.operationId;
      commitResumeClearedMarker = await tgtStage.readMarker() == null;
      final backups = await tgtStage.readBackups(markerB.operationId);
      backupEntryPreserved = backups != null &&
          backups.containsKey(kC47ArchiveSourceId) &&
          backups[kC47ArchiveSourceId] == null;

      final restoredSnap = await tgtStore.read();
      final restored = restoredSnap.notes[kC47ArchiveSourceId];
      if (restored != null && restoredSnap.notes.length == 2) {
        final summary = ArchiveNoteContentValidator.inspectContent(
          portableNoteFromProfile(restored),
        );
        final doc = LocalNoteDocument.fromFields(
          kind: restored.kind,
          body: restored.body,
          items: <LocalTodoItem>[
            for (final i in restored.items)
              LocalTodoItem(text: i.text, done: i.done),
          ],
        );
        var hasBold = false;
        var hasDoneCheck = false;
        var imgBytes = 0;
        for (final line in doc.lines) {
          if (line.isImage && line.imageBase64 != null) {
            imgBytes += base64Decode(line.imageBase64!).length;
          } else {
            if (line.styles
                .any((s) => (s.flags & LocalNoteTextStyle.bold) != 0)) {
              hasBold = true;
            }
            if (line.isChecklist && line.done) hasDoneCheck = true;
          }
        }
        exportedRawImageBytes = imgBytes;
        targetRestoredExact =
            restoredSnap.notes.containsKey(kC47TargetKeepId) &&
                restored.pinned &&
                restored.important &&
                restored.dirty &&
                restored.updatedAt == _kUpdated &&
                portableNoteFromProfile(restored).contentSig ==
                    restored.contentSig &&
                !summary.isReadOnly &&
                summary.imageCount == 1 &&
                summary.tags.length == 1 &&
                summary.tags.single == 'archive' &&
                hasBold &&
                hasDoneCheck &&
                imgBytes > 0 &&
                imgBytes <= 60000;
      }
    } finally {
      tgtStage.close();
      tgtStore.close();
    }

    // Phase C: corrupt archive + pending-outbox refused guard on third namespace.
    final guardStore = await ProfileStore.open(
      const BrowserOwnerContext(owner: _kArchiveGuardOwner, epoch: 1),
    );
    try {
      final guardEmpty = await guardStore.read();
      final seededGuard = await guardStore.commit(guardEmpty, <ProfileNote>[
        ProfileNote(
          id: kC47GuardKeepId,
          title: 'Pending guard note',
          body: 'Must stay queued',
          createdAt: _kCreated,
          updatedAt: _kUpdated,
          dirty: true,
        ),
      ]);
      final queued = await guardStore.preparePush(
        seededGuard,
        <String>[kC47GuardKeepId],
        mode: SyncEnvelopeMode.instant,
      );
      final guardDigestBefore = _snapshotDigest(queued);
      final guardAdapter = BrowserBackupAdapter(
        store: guardStore,
        expectedOwner: _kArchiveGuardOwner,
      );

      final corruptBytes = List<int>.of(plainBytes.take(plainBytes.length - 4));
      try {
        final corruptPreview =
            await guardAdapter.inspect(ArchiveByteSource.bytes(corruptBytes));
        corruptRestoreRefused = !corruptPreview.canRestore;
      } catch (_) {
        corruptRestoreRefused = true;
      }

      final validPreview =
          await guardAdapter.inspect(ArchiveByteSource.bytes(plainBytes));
      try {
        await guardAdapter.restore(
          () => ArchiveByteSource.bytes(plainBytes),
          approved: validPreview,
        );
      } on RestoreRefused {
        outboxGuardRefused = true;
      }

      final guardAfter = await guardStore.read();
      rejectedRestorePreservedPrior =
          _snapshotDigest(guardAfter) == guardDigestBefore &&
              guardAfter.push != null &&
              guardAfter.notes.length == 1;
    } finally {
      guardStore.close();
    }

    final srcSnapAfter = await srcStore.read();
    sourceDigestAfter = _snapshotDigest(srcSnapAfter);
  } finally {
    srcStore.close();
  }

  await _report(role, <String, Object?>{
    'ok': true,
    'sourceUnchanged': sourceDigestBefore.isNotEmpty &&
        sourceDigestBefore == sourceDigestAfter,
    'stagingCrashPreservedPrior': stagingCrashPreservedPrior,
    'stagingResumeClearedMarker': stagingResumeClearedMarker,
    'commitCrashEnteredCommitting': commitCrashEnteredCommitting,
    'commitResumeFinishedExact': commitResumeFinishedExact,
    'commitResumeClearedMarker': commitResumeClearedMarker,
    'backupEntryPreserved': backupEntryPreserved,
    'targetRestoredExact': targetRestoredExact,
    'corruptRestoreRefused': corruptRestoreRefused,
    'outboxGuardRefused': outboxGuardRefused,
    'rejectedRestorePreservedPrior': rejectedRestorePreservedPrior,
    'exportedRawImageBytes': exportedRawImageBytes,
  });
}

Future<void> main() async {
  String role = 'unknown';
  try {
    final uri = Uri.parse(_href.toDart);
    role = uri.queryParameters['role'] ?? uri.path.replaceFirst('/', '');
    switch (uri.path) {
      case '/inspect':
        await _inspect(role);
      case '/seed-retry':
        await _seedSingle(
          ProfileNote(
            id: kC47RetryNoteId,
            kind: NoteKind.text,
            title: 'C47 Retry Note',
            body: _mixedBody(
              tag: 'retry',
              prose: 'Durable baseline',
              checkText: 'Retry check',
              checkDone: false,
            ),
            items: const <({String text, bool done})>[
              (text: kLocalRichFormatMarker, done: false),
            ],
            pinned: true,
            important: false,
            createdAt: _kCreated,
            updatedAt: _kUpdated,
            dirty: true,
          ),
          role,
        );
      case '/seed-conflict':
        await _seedSingle(
          ProfileNote(
            id: kC47ConflictNoteId,
            kind: NoteKind.text,
            title: 'C47 Conflict Note',
            body: _mixedBody(
              tag: 'sync',
              prose: 'Initial durable line',
              checkText: 'Review diff',
              checkDone: false,
            ),
            items: const <({String text, bool done})>[
              (text: kLocalRichFormatMarker, done: false),
            ],
            pinned: true,
            important: false,
            createdAt: _kCreated,
            updatedAt: _kUpdated,
            dirty: true,
          ),
          role,
        );
      case '/archive-roundtrip':
        await _runArchiveRoundtrip(role);
      default:
        await _report('unknown', <String, Object?>{'ok': false});
    }
  } catch (error) {
    await _report(role, <String, Object?>{
      'ok': false,
      'type': error.runtimeType.toString(),
      'reason': error.toString().length > 160
          ? error.toString().substring(0, 160)
          : error.toString(),
    });
  }
}
