import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

import 'seed_phrase.dart';
import 'vault_crypto.dart';
import 'vault_worker_client.dart';
import 'vault_worker_protocol.dart';

/// Session state of the browser vault controller.
enum VaultSessionStatus { locked, unlocking, unlocked }

/// Pure-Dart owner/epoch consistency token usable in both VM tests and web.
///
/// Mirrors `BrowserOwnerContext` without pulling `dart:js_interop` into the
/// VM library graph. `toString()` omits the owner identifier.
final class VaultOwnerContext {
  const VaultOwnerContext({required this.owner, required this.epoch});

  final String owner;
  final int epoch;

  static const int maxEpoch = kMaxVaultSafeInt;

  bool get isValid => isValidVaultOwner(owner) && isValidVaultEpoch(epoch);

  bool matches(VaultOwnerContext other) =>
      owner == other.owner && epoch == other.epoch;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VaultOwnerContext &&
          other.owner == owner &&
          other.epoch == epoch;

  @override
  int get hashCode => Object.hash(owner, epoch);

  @override
  String toString() => 'VaultOwnerContext(epoch: $epoch)';
}

/// Sanitized result of a vault unlock request.
///
/// Never exposes key material, phrases, verifiers, or owner identifiers.
final class VaultUnlockResult {
  const VaultUnlockResult.unlocked({
    required String this.sessionRef,
    this.deduplicated = false,
  })  : unlocked = true,
        failure = null;

  const VaultUnlockResult.failed(
    VaultFailure this.failure, {
    this.deduplicated = false,
  })  : unlocked = false,
        sessionRef = null;

  final bool unlocked;
  final VaultFailure? failure;
  final String? sessionRef;
  final bool deduplicated;

  @override
  String toString() =>
      'VaultUnlockResult(unlocked: $unlocked, failure: ${failure?.name}, deduplicated: $deduplicated)';
}

/// Coordinates dedicated vault worker lifetime, generation fencing, bounded
/// concurrency (`maxConcurrentJobs == 1`), and fail-closed lifecycle teardown.
///
/// Vault key bytes never enter this class or the browser main thread.
final class BrowserVaultController {
  BrowserVaultController({
    VaultWorkerClient Function()? workerFactory,
    this.jobTimeout = const Duration(seconds: 60),
    this.readyTimeout = const Duration(seconds: 10),
  }) : _workerFactory = workerFactory ?? createBrowserVaultWorker;

  /// Hard concurrency cap for unlock and crypto jobs.
  static const int maxConcurrentJobs = 1;

  static const DartSha256 _sha256 = DartSha256();
  static final Random _secureRandom = Random.secure();

  final VaultWorkerClient Function() _workerFactory;
  final Duration jobTimeout;
  final Duration readyTimeout;

  VaultWorkerClient? _worker;
  VaultSessionStatus _status = VaultSessionStatus.locked;
  VaultOwnerContext? _context;
  String? _sessionRef;
  VaultFailure? _lastFailure;
  int _generation = 0;
  int _jobSequence = 0;
  int _peakActiveJobs = 0;
  bool _disposed = false;
  bool _requiresRevalidation = false;

  _PendingUnlock? _activeUnlock;
  _PendingCryptoBase? _activeCrypto;

  VaultSessionStatus get status => _status;
  bool get isUnlocked =>
      _status == VaultSessionStatus.unlocked && _sessionRef != null;
  String? get sessionRef => isUnlocked ? _sessionRef : null;
  VaultOwnerContext? get context => _context;
  int get generation => _generation;
  int get activeJobCount =>
      (_activeUnlock != null ? 1 : 0) + (_activeCrypto != null ? 1 : 0);
  int get peakActiveJobs => _peakActiveJobs;
  VaultFailure? get lastFailure => _lastFailure;
  bool get isDisposed => _disposed;
  bool get requiresRevalidation => _requiresRevalidation;

  /// Binds the active owner/epoch context. Changing context synchronously locks
  /// the vault, bumps [generation], cancels pending waiters, terminates any
  /// active worker, and requires explicit [revalidate] before new work.
  void bindContext(VaultOwnerContext context) {
    if (_disposed) return;
    if (!context.isValid) {
      _lockInternal(
        recordFailure: VaultFailure.invalidFixture,
        clearContext: true,
        requireRevalidation: true,
      );
      return;
    }
    if (_context == null) {
      _context = context;
      return;
    }
    if (!_context!.matches(context)) {
      _lockInternal(
        recordFailure: VaultFailure.cancelled,
        nextContext: context,
        requireRevalidation: true,
      );
    }
  }

  /// Explicitly records that the caller revalidated the current session and
  /// [context] after an invalidation or lifecycle event.
  ///
  /// Keeps the vault strictly locked until an explicit [unlock] call.
  void revalidate(VaultOwnerContext context) {
    if (_disposed) return;
    if (!context.isValid) {
      _lockInternal(
        recordFailure: VaultFailure.invalidFixture,
        clearContext: true,
        requireRevalidation: true,
      );
      return;
    }
    final mustLock = _status != VaultSessionStatus.locked ||
        _worker != null ||
        _activeUnlock != null ||
        _activeCrypto != null ||
        (_context != null && !_context!.matches(context));
    if (mustLock) {
      _lockInternal(
        recordFailure: null,
        nextContext: context,
        requireRevalidation: false,
      );
      return;
    }
    _context = context;
    _requiresRevalidation = false;
    _lastFailure = null;
  }

  /// Unlocks the vault inside a fresh dedicated worker.
  ///
  /// Equivalent overlapping requests (same owner, epoch, generation, verifier,
  /// KDF profile, and normalized phrase) join the single active job with
  /// `deduplicated: true`. Any other overlapping request receives
  /// [VaultFailure.busy] without spawning a second worker.
  Future<VaultUnlockResult> unlock({
    required VaultOwnerContext context,
    required VaultDescriptor descriptor,
    required String phrase,
  }) async {
    if (_disposed) {
      return const VaultUnlockResult.failed(VaultFailure.disposed);
    }
    if (!context.isValid) {
      return _recordFailure(VaultFailure.invalidFixture);
    }
    if (_requiresRevalidation) {
      return _recordFailure(VaultFailure.sessionInvalidated);
    }
    if (descriptor.owner != context.owner) {
      return _recordFailure(VaultFailure.wrongOwner);
    }
    if (_context != null) {
      if (_context!.owner != context.owner) {
        if (_status != VaultSessionStatus.locked) {
          return _recordFailure(VaultFailure.wrongOwner);
        }
        _bumpGeneration();
        _context = context;
      } else if (_context!.epoch != context.epoch) {
        if (_status != VaultSessionStatus.locked) {
          return _recordFailure(VaultFailure.epochMismatch);
        }
        _bumpGeneration();
        _context = context;
      }
    } else {
      _context = context;
    }

    final verifier = descriptor.verifier;
    if (verifier == null || verifier.isEmpty) {
      return _recordFailure(VaultFailure.unverifiable);
    }
    try {
      descriptor.validate();
    } on VaultException catch (error) {
      return _recordFailure(error.code);
    } catch (_) {
      return _recordFailure(VaultFailure.invalidFixture);
    }

    final String canonicalPhrase;
    try {
      canonicalPhrase = SeedPhrase.normalize(phrase);
    } on VaultException catch (error) {
      return _recordFailure(error.code);
    } catch (_) {
      return _recordFailure(VaultFailure.invalidPhrase);
    }
    if (canonicalPhrase.isEmpty) {
      return _recordFailure(VaultFailure.invalidPhrase);
    }

    final existingUnlock = _activeUnlock;
    final nextGeneration = _generation + 1;
    if (existingUnlock == null && _generation >= kMaxVaultSafeInt) {
      return _recordFailure(VaultFailure.epochMismatch);
    }
    final fingerprintGeneration =
        existingUnlock != null ? _generation : nextGeneration;
    final fingerprint = _computeFingerprint(
      context: context,
      generation: fingerprintGeneration,
      verifier: verifier,
      kdf: descriptor.kdf,
      canonicalPhrase: canonicalPhrase,
    );

    if (existingUnlock != null) {
      final isEquivalent = existingUnlock.context.matches(context) &&
          existingUnlock.generation == _generation &&
          _constantTimeEquals(existingUnlock.fingerprint, fingerprint);
      zeroVaultBytes(fingerprint);
      if (isEquivalent) {
        final duplicate = Completer<VaultUnlockResult>();
        existingUnlock.duplicateCompleters.add(duplicate);
        return duplicate.future;
      }
      return const VaultUnlockResult.failed(VaultFailure.busy);
    }

    if (_activeCrypto != null || _status == VaultSessionStatus.unlocked) {
      zeroVaultBytes(fingerprint);
      return const VaultUnlockResult.failed(VaultFailure.busy);
    }

    final Uint8List phraseBytes;
    try {
      phraseBytes = encodeVaultPhraseBytes(canonicalPhrase);
    } on VaultException catch (error) {
      zeroVaultBytes(fingerprint);
      return _recordFailure(error.code);
    }

    _bumpGeneration();
    final jobGeneration = _generation;
    final jobId = 'job_${++_jobSequence}';
    final opaqueSessionRef = _generateSessionRef();

    final pending = _PendingUnlock(
      jobId: jobId,
      generation: jobGeneration,
      context: context,
      sessionRef: opaqueSessionRef,
      verifier: verifier,
      kdf: descriptor.kdf,
      fingerprint: fingerprint,
      phraseBytes: phraseBytes,
    );

    // Tear down any stray worker handle before spawning a new one.
    _terminateWorkerOnly(sendLock: false);

    _activeUnlock = pending;
    _status = VaultSessionStatus.unlocking;
    _sessionRef = null;
    _lastFailure = null;
    _recordPeakActiveJobs();

    final VaultWorkerClient worker;
    try {
      worker = _workerFactory();
    } on VaultException catch (error) {
      _failAndReset(error.code);
      return pending.primaryCompleter.future;
    } catch (_) {
      _failAndReset(VaultFailure.workerUnavailable);
      return pending.primaryCompleter.future;
    }

    _worker = worker;
    worker.attach(
      onReply: (reply) => _handleWorkerReply(worker, reply),
      onError: (failure) => _handleWorkerError(worker, failure),
    );
    pending.timer = Timer(readyTimeout, () {
      if (identical(_activeUnlock, pending) && identical(_worker, worker)) {
        _failAndReset(VaultFailure.workerTimeout);
      }
    });

    try {
      worker.start();
    } on VaultException catch (error) {
      _failAndReset(error.code);
    } catch (_) {
      _failAndReset(VaultFailure.workerUnavailable);
    }

    return pending.primaryCompleter.future;
  }

  /// Seals note content inside the unlocked worker without exposing the key.
  Future<String> sealNote(VaultNoteContent content) {
    if (_disposed) {
      return Future<String>.error(const VaultException(VaultFailure.disposed));
    }
    final worker = _worker;
    final ctx = _context;
    final ref = _sessionRef;
    if (_status != VaultSessionStatus.unlocked ||
        worker == null ||
        ctx == null ||
        ref == null) {
      return Future<String>.error(const VaultException(VaultFailure.locked));
    }
    if (_activeUnlock != null || _activeCrypto != null) {
      return Future<String>.error(const VaultException(VaultFailure.busy));
    }

    final VaultNoteContent canonical;
    try {
      canonical = VaultNoteContent.fromJson(content.toJson());
    } on VaultException catch (error) {
      return Future<String>.error(error);
    } catch (_) {
      return Future<String>.error(
        const VaultException(VaultFailure.invalidPayload),
      );
    }

    final jobId = 'job_${++_jobSequence}';
    final pending = _PendingCrypto<String>(
      jobId: jobId,
      generation: _generation,
      context: ctx,
      sessionRef: ref,
    );
    _activeCrypto = pending;
    _recordPeakActiveJobs();
    pending.timer = Timer(jobTimeout, () {
      if (identical(_activeCrypto, pending) && identical(_worker, worker)) {
        _failAndReset(VaultFailure.workerTimeout);
      }
    });

    try {
      worker.sendSeal(
        jobId: jobId,
        generation: _generation,
        owner: ctx.owner,
        epoch: ctx.epoch,
        sessionRef: ref,
        content: canonical,
      );
    } on VaultException catch (error) {
      _failAndReset(error.code);
    } catch (_) {
      _failAndReset(VaultFailure.workerFailed);
    }
    return pending.completer.future;
  }

  /// Opens a sealed note payload inside the unlocked worker.
  Future<VaultNoteContent> openNote({
    required int encVersion,
    required String payload,
  }) {
    if (_disposed) {
      return Future<VaultNoteContent>.error(
        const VaultException(VaultFailure.disposed),
      );
    }
    final worker = _worker;
    final ctx = _context;
    final ref = _sessionRef;
    if (_status != VaultSessionStatus.unlocked ||
        worker == null ||
        ctx == null ||
        ref == null) {
      return Future<VaultNoteContent>.error(
        const VaultException(VaultFailure.locked),
      );
    }
    if (_activeUnlock != null || _activeCrypto != null) {
      return Future<VaultNoteContent>.error(
        const VaultException(VaultFailure.busy),
      );
    }
    if (encVersion != VaultKdfProfile.supportedEncVersion) {
      return Future<VaultNoteContent>.error(
        const VaultException(VaultFailure.unsupportedVersion),
      );
    }
    if (payload.isEmpty || payload.length > VaultKdfProfile.maxPayloadLength) {
      return Future<VaultNoteContent>.error(
        const VaultException(VaultFailure.invalidPayload),
      );
    }

    final jobId = 'job_${++_jobSequence}';
    final pending = _PendingCrypto<VaultNoteContent>(
      jobId: jobId,
      generation: _generation,
      context: ctx,
      sessionRef: ref,
    );
    _activeCrypto = pending;
    _recordPeakActiveJobs();
    pending.timer = Timer(jobTimeout, () {
      if (identical(_activeCrypto, pending) && identical(_worker, worker)) {
        _failAndReset(VaultFailure.workerTimeout);
      }
    });

    try {
      worker.sendOpen(
        jobId: jobId,
        generation: _generation,
        owner: ctx.owner,
        epoch: ctx.epoch,
        sessionRef: ref,
        encVersion: encVersion,
        payload: payload,
      );
    } on VaultException catch (error) {
      _failAndReset(error.code);
    } catch (_) {
      _failAndReset(VaultFailure.workerFailed);
    }
    return pending.completer.future;
  }

  /// Synchronously locks the vault, bumps [generation], fails pending waiters
  /// once with [VaultFailure.cancelled], and terminates the worker.
  void lock() {
    _lockInternal(recordFailure: null);
  }

  /// Synchronously cancels any active job and returns the vault to locked.
  void cancel() {
    _lockInternal(recordFailure: VaultFailure.cancelled);
  }

  /// Permanently disposes the controller after locking and terminating any
  /// active worker. Safe to call multiple times.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _lockInternal(recordFailure: VaultFailure.disposed, clearContext: true);
  }

  /// Synchronously locks, clears session context, requires explicit
  /// [revalidate], and terminates the worker BEFORE invoking [sendLogout].
  ///
  /// Even if [sendLogout] hangs, rejects, or throws, the vault is already
  /// locked and the worker terminated.
  Future<void> logout({
    required Future<void> Function(String owner) sendLogout,
  }) async {
    final owner = _context?.owner;
    _lockInternal(
      recordFailure: VaultFailure.sessionInvalidated,
      clearContext: true,
      requireRevalidation: true,
    );
    if (owner != null) {
      await sendLogout(owner);
    }
  }

  void onOwnerChanged(VaultOwnerContext? next) {
    _lockInternal(
      recordFailure: VaultFailure.wrongOwner,
      nextContext: next,
      clearContext: next == null,
      requireRevalidation: true,
    );
  }

  void onEpochChanged(VaultOwnerContext? next) {
    _lockInternal(
      recordFailure: VaultFailure.epochMismatch,
      nextContext: next,
      clearContext: next == null,
      requireRevalidation: true,
    );
  }

  void onSessionInvalidated() {
    _lockInternal(
      recordFailure: VaultFailure.sessionInvalidated,
      clearContext: true,
      requireRevalidation: true,
    );
  }

  void onContextMismatch() {
    _lockInternal(
      recordFailure: VaultFailure.sessionInvalidated,
      clearContext: true,
      requireRevalidation: true,
    );
  }

  void onVisibilityHidden() {
    _lockInternal(
      recordFailure: VaultFailure.cancelled,
      requireRevalidation: true,
    );
  }

  void onPageHide() {
    _lockInternal(
      recordFailure: VaultFailure.cancelled,
      requireRevalidation: true,
    );
  }

  void onPageShow({required bool persisted}) {
    if (persisted || _status != VaultSessionStatus.locked || _worker != null) {
      _lockInternal(
        recordFailure: VaultFailure.cancelled,
        requireRevalidation: true,
      );
    }
  }

  void _handleWorkerReply(VaultWorkerClient source, VaultWorkerReply reply) {
    if (_disposed || !identical(source, _worker)) return;
    switch (reply) {
      case WorkerReadyReply():
        if (reply.protocol != kVaultWorkerProtocolVersion) {
          _failAndReset(VaultFailure.workerMalformedReply);
          return;
        }
        final pending = _activeUnlock;
        if (pending == null ||
            pending.generation != _generation ||
            pending.readyReceived) {
          _failAndReset(VaultFailure.workerMalformedReply);
          return;
        }
        pending.readyReceived = true;
        pending.timer?.cancel();
        pending.timer = Timer(jobTimeout, () {
          if (identical(_activeUnlock, pending) && identical(_worker, source)) {
            _failAndReset(VaultFailure.workerTimeout);
          }
        });
        final phraseBytes = pending.takePhraseBytes();
        if (phraseBytes == null) {
          _failAndReset(VaultFailure.invalidPhrase);
          return;
        }
        try {
          source.sendUnlock(
            jobId: pending.jobId,
            generation: pending.generation,
            owner: pending.context.owner,
            epoch: pending.context.epoch,
            sessionRef: pending.sessionRef,
            verifier: pending.verifier,
            kdf: pending.kdf,
            phraseBytes: phraseBytes,
          );
        } on VaultException catch (error) {
          zeroVaultBytes(phraseBytes);
          _failAndReset(error.code);
        } catch (_) {
          zeroVaultBytes(phraseBytes);
          _failAndReset(VaultFailure.workerFailed);
        }

      case WorkerUnlockedReply():
        final pending = _activeUnlock;
        if (pending == null ||
            !_matchesUnlock(
              pending,
              jobId: reply.jobId,
              generation: reply.generation,
              owner: reply.owner,
              epoch: reply.epoch,
              sessionRef: reply.sessionRef,
            )) {
          return;
        }
        if (!pending.readyReceived) {
          _failAndReset(VaultFailure.workerMalformedReply);
          return;
        }
        _activeUnlock = null;
        _status = VaultSessionStatus.unlocked;
        _sessionRef = pending.sessionRef;
        _lastFailure = null;
        pending.settle(
          VaultUnlockResult.unlocked(sessionRef: pending.sessionRef),
        );

      case WorkerSealedReply():
        final pending = _activeCrypto;
        if (pending is! _PendingCrypto<String> ||
            !_matchesCrypto(
              pending,
              jobId: reply.jobId,
              generation: reply.generation,
              owner: reply.owner,
              epoch: reply.epoch,
              sessionRef: reply.sessionRef,
            )) {
          return;
        }
        _activeCrypto = null;
        pending.complete(reply.payload);

      case WorkerOpenedReply():
        final pending = _activeCrypto;
        if (pending is! _PendingCrypto<VaultNoteContent> ||
            !_matchesCrypto(
              pending,
              jobId: reply.jobId,
              generation: reply.generation,
              owner: reply.owner,
              epoch: reply.epoch,
              sessionRef: reply.sessionRef,
            )) {
          return;
        }
        _activeCrypto = null;
        pending.complete(reply.content);

      case WorkerFailedReply():
        final unlock = _activeUnlock;
        if (unlock != null &&
            _matchesUnlock(
              unlock,
              jobId: reply.jobId,
              generation: reply.generation,
              owner: reply.owner,
              epoch: reply.epoch,
              sessionRef: reply.sessionRef,
            )) {
          _failAndReset(reply.code);
          return;
        }
        final crypto = _activeCrypto;
        if (crypto != null &&
            _matchesCrypto(
              crypto,
              jobId: reply.jobId,
              generation: reply.generation,
              owner: reply.owner,
              epoch: reply.epoch,
              sessionRef: reply.sessionRef,
            )) {
          if (reply.code == VaultFailure.invalidPayload ||
              reply.code == VaultFailure.unsupportedVersion) {
            _activeCrypto = null;
            _lastFailure = reply.code;
            crypto.fail(VaultException(reply.code));
          } else {
            _failAndReset(reply.code);
          }
        }
    }
  }

  void _handleWorkerError(VaultWorkerClient source, VaultFailure failure) {
    if (_disposed || !identical(source, _worker)) return;
    _failAndReset(failure);
  }

  void _failAndReset(VaultFailure failure) {
    _bumpGeneration();
    final pendingUnlock = _activeUnlock;
    final pendingCrypto = _activeCrypto;
    _activeUnlock = null;
    _activeCrypto = null;
    _status = VaultSessionStatus.locked;
    _sessionRef = null;
    _lastFailure = failure;
    _terminateWorkerOnly(sendLock: false);
    pendingUnlock?.settle(VaultUnlockResult.failed(failure));
    pendingCrypto?.fail(VaultException(failure));
  }

  void _lockInternal({
    required VaultFailure? recordFailure,
    VaultOwnerContext? nextContext,
    bool clearContext = false,
    bool? requireRevalidation,
  }) {
    _bumpGeneration();
    final pendingUnlock = _activeUnlock;
    final pendingCrypto = _activeCrypto;
    _activeUnlock = null;
    _activeCrypto = null;
    _status = VaultSessionStatus.locked;
    _sessionRef = null;
    if (clearContext) {
      _context = null;
    } else if (nextContext != null) {
      _context = nextContext;
    }
    if (requireRevalidation != null) {
      _requiresRevalidation = requireRevalidation;
    }
    _lastFailure = recordFailure;
    _terminateWorkerOnly(sendLock: true);
    pendingUnlock?.settle(
      const VaultUnlockResult.failed(VaultFailure.cancelled),
    );
    pendingCrypto?.fail(const VaultException(VaultFailure.cancelled));
  }

  void _terminateWorkerOnly({required bool sendLock}) {
    final worker = _worker;
    _worker = null;
    if (worker == null) return;
    if (sendLock) {
      try {
        worker.sendLock(_generation);
      } catch (_) {}
    }
    try {
      worker.terminate();
    } catch (_) {}
  }

  void _bumpGeneration() {
    if (_generation < kMaxVaultSafeInt) {
      _generation++;
    }
  }

  void _recordPeakActiveJobs() {
    final count = activeJobCount;
    if (count > _peakActiveJobs) {
      _peakActiveJobs = count;
    }
  }

  VaultUnlockResult _recordFailure(VaultFailure failure) {
    _lastFailure = failure;
    return VaultUnlockResult.failed(failure);
  }

  bool _matchesUnlock(
    _PendingUnlock pending, {
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
  }) =>
      pending.jobId == jobId &&
      pending.generation == generation &&
      pending.generation == _generation &&
      pending.context.owner == owner &&
      pending.context.epoch == epoch &&
      pending.sessionRef == sessionRef;

  bool _matchesCrypto(
    _PendingCryptoBase pending, {
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
  }) =>
      pending.jobId == jobId &&
      pending.generation == generation &&
      pending.generation == _generation &&
      pending.context.owner == owner &&
      pending.context.epoch == epoch &&
      pending.sessionRef == sessionRef;

  static Uint8List _computeFingerprint({
    required VaultOwnerContext context,
    required int generation,
    required String verifier,
    required VaultKdfProfile kdf,
    required String canonicalPhrase,
  }) {
    // Copy into the builder so best-effort zeroing of `phraseField` never
    // mutates the bytes hashed by SHA-256.
    final builder = BytesBuilder(copy: true);
    void writeField(List<int> bytes) {
      final len = bytes.length;
      builder.addByte((len >> 24) & 0xff);
      builder.addByte((len >> 16) & 0xff);
      builder.addByte((len >> 8) & 0xff);
      builder.addByte(len & 0xff);
      builder.add(bytes);
    }

    writeField(utf8.encode(context.owner));
    writeField(utf8.encode(context.epoch.toString()));
    writeField(utf8.encode(generation.toString()));
    writeField(utf8.encode(verifier));
    writeField(utf8.encode(kdf.kdf));
    writeField(utf8.encode(kdf.encVersion.toString()));
    writeField(utf8.encode(kdf.memory.toString()));
    writeField(utf8.encode(kdf.iterations.toString()));
    writeField(utf8.encode(kdf.parallelism.toString()));
    final phraseField = Uint8List.fromList(utf8.encode(canonicalPhrase));
    Uint8List? input;
    try {
      writeField(phraseField);
      input = builder.takeBytes();
      return Uint8List.fromList(_sha256.hashSync(input).bytes);
    } finally {
      zeroVaultBytes(phraseField);
      if (input != null) {
        zeroVaultBytes(input);
      }
    }
  }

  static bool _constantTimeEquals(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  static String _generateSessionRef() {
    final out = StringBuffer();
    for (var i = 0; i < 16; i++) {
      out.write(_secureRandom.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return out.toString();
  }
}

final class _PendingUnlock {
  _PendingUnlock({
    required this.jobId,
    required this.generation,
    required this.context,
    required this.sessionRef,
    required this.verifier,
    required this.kdf,
    required this.fingerprint,
    required Uint8List phraseBytes,
  }) : _phraseBytes = phraseBytes;

  final String jobId;
  final int generation;
  final VaultOwnerContext context;
  final String sessionRef;
  final String verifier;
  final VaultKdfProfile kdf;
  final Uint8List fingerprint;
  final Completer<VaultUnlockResult> primaryCompleter =
      Completer<VaultUnlockResult>();
  final List<Completer<VaultUnlockResult>> duplicateCompleters = [];

  Uint8List? _phraseBytes;
  Timer? timer;
  bool readyReceived = false;
  bool _settled = false;

  Uint8List? takePhraseBytes() {
    final bytes = _phraseBytes;
    _phraseBytes = null;
    return bytes;
  }

  void settle(VaultUnlockResult result) {
    if (_settled) return;
    _settled = true;
    timer?.cancel();
    timer = null;
    final remainingPhrase = _phraseBytes;
    _phraseBytes = null;
    if (remainingPhrase != null) {
      zeroVaultBytes(remainingPhrase);
    }
    zeroVaultBytes(fingerprint);

    if (!primaryCompleter.isCompleted) {
      primaryCompleter.complete(result);
    }
    final duplicateResult = result.unlocked
        ? VaultUnlockResult.unlocked(
            sessionRef: result.sessionRef!,
            deduplicated: true,
          )
        : VaultUnlockResult.failed(
            result.failure ?? VaultFailure.workerFailed,
            deduplicated: true,
          );
    for (final completer in duplicateCompleters) {
      if (!completer.isCompleted) {
        completer.complete(duplicateResult);
      }
    }
    duplicateCompleters.clear();
  }
}

sealed class _PendingCryptoBase {
  _PendingCryptoBase({
    required this.jobId,
    required this.generation,
    required this.context,
    required this.sessionRef,
  });

  final String jobId;
  final int generation;
  final VaultOwnerContext context;
  final String sessionRef;
  Timer? timer;

  void fail(VaultException error);
}

final class _PendingCrypto<T> extends _PendingCryptoBase {
  _PendingCrypto({
    required super.jobId,
    required super.generation,
    required super.context,
    required super.sessionRef,
  });

  final Completer<T> completer = Completer<T>();
  bool _settled = false;

  void complete(T value) {
    if (_settled) return;
    _settled = true;
    timer?.cancel();
    timer = null;
    if (!completer.isCompleted) {
      completer.complete(value);
    }
  }

  @override
  void fail(VaultException error) {
    if (_settled) return;
    _settled = true;
    timer?.cancel();
    timer = null;
    if (!completer.isCompleted) {
      completer.completeError(error);
    }
  }
}
