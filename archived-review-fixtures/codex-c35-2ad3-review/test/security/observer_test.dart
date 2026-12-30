import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/security/vault_crypto.dart';
import 'package:atomic_notes_webapp/security/vault_lifecycle.dart';
import 'package:atomic_notes_webapp/security/vault_lifecycle_hooks.dart';
import 'package:atomic_notes_webapp/security/vault_worker_client.dart';
import 'package:atomic_notes_webapp/security/vault_worker_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

const String _ownerAlice = 'alice-owner-secret-id';
const String _ownerBob = 'bob-owner-secret-id';
const String _phraseOne = 'alpha bravo charlie delta echo foxtrot';
const String _phraseTwo = 'golf hotel india juliet kilo lima';

String _validVerifier({int seed = 1}) {
  // Base64 of 40 bytes (>= nonceLength(12) + macLength(16)).
  return base64Encode(List<int>.generate(40, (i) => (i + seed) & 0xff));
}

VaultDescriptor _descriptor({
  String owner = _ownerAlice,
  String? verifier,
  VaultKdfProfile kdf = const VaultKdfProfile.production(),
}) =>
    VaultDescriptor(
      owner: owner,
      verifier: verifier ?? _validVerifier(),
      kdf: kdf,
    );

final class _UnlockCall {
  _UnlockCall({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
    required this.verifier,
    required this.kdf,
    required this.phraseBytesCopy,
  });

  final String jobId;
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;
  final String verifier;
  final VaultKdfProfile kdf;
  final Uint8List phraseBytesCopy;
}

final class _SealCall {
  _SealCall({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
    required this.content,
  });

  final String jobId;
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;
  final VaultNoteContent content;
}

final class _OpenCall {
  _OpenCall({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
    required this.encVersion,
    required this.payload,
  });

  final String jobId;
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;
  final int encVersion;
  final String payload;
}

final class _FakeVaultWorkerClient implements VaultWorkerClient {
  _FakeVaultWorkerClient({
    this.autoReady = true,
    this.startError,
  });

  final bool autoReady;
  final VaultException? startError;

  void Function(VaultWorkerReply reply)? _onReply;
  void Function(VaultFailure failure)? _onError;

  bool started = false;
  bool terminated = false;
  final List<int> lockGenerations = <int>[];
  final List<_UnlockCall> unlocks = <_UnlockCall>[];
  final List<_SealCall> seals = <_SealCall>[];
  final List<_OpenCall> opens = <_OpenCall>[];
  Uint8List? lastCallerPhraseBuffer;

  @override
  void attach({
    required void Function(VaultWorkerReply reply) onReply,
    required void Function(VaultFailure failure) onError,
  }) {
    _onReply = onReply;
    _onError = onError;
  }

  @override
  void start() {
    started = true;
    final error = startError;
    if (error != null) {
      throw error;
    }
    if (autoReady) {
      emitReply(const WorkerReadyReply());
    }
  }

  @override
  void sendUnlock({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required String verifier,
    required VaultKdfProfile kdf,
    required Uint8List phraseBytes,
  }) {
    lastCallerPhraseBuffer = phraseBytes;
    final copy = Uint8List.fromList(phraseBytes);
    zeroVaultBytes(phraseBytes);
    unlocks.add(
      _UnlockCall(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        verifier: verifier,
        kdf: kdf,
        phraseBytesCopy: copy,
      ),
    );
  }

  @override
  void sendSeal({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required VaultNoteContent content,
  }) {
    seals.add(
      _SealCall(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        content: content,
      ),
    );
  }

  @override
  void sendOpen({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required int encVersion,
    required String payload,
  }) {
    opens.add(
      _OpenCall(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        encVersion: encVersion,
        payload: payload,
      ),
    );
  }

  @override
  void sendLock(int generation) {
    lockGenerations.add(generation);
  }

  @override
  void terminate() {
    terminated = true;
  }

  /// Deliberately allows delivering replies even after [terminate] to verify
  /// the controller ignores delayed messages from terminated workers.
  void emitReply(VaultWorkerReply reply) {
    _onReply?.call(reply);
  }

  /// Deliberately allows delivering errors even after [terminate] to verify
  /// stale worker errors cannot disturb a newer session.
  void emitError(VaultFailure failure) {
    _onError?.call(failure);
  }

  void completeUnlock(_UnlockCall call) {
    emitReply(
      WorkerUnlockedReply(
        jobId: call.jobId,
        generation: call.generation,
        owner: call.owner,
        epoch: call.epoch,
        sessionRef: call.sessionRef,
      ),
    );
  }

  void failUnlock(_UnlockCall call, VaultFailure code) {
    emitReply(
      WorkerFailedReply(
        jobId: call.jobId,
        generation: call.generation,
        owner: call.owner,
        epoch: call.epoch,
        sessionRef: call.sessionRef,
        code: code,
      ),
    );
  }
}

// Add to a disposable copy of vault_lifecycle_test.dart before void main(),
// and call observerChecks() at the beginning of main. No real accounts or keys.
void observerChecks() {
  const first = VaultOwnerContext(owner: _ownerAlice, epoch: 1);
  const newer = VaultOwnerContext(owner: _ownerAlice, epoch: 2);
  const other = VaultOwnerContext(owner: _ownerBob, epoch: 1);
  late List<_FakeVaultWorkerClient> workers;
  late BrowserVaultController controller;
  setUp(() {
    workers = [];
    controller = BrowserVaultController(workerFactory: () {
      final w = _FakeVaultWorkerClient();
      workers.add(w);
      return w;
    });
    controller.bindContext(first);
  });
  tearDown(() => controller.dispose());

  Future<VaultUnlockResult> submit([String phrase = _phraseOne]) =>
      controller.unlock(context:first, descriptor:_descriptor(), phrase:phrase);

  test('observer normalized equivalent joins', () async {
    final f = submit();
    final g = submit('  ${_phraseOne.toUpperCase()} ');
    workers.single.completeUnlock(workers.single.unlocks.single);
    expect((await f).unlocked, isTrue);
    expect((await g).deduplicated, isTrue);
  });
  test('observer same size distinct input is busy', () async {
    final f = submit();
    final g = submit(_phraseOne.split(' ').reversed.join(' '));
    workers.single.completeUnlock(workers.single.unlocks.single);
    expect((await f).unlocked, isTrue);
    final r = await g;
    expect(r.failure, VaultFailure.busy, reason: r.toString());
    expect(r.sessionRef, isNull);
  });
  for (final event in ['epoch', 'owner', 'invalidated', 'logout', 'pagehide', 'resume']) {
    test('observer stale request after $event starts no work', () async {
      final gate = Completer<void>();
      Future<void>? done;
      switch (event) {
        case 'epoch': controller.onEpochChanged(newer);
        case 'owner': controller.onOwnerChanged(other);
        case 'invalidated': controller.onSessionInvalidated();
        case 'logout': done = controller.logout(sendLogout: (_) => gate.future);
        case 'pagehide': controller.onPageHide();
        case 'resume': controller.onPageHide(); controller.onPageShow(persisted:true);
      }
      final expectedContext = controller.context;
      final lateRequest = submit();
      final count = workers.length;
      if (count > 0) controller.cancel();
      gate.complete();
      await done;
      await lateRequest;
      expect(count, 0, reason:'stale request admitted before revalidation');
      expect(controller.context, expectedContext);
      expect(controller.isUnlocked, isFalse);
    });
  }
}


// Append this function before main() in a temporary copy of the
// submitted vault_lifecycle_test.dart. Call observerAfter() from main.
void observerAfter() {
  const old = VaultOwnerContext(owner: _ownerAlice, epoch: 1);
  const newer = VaultOwnerContext(owner: _ownerAlice, epoch: 2);
  const other = VaultOwnerContext(owner: _ownerBob, epoch: 1);
  for (final event in ['owner', 'epoch', 'retry', 'missing verifier', 'current']) {
    test('after revalidation $event', () async {
      final workers = <_FakeVaultWorkerClient>[];
      final c = BrowserVaultController(workerFactory: () {
        final w = _FakeVaultWorkerClient();
        workers.add(w);
        return w;
      });
      addTearDown(c.dispose);
      c.bindContext(old);
      final active = event == 'owner' ? other : newer;
      if (event == 'owner') {
        c.onOwnerChanged(active);
      } else {
        c.onEpochChanged(active);
      }
      c.revalidate(active);
      expect(c.context, active);
      expect(c.requiresRevalidation, isFalse);
      if (event == 'retry') {
        final now = c.unlock(context: active, descriptor: _descriptor(), phrase: _phraseOne);
        final w = workers.single;
        w.failUnlock(w.unlocks.single, VaultFailure.wrongPhrase);
        expect((await now).failure, VaultFailure.wrongPhrase);
        expect(c.context, active);
      }
      final before = workers.length;
      final generation = c.generation;
      final request = event == 'current' ? active : old;
      final result = c.unlock(
        context: request,
        descriptor: event == 'missing verifier'
            ? const VaultDescriptor(owner: _ownerAlice, verifier: null)
            : _descriptor(owner: request.owner),
        phrase: _phraseOne,
      );
      if (workers.length > before) {
        final w = workers.last;
        w.completeUnlock(w.unlocks.single);
      }
      final r = await result;
      if (event == 'current') {
        expect(r.unlocked, isTrue);
        expect(workers.length - before, 1);
        expect(c.context, active);
      } else {
        expect([workers.length - before, c.context == active, c.generation == generation,
                c.isUnlocked, r.unlocked, r.sessionRef == null],
               [0, true, true, false, false, true],
               reason:'starts, context preserved, generation preserved, active, success, no reference');
      }
    });
  }
}


void main() {
  observerChecks();
  observerAfter();
  const aliceCtx = VaultOwnerContext(owner: _ownerAlice, epoch: 1);
  const aliceEpoch2 = VaultOwnerContext(owner: _ownerAlice, epoch: 2);
  const bobCtx = VaultOwnerContext(owner: _ownerBob, epoch: 1);

  final sampleNote = VaultNoteContent(
    title: 'Sensitive Title XYZ',
    body: 'Top secret body content 123',
    items: const <Map<String, Object?>>[
      <String, Object?>{'t': 'buy milk secret', 'd': false},
    ],
  );

  group('BrowserVaultController happy path', () {
    test('unlock -> sealNote -> openNote -> lock with opaque sessionRef',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      expect(controller.status, VaultSessionStatus.locked);
      expect(controller.isUnlocked, isFalse);
      expect(controller.sessionRef, isNull);
      expect(controller.activeJobCount, 0);

      final unlockFuture = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );

      expect(controller.status, VaultSessionStatus.unlocking);
      expect(controller.activeJobCount, 1);
      expect(controller.peakActiveJobs, 1);
      expect(workers, hasLength(1));

      final worker = workers.single;
      final call = worker.unlocks.single;
      expect(utf8.decode(call.phraseBytesCopy), _phraseOne);
      expect(worker.lastCallerPhraseBuffer!.every((b) => b == 0), isTrue);

      worker.completeUnlock(call);
      final result = await unlockFuture;

      expect(result.unlocked, isTrue);
      expect(result.failure, isNull);
      expect(result.deduplicated, isFalse);
      expect(result.sessionRef, isNotNull);
      expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(result.sessionRef!), isTrue);
      expect(result.sessionRef, isNot(contains(_ownerAlice)));
      expect(controller.isUnlocked, isTrue);
      expect(controller.sessionRef, result.sessionRef);
      expect(controller.activeJobCount, 0);

      final sealFuture = controller.sealNote(sampleNote);
      expect(controller.activeJobCount, 1);
      expect(controller.peakActiveJobs, 1);
      final sealCall = worker.seals.single;
      worker.emitReply(
        WorkerSealedReply(
          jobId: sealCall.jobId,
          generation: sealCall.generation,
          owner: sealCall.owner,
          epoch: sealCall.epoch,
          sessionRef: sealCall.sessionRef,
          encVersion: 1,
          payload: base64Encode(List<int>.filled(48, 7)),
        ),
      );
      final sealed = await sealFuture;
      expect(sealed, isNotEmpty);

      final openFuture = controller.openNote(encVersion: 1, payload: sealed);
      expect(controller.activeJobCount, 1);
      expect(controller.peakActiveJobs, 1);
      final openCall = worker.opens.single;
      worker.emitReply(
        WorkerOpenedReply(
          jobId: openCall.jobId,
          generation: openCall.generation,
          owner: openCall.owner,
          epoch: openCall.epoch,
          sessionRef: openCall.sessionRef,
          content: sampleNote,
        ),
      );
      final opened = await openFuture;
      expect(opened.title, sampleNote.title);
      expect(opened.body, sampleNote.body);
      expect(opened.items, sampleNote.items);

      final genBeforeLock = controller.generation;
      controller.lock();
      expect(controller.status, VaultSessionStatus.locked);
      expect(controller.isUnlocked, isFalse);
      expect(controller.sessionRef, isNull);
      expect(controller.generation, greaterThan(genBeforeLock));
      expect(worker.lockGenerations, isNotEmpty);
      expect(worker.terminated, isTrue);

      await expectLater(
        controller.sealNote(sampleNote),
        throwsA(
          isA<VaultException>().having(
            (e) => e.code,
            'code',
            VaultFailure.locked,
          ),
        ),
      );
      await expectLater(
        controller.openNote(encVersion: 1, payload: sealed),
        throwsA(
          isA<VaultException>().having(
            (e) => e.code,
            'code',
            VaultFailure.locked,
          ),
        ),
      );
    });
  });

  group('bounded concurrency and deduplication', () {
    test('equivalent overlapping unlock requests join one worker job',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      final f1 = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      final f2 = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: '  ALPHA   Bravo\tcharlie   delta echo  foxtrot  ',
      );

      expect(workers, hasLength(1));
      expect(controller.activeJobCount, 1);
      expect(controller.peakActiveJobs, 1);

      workers.single.completeUnlock(workers.single.unlocks.single);
      final r1 = await f1;
      final r2 = await f2;

      expect(r1.unlocked, isTrue);
      expect(r1.deduplicated, isFalse);
      expect(r2.unlocked, isTrue);
      expect(r2.deduplicated, isTrue);
      expect(r2.sessionRef, r1.sessionRef);
    });

    test('different overlapping unlock receives busy without second worker',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      final f1 = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      final fDifferentPhrase = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseTwo,
      );
      final fDifferentVerifier = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(verifier: _validVerifier(seed: 99)),
        phrase: _phraseOne,
      );

      expect(workers, hasLength(1));
      expect(controller.peakActiveJobs, 1);
      expect((await fDifferentPhrase).failure, VaultFailure.busy);
      expect((await fDifferentVerifier).failure, VaultFailure.busy);

      workers.single.completeUnlock(workers.single.unlocks.single);
      expect((await f1).unlocked, isTrue);
    });

    test('never joins across owner change, epoch bump, or lock/re-unlock',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      final f1 = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      final crossOwner = await controller.unlock(
        context: bobCtx,
        descriptor: _descriptor(owner: _ownerBob),
        phrase: _phraseOne,
      );
      final crossEpoch = await controller.unlock(
        context: aliceEpoch2,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      expect(crossOwner.failure, VaultFailure.wrongOwner);
      expect(crossEpoch.failure, VaultFailure.epochMismatch);
      expect(workers, hasLength(1));

      controller.lock();
      expect((await f1).failure, VaultFailure.cancelled);
      expect(workers.single.terminated, isTrue);

      final f2 = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      expect(workers, hasLength(2));
      workers.last.completeUnlock(workers.last.unlocks.single);
      final r2 = await f2;
      expect(r2.unlocked, isTrue);
      expect(r2.deduplicated, isFalse);

      // Owner change after unlock locks and requires explicit revalidation.
      controller.onOwnerChanged(bobCtx);
      expect(controller.isUnlocked, isFalse);
      expect(controller.requiresRevalidation, isTrue);
      final blockedBeforeRevalidate = await controller.unlock(
        context: bobCtx,
        descriptor: _descriptor(owner: _ownerBob),
        phrase: _phraseOne,
      );
      expect(blockedBeforeRevalidate.failure, VaultFailure.sessionInvalidated);
      expect(workers, hasLength(2));

      controller.revalidate(bobCtx);
      expect(controller.isUnlocked, isFalse);
      expect(controller.requiresRevalidation, isFalse);
      final f3 = controller.unlock(
        context: bobCtx,
        descriptor: _descriptor(owner: _ownerBob),
        phrase: _phraseOne,
      );
      expect(workers, hasLength(3));
      workers.last.completeUnlock(workers.last.unlocks.single);
      expect((await f3).unlocked, isTrue);
      expect(workers[1].terminated, isTrue);
    });

    test(
        'same-length distinct phrases are busy while normalized equivalents join',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );
      controller.bindContext(aliceCtx);

      final primary = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      final equivalent = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: '  ${_phraseOne.toUpperCase()}  ',
      );
      final reversedSameLen = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne.split(' ').reversed.join(' '),
      );
      final singleCharSameLen = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: 'b${_phraseOne.substring(1)}',
      );

      expect(workers, hasLength(1));
      expect(controller.peakActiveJobs, 1);
      final revResult = await reversedSameLen;
      final charResult = await singleCharSameLen;
      expect(revResult.failure, VaultFailure.busy);
      expect(revResult.sessionRef, isNull);
      expect(revResult.deduplicated, isFalse);
      expect(charResult.failure, VaultFailure.busy);
      expect(charResult.sessionRef, isNull);

      workers.single.completeUnlock(workers.single.unlocks.single);
      final primaryResult = await primary;
      final equivResult = await equivalent;
      expect(primaryResult.unlocked, isTrue);
      expect(equivResult.unlocked, isTrue);
      expect(equivResult.deduplicated, isTrue);
      expect(equivResult.sessionRef, primaryResult.sessionRef);
      controller.dispose();
    });

    for (final event in const <String>[
      'epoch',
      'owner',
      'bindContext',
      'invalidated',
      'contextMismatch',
      'logout',
      'visibilityHidden',
      'pagehide',
      'resume',
    ]) {
      test(
          'stale request after $event starts no work until explicit revalidate',
          () async {
        final workers = <_FakeVaultWorkerClient>[];
        final controller = BrowserVaultController(
          workerFactory: () {
            final w = _FakeVaultWorkerClient();
            workers.add(w);
            return w;
          },
        );
        controller.bindContext(aliceCtx);

        final gate = Completer<void>();
        Future<void>? logoutDone;
        VaultOwnerContext expectedRevalidate = aliceCtx;
        switch (event) {
          case 'epoch':
            controller.onEpochChanged(aliceEpoch2);
            expectedRevalidate = aliceEpoch2;
          case 'owner':
            controller.onOwnerChanged(bobCtx);
            expectedRevalidate = bobCtx;
          case 'bindContext':
            controller.bindContext(aliceEpoch2);
            expectedRevalidate = aliceEpoch2;
          case 'invalidated':
            controller.onSessionInvalidated();
          case 'contextMismatch':
            controller.onContextMismatch();
          case 'logout':
            logoutDone = controller.logout(sendLogout: (_) => gate.future);
          case 'visibilityHidden':
            controller.onVisibilityHidden();
          case 'pagehide':
            controller.onPageHide();
          case 'resume':
            controller.onPageHide();
            controller.onPageShow(persisted: true);
        }

        final expectedContext = controller.context;
        expect(controller.requiresRevalidation, isTrue);
        final staleOld = await controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(),
          phrase: _phraseOne,
        );
        final staleExpected = await controller.unlock(
          context: expectedRevalidate,
          descriptor: _descriptor(owner: expectedRevalidate.owner),
          phrase: _phraseOne,
        );
        expect(workers, isEmpty, reason: 'stale request started a worker');
        expect(staleOld.failure, VaultFailure.sessionInvalidated);
        expect(staleExpected.failure, VaultFailure.sessionInvalidated);
        expect(controller.context, expectedContext);
        expect(controller.isUnlocked, isFalse);

        // bindContext must not silently bypass explicit revalidation.
        controller.bindContext(expectedRevalidate);
        expect(controller.requiresRevalidation, isTrue);
        final stillBlocked = await controller.unlock(
          context: expectedRevalidate,
          descriptor: _descriptor(owner: expectedRevalidate.owner),
          phrase: _phraseOne,
        );
        expect(workers, isEmpty);
        expect(stillBlocked.failure, VaultFailure.sessionInvalidated);

        gate.complete();
        await logoutDone;

        // Explicit revalidate clears the gate while staying strictly locked.
        controller.revalidate(expectedRevalidate);
        expect(controller.requiresRevalidation, isFalse);
        expect(controller.isUnlocked, isFalse);
        expect(controller.context, expectedRevalidate);
        expect(workers, isEmpty);

        final explicitUnlock = controller.unlock(
          context: expectedRevalidate,
          descriptor: _descriptor(owner: expectedRevalidate.owner),
          phrase: _phraseOne,
        );
        expect(workers, hasLength(1));
        workers.single.completeUnlock(workers.single.unlocks.single);
        expect((await explicitUnlock).unlocked, isTrue);
        controller.dispose();
      });
    }

    for (final event in const <String>[
      'owner',
      'epoch',
      'retry',
      'missing verifier',
      'after lock owner',
      'after lock epoch',
      'current',
    ]) {
      test(
          'after revalidation rejects stale context without rebinding ($event)',
          () async {
        final workers = <_FakeVaultWorkerClient>[];
        final controller = BrowserVaultController(
          workerFactory: () {
            final w = _FakeVaultWorkerClient();
            workers.add(w);
            return w;
          },
        );
        addTearDown(controller.dispose);

        controller.bindContext(aliceCtx);
        final isOwnerCase = event == 'owner' || event == 'after lock owner';
        final active = isOwnerCase ? bobCtx : aliceEpoch2;
        if (isOwnerCase) {
          controller.onOwnerChanged(active);
        } else {
          controller.onEpochChanged(active);
        }
        controller.revalidate(active);
        expect(controller.context, active);
        expect(controller.requiresRevalidation, isFalse);

        if (event == 'retry') {
          final failed = controller.unlock(
            context: active,
            descriptor: _descriptor(owner: active.owner),
            phrase: _phraseOne,
          );
          workers.single.failUnlock(
            workers.single.unlocks.single,
            VaultFailure.wrongPhrase,
          );
          expect((await failed).failure, VaultFailure.wrongPhrase);
          expect(controller.context, active);
        } else if (event == 'after lock owner' || event == 'after lock epoch') {
          final opened = controller.unlock(
            context: active,
            descriptor: _descriptor(owner: active.owner),
            phrase: _phraseOne,
          );
          workers.single.completeUnlock(workers.single.unlocks.single);
          expect((await opened).unlocked, isTrue);
          controller.lock();
          expect(controller.isUnlocked, isFalse);
          expect(controller.context, active);
        }

        final beforeWorkers = workers.length;
        final beforeGen = controller.generation;
        final reqContext = event == 'current' ? active : aliceCtx;
        final future = controller.unlock(
          context: reqContext,
          descriptor: event == 'missing verifier'
              ? const VaultDescriptor(owner: _ownerAlice, verifier: null)
              : _descriptor(owner: reqContext.owner),
          phrase: _phraseOne,
        );
        if (workers.length > beforeWorkers) {
          workers.last.completeUnlock(workers.last.unlocks.single);
        }
        final result = await future;
        if (event == 'current') {
          expect(result.unlocked, isTrue);
          expect(result.sessionRef, isNotNull);
          expect(workers.length - beforeWorkers, 1);
          expect(controller.context, active);
        } else {
          final expectedFailure = isOwnerCase
              ? VaultFailure.wrongOwner
              : VaultFailure.epochMismatch;
          expect(result.unlocked, isFalse);
          expect(result.failure, expectedFailure);
          expect(result.sessionRef, isNull);
          expect(workers.length - beforeWorkers, 0);
          expect(controller.context, active);
          expect(controller.generation, beforeGen);
          expect(controller.isUnlocked, isFalse);
        }
      });
    }
  });

  group('validation and wrong phrase handling', () {
    test('wrong phrase fails via worker and allows clean retry', () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      final bad = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseTwo,
      );
      workers.single.failUnlock(
        workers.single.unlocks.single,
        VaultFailure.wrongPhrase,
      );
      final badResult = await bad;
      expect(badResult.unlocked, isFalse);
      expect(badResult.failure, VaultFailure.wrongPhrase);
      expect(badResult.sessionRef, isNull);
      expect(controller.isUnlocked, isFalse);
      expect(workers.single.terminated, isTrue);

      final good = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      workers.last.completeUnlock(workers.last.unlocks.single);
      expect((await good).unlocked, isTrue);
    });

    test('invalid inputs leave vault locked with zero workers spawned',
        () async {
      var spawned = 0;
      final controller = BrowserVaultController(
        workerFactory: () {
          spawned++;
          return _FakeVaultWorkerClient();
        },
      );

      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(owner: _ownerBob),
          phrase: _phraseOne,
        ))
            .failure,
        VaultFailure.wrongOwner,
      );
      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: const VaultDescriptor(owner: _ownerAlice, verifier: null),
          phrase: _phraseOne,
        ))
            .failure,
        VaultFailure.unverifiable,
      );
      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: const VaultDescriptor(owner: _ownerAlice, verifier: ''),
          phrase: _phraseOne,
        ))
            .failure,
        VaultFailure.unverifiable,
      );
      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(verifier: 'not-base64!!!'),
          phrase: _phraseOne,
        ))
            .failure,
        VaultFailure.invalidFixture,
      );
      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(verifier: base64Encode(<int>[1, 2, 3])),
          phrase: _phraseOne,
        ))
            .failure,
        VaultFailure.invalidFixture,
      );
      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(),
          phrase: '   \t\n  ',
        ))
            .failure,
        VaultFailure.invalidPhrase,
      );
      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(
            kdf: const VaultKdfProfile(
              kdf: 'argon2id',
              memory: 65536,
              iterations: 3,
              parallelism: 1,
              encVersion: 2,
            ),
          ),
          phrase: _phraseOne,
        ))
            .failure,
        VaultFailure.unsupportedVersion,
      );
      for (final badKdf in const <VaultKdfProfile>[
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 32,
          iterations: 1,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 131072,
          iterations: 3,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'scrypt',
          memory: 65536,
          iterations: 3,
          parallelism: 1,
          encVersion: 1,
        ),
      ]) {
        expect(
          (await controller.unlock(
            context: aliceCtx,
            descriptor: _descriptor(kdf: badKdf),
            phrase: _phraseOne,
          ))
              .failure,
          VaultFailure.unsupportedKdf,
        );
      }

      expect(spawned, 0);
      expect(controller.isUnlocked, isFalse);
      expect(controller.status, VaultSessionStatus.locked);
    });
  });

  group('synchronous teardown, logout ordering, and lifecycle events', () {
    test(
        'lock, cancel, and dispose settle pending waiters once and ignore late replies',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      // lock() during unlock
      var completions = 0;
      final fLock = controller
          .unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      )
          .then((r) {
        completions++;
        return r;
      });
      final call1 = workers.last.unlocks.single;
      final gen1 = controller.generation;
      controller.lock();
      expect(controller.generation, greaterThan(gen1));
      expect(workers.last.terminated, isTrue);
      workers.last.completeUnlock(call1); // delayed reply
      expect((await fLock).failure, VaultFailure.cancelled);
      expect(completions, 1);
      expect(controller.isUnlocked, isFalse);

      // cancel() during unlock
      final fCancel = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      final call2 = workers.last.unlocks.single;
      final gen2 = controller.generation;
      controller.cancel();
      expect(controller.generation, greaterThan(gen2));
      expect(workers.last.terminated, isTrue);
      workers.last.completeUnlock(call2);
      expect((await fCancel).failure, VaultFailure.cancelled);
      expect(controller.isUnlocked, isFalse);

      // dispose() during pending sealNote
      final fUnlock = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      workers.last.completeUnlock(workers.last.unlocks.single);
      expect((await fUnlock).unlocked, isTrue);
      final sealWorker = workers.last;
      final fSeal = controller.sealNote(sampleNote);
      final sealCall = sealWorker.seals.single;
      controller.dispose();
      expect(controller.isDisposed, isTrue);
      expect(sealWorker.terminated, isTrue);
      sealWorker.emitReply(
        WorkerSealedReply(
          jobId: sealCall.jobId,
          generation: sealCall.generation,
          owner: sealCall.owner,
          epoch: sealCall.epoch,
          sessionRef: sealCall.sessionRef,
          encVersion: 1,
          payload: base64Encode(List<int>.filled(40, 1)),
        ),
      );
      await expectLater(
        fSeal,
        throwsA(
          isA<VaultException>().having(
            (e) => e.code,
            'code',
            VaultFailure.cancelled,
          ),
        ),
      );
      expect(
        (await controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(),
          phrase: _phraseOne,
        ))
            .failure,
        VaultFailure.disposed,
      );
      await expectLater(
        controller.sealNote(sampleNote),
        throwsA(
          isA<VaultException>().having(
            (e) => e.code,
            'code',
            VaultFailure.disposed,
          ),
        ),
      );
      // Idempotent dispose.
      controller.dispose();
    });

    test(
        'logout locks synchronously before sendLogout completes and stays locked on throw',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      final f = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      workers.single.completeUnlock(workers.single.unlocks.single);
      expect((await f).unlocked, isTrue);

      final logoutCompleter = Completer<void>();
      String? loggedOutOwner;
      var checkedWhilePending = false;
      final logoutFuture = controller.logout(
        sendLogout: (owner) {
          loggedOutOwner = owner;
          checkedWhilePending =
              !controller.isUnlocked && workers.single.terminated;
          return logoutCompleter.future;
        },
      );

      expect(loggedOutOwner, _ownerAlice);
      expect(checkedWhilePending, isTrue);
      expect(controller.isUnlocked, isFalse);
      expect(controller.sessionRef, isNull);
      expect(workers.single.terminated, isTrue);

      logoutCompleter.completeError(StateError('network boom'));
      await expectLater(logoutFuture, throwsStateError);
      expect(controller.isUnlocked, isFalse);
      expect(workers.single.terminated, isTrue);
    });

    test(
        'all invalidation and browser lifecycle hooks lock immediately and ignore late replies',
        () async {
      final triggers = <String, void Function(BrowserVaultController)>{
        'onSessionInvalidated': (c) => c.onSessionInvalidated(),
        'onOwnerChanged': (c) => c.onOwnerChanged(bobCtx),
        'onEpochChanged': (c) => c.onEpochChanged(aliceEpoch2),
        'onContextMismatch': (c) => c.onContextMismatch(),
        'bindContext change': (c) => c.bindContext(aliceEpoch2),
        'onVisibilityHidden': (c) => c.onVisibilityHidden(),
        'onPageHide': (c) => c.onPageHide(),
        'onPageShow(persisted: true)': (c) => c.onPageShow(persisted: true),
      };

      for (final entry in triggers.entries) {
        final workers = <_FakeVaultWorkerClient>[];
        final controller = BrowserVaultController(
          workerFactory: () {
            final w = _FakeVaultWorkerClient();
            workers.add(w);
            return w;
          },
        );
        final f = controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(),
          phrase: _phraseOne,
        );
        final call = workers.single.unlocks.single;
        final genBefore = controller.generation;
        entry.value(controller);

        expect(controller.isUnlocked, isFalse, reason: entry.key);
        expect(controller.status, VaultSessionStatus.locked, reason: entry.key);
        expect(
          controller.generation,
          greaterThan(genBefore),
          reason: entry.key,
        );
        expect(workers.single.terminated, isTrue, reason: entry.key);

        expect(controller.requiresRevalidation, isTrue, reason: entry.key);
        workers.single.completeUnlock(call);
        expect((await f).failure, VaultFailure.cancelled, reason: entry.key);
        expect(controller.isUnlocked, isFalse, reason: entry.key);
      }

      // Stub hooks attach/detach cleanly and idempotently on VM.
      final hooks = attachVaultLifecycleHooks(BrowserVaultController());
      hooks.detach();
      hooks.detach();
    });
  });

  group('worker lifecycle failures and stale reply isolation', () {
    test(
        'startup failure, crash, malformed reply, exit, and timeout allow fresh retry',
        () async {
      final scenarios = <(
        String,
        VaultFailure,
        Future<void> Function(_FakeVaultWorkerClient)
      )>[
        (
          'workerUnavailable',
          VaultFailure.workerUnavailable,
          (_) async {},
        ),
        (
          'workerFailed',
          VaultFailure.workerFailed,
          (w) async => w.emitError(VaultFailure.workerFailed),
        ),
        (
          'workerMalformedReply',
          VaultFailure.workerMalformedReply,
          (w) async => w.emitError(VaultFailure.workerMalformedReply),
        ),
        (
          'workerTerminated',
          VaultFailure.workerTerminated,
          (w) async => w.emitError(VaultFailure.workerTerminated),
        ),
      ];

      for (final (name, expected, fault) in scenarios) {
        final workers = <_FakeVaultWorkerClient>[];
        var attempt = 0;
        final controller = BrowserVaultController(
          workerFactory: () {
            attempt++;
            final w = _FakeVaultWorkerClient(
              startError:
                  attempt == 1 && expected == VaultFailure.workerUnavailable
                      ? const VaultException(VaultFailure.workerUnavailable)
                      : null,
            );
            workers.add(w);
            return w;
          },
        );

        final first = controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(),
          phrase: _phraseOne,
        );
        if (expected != VaultFailure.workerUnavailable) {
          await fault(workers.first);
        }
        final firstResult = await first;
        expect(firstResult.unlocked, isFalse, reason: name);
        expect(firstResult.failure, expected, reason: name);
        expect(controller.isUnlocked, isFalse, reason: name);
        expect(workers.first.terminated, isTrue, reason: name);

        final retry = controller.unlock(
          context: aliceCtx,
          descriptor: _descriptor(),
          phrase: _phraseOne,
        );
        workers.last.completeUnlock(workers.last.unlocks.single);
        expect((await retry).unlocked, isTrue, reason: '$name retry');
      }

      // Ready timeout + job timeout followed by fresh retry.
      var timeoutAttempt = 0;
      final timeoutWorkers = <_FakeVaultWorkerClient>[];
      final timeoutController = BrowserVaultController(
        readyTimeout: const Duration(milliseconds: 25),
        jobTimeout: const Duration(milliseconds: 25),
        workerFactory: () {
          timeoutAttempt++;
          final w = _FakeVaultWorkerClient(autoReady: timeoutAttempt != 1);
          timeoutWorkers.add(w);
          return w;
        },
      );

      final readyTimedOut = await timeoutController.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      expect(readyTimedOut.failure, VaultFailure.workerTimeout);
      expect(timeoutWorkers.first.terminated, isTrue);

      final jobTimedOut = await timeoutController.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      expect(jobTimedOut.failure, VaultFailure.workerTimeout);
      expect(timeoutWorkers[1].terminated, isTrue);

      final recovered = timeoutController.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      timeoutWorkers.last.completeUnlock(timeoutWorkers.last.unlocks.single);
      expect((await recovered).unlocked, isTrue);
    });

    test(
        'delayed reply from old session never unlocks new session or leaks old content',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      // Session 1 unlocked and then locked.
      final f1 = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      final w1 = workers.first;
      final u1 = w1.unlocks.single;
      w1.completeUnlock(u1);
      expect((await f1).unlocked, isTrue);
      final oldSealFuture = controller.sealNote(sampleNote);
      final oldSealCall = w1.seals.single;
      controller.lock();
      await expectLater(oldSealFuture, throwsA(isA<VaultException>()));

      // Session 2 unlocking: replay old worker replies AND mismatched replies.
      final f2 = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      final w2 = workers.last;
      final u2 = w2.unlocks.single;

      w1.completeUnlock(u1);
      w2.emitReply(
        WorkerUnlockedReply(
          jobId: u2.jobId,
          generation: u1.generation,
          owner: u2.owner,
          epoch: u2.epoch,
          sessionRef: u2.sessionRef,
        ),
      );
      w2.emitReply(
        WorkerUnlockedReply(
          jobId: u2.jobId,
          generation: u2.generation,
          owner: u2.owner,
          epoch: u2.epoch,
          sessionRef: u1.sessionRef,
        ),
      );
      expect(controller.status, VaultSessionStatus.unlocking);
      expect(controller.isUnlocked, isFalse);

      w2.completeUnlock(u2);
      expect((await f2).unlocked, isTrue);

      final newOpen = controller.openNote(
        encVersion: 1,
        payload: base64Encode(List<int>.filled(40, 3)),
      );
      final newOpenCall = w2.opens.single;
      // Inject stale opened content from session 1.
      w1.emitReply(
        WorkerOpenedReply(
          jobId: oldSealCall.jobId,
          generation: oldSealCall.generation,
          owner: oldSealCall.owner,
          epoch: oldSealCall.epoch,
          sessionRef: oldSealCall.sessionRef,
          content:
              VaultNoteContent(title: 'STALE', body: 'OLD', items: const []),
        ),
      );
      w2.emitReply(
        WorkerOpenedReply(
          jobId: newOpenCall.jobId,
          generation: oldSealCall.generation,
          owner: newOpenCall.owner,
          epoch: newOpenCall.epoch,
          sessionRef: newOpenCall.sessionRef,
          content:
              VaultNoteContent(title: 'STALE', body: 'OLD', items: const []),
        ),
      );

      final expectedContent = VaultNoteContent(
        title: 'FRESH',
        body: 'CURRENT',
        items: const <Map<String, Object?>>[],
      );
      w2.emitReply(
        WorkerOpenedReply(
          jobId: newOpenCall.jobId,
          generation: newOpenCall.generation,
          owner: newOpenCall.owner,
          epoch: newOpenCall.epoch,
          sessionRef: newOpenCall.sessionRef,
          content: expectedContent,
        ),
      );
      final opened = await newOpen;
      expect(opened.title, 'FRESH');
      expect(opened.body, 'CURRENT');
    });

    test(
        'openNote invalidPayload keeps unlocked session while fatal error locks',
        () async {
      final workers = <_FakeVaultWorkerClient>[];
      final controller = BrowserVaultController(
        workerFactory: () {
          final w = _FakeVaultWorkerClient();
          workers.add(w);
          return w;
        },
      );

      final f = controller.unlock(
        context: aliceCtx,
        descriptor: _descriptor(),
        phrase: _phraseOne,
      );
      workers.single.completeUnlock(workers.single.unlocks.single);
      expect((await f).unlocked, isTrue);

      final badOpen = controller.openNote(
        encVersion: 1,
        payload: base64Encode(List<int>.filled(40, 2)),
      );
      final c1 = workers.single.opens.last;
      workers.single.emitReply(
        WorkerFailedReply(
          jobId: c1.jobId,
          generation: c1.generation,
          owner: c1.owner,
          epoch: c1.epoch,
          sessionRef: c1.sessionRef,
          code: VaultFailure.invalidPayload,
        ),
      );
      await expectLater(
        badOpen,
        throwsA(
          isA<VaultException>().having(
            (e) => e.code,
            'code',
            VaultFailure.invalidPayload,
          ),
        ),
      );
      expect(controller.isUnlocked, isTrue);

      final fatalOpen = controller.openNote(
        encVersion: 1,
        payload: base64Encode(List<int>.filled(40, 5)),
      );
      final c2 = workers.single.opens.last;
      workers.single.emitReply(
        WorkerFailedReply(
          jobId: c2.jobId,
          generation: c2.generation,
          owner: c2.owner,
          epoch: c2.epoch,
          sessionRef: c2.sessionRef,
          code: VaultFailure.sessionInvalidated,
        ),
      );
      await expectLater(
        fatalOpen,
        throwsA(
          isA<VaultException>().having(
            (e) => e.code,
            'code',
            VaultFailure.sessionInvalidated,
          ),
        ),
      );
      expect(controller.isUnlocked, isFalse);
      expect(workers.single.terminated, isTrue);
    });
  });

  group('protocol strictness and toString sanitization', () {
    test('parseReply and worker URL validation reject malformed/unsafe inputs',
        () {
      expect(isValidSameOriginWorkerUrl('vault_worker.js'), isTrue);
      expect(isValidSameOriginWorkerUrl('/vault_worker.js'), isTrue);
      expect(isValidSameOriginWorkerUrl('assets/vault_worker.js'), isTrue);
      for (final badUrl in const <String>[
        '',
        'blob:https://example.com/123',
        'https://evil.example/worker.js',
        'data:text/javascript,alert(1)',
        '//evil.example/worker.js',
        '../vault_worker.js',
        'vault_worker.js?x=1',
        'vault_worker.js#hash',
        'vault_worker.wasm',
      ]) {
        expect(isValidSameOriginWorkerUrl(badUrl), isFalse, reason: badUrl);
      }

      for (final badReply in <Object?>[
        null,
        'ready',
        <String, Object?>{'type': 'unknown'},
        <String, Object?>{'type': 'ready', 'protocol': 2},
        <String, Object?>{'type': 'ready', 'protocol': 1, 'extra': true},
        <String, Object?>{
          'type': 'failed',
          'jobId': 'job_1',
          'generation': 1,
          'owner': _ownerAlice,
          'epoch': 1,
          'sessionRef': 'abc',
          'code': 'not_a_real_failure_code',
        },
        <String, Object?>{
          'type': 'sealed',
          'jobId': 'job_1',
          'generation': 1,
          'owner': _ownerAlice,
          'epoch': 1,
          'sessionRef': 'abc',
          'encVersion': 2,
          'payload': 'AAAA',
        },
        <String, Object?>{
          'type': 'sealed',
          'jobId': 'job_1',
          'generation': 1,
          'owner': _ownerAlice,
          'epoch': 1,
          'sessionRef': 'abc',
          'encVersion': 1,
          'payload': 'A' * (VaultKdfProfile.maxPayloadLength + 1),
        },
        <String, Object?>{
          'type': 'opened',
          'jobId': 'job_1',
          'generation': 1,
          'owner': _ownerAlice,
          'epoch': 1,
          'sessionRef': 'abc',
          'content': <String, Object?>{'title': 'x', 'body': 42, 'items': []},
        },
      ]) {
        expect(
          () => VaultWorkerProtocol.parseReply(badReply),
          throwsA(
            isA<VaultException>().having(
              (e) => e.code,
              'code',
              VaultFailure.workerMalformedReply,
            ),
          ),
        );
      }
    });

    test(
        'toString outputs never leak phrases, verifiers, content, payloads, or owners',
        () {
      final verifier = _validVerifier(seed: 42);
      final payload = base64Encode(List<int>.filled(48, 9));
      final sensitiveTerms = <String>[
        'alpha',
        'bravo',
        'charlie',
        verifier,
        'Sensitive Title XYZ',
        'Top secret body content 123',
        'buy milk secret',
        payload,
        _ownerAlice,
      ];

      final objects = <Object>[
        UnlockWorkerCommand(
          jobId: 'job_1',
          generation: 1,
          owner: _ownerAlice,
          epoch: 1,
          sessionRef: 'deadbeef',
          verifier: verifier,
          kdf: const VaultKdfProfile.production(),
          phraseBytes: encodeVaultPhraseBytes(_phraseOne),
        ),
        SealWorkerCommand(
          jobId: 'job_2',
          generation: 1,
          owner: _ownerAlice,
          epoch: 1,
          sessionRef: 'deadbeef',
          content: sampleNote,
        ),
        OpenWorkerCommand(
          jobId: 'job_3',
          generation: 1,
          owner: _ownerAlice,
          epoch: 1,
          sessionRef: 'deadbeef',
          encVersion: 1,
          payload: payload,
        ),
        const LockWorkerCommand(generation: 2),
        const WorkerReadyReply(),
        const WorkerUnlockedReply(
          jobId: 'job_1',
          generation: 1,
          owner: _ownerAlice,
          epoch: 1,
          sessionRef: 'deadbeef',
        ),
        WorkerSealedReply(
          jobId: 'job_2',
          generation: 1,
          owner: _ownerAlice,
          epoch: 1,
          sessionRef: 'deadbeef',
          encVersion: 1,
          payload: payload,
        ),
        WorkerOpenedReply(
          jobId: 'job_3',
          generation: 1,
          owner: _ownerAlice,
          epoch: 1,
          sessionRef: 'deadbeef',
          content: sampleNote,
        ),
        const WorkerFailedReply(
          jobId: 'job_4',
          generation: 1,
          owner: _ownerAlice,
          epoch: 1,
          sessionRef: 'deadbeef',
          code: VaultFailure.wrongPhrase,
        ),
        const VaultUnlockResult.unlocked(sessionRef: 'deadbeef'),
        const VaultUnlockResult.failed(VaultFailure.wrongPhrase),
        const VaultException(VaultFailure.workerFailed),
        aliceCtx,
      ];

      for (final obj in objects) {
        final text = obj.toString();
        for (final term in sensitiveTerms) {
          expect(text, isNot(contains(term)),
              reason: '${obj.runtimeType} leaked $term');
        }
      }
    });
  });
}

