/// Dedicated classic same-origin browser worker entry point for Atomic Notes
/// vault cryptography.
///
/// Build with:
/// `python3 tool/build_vault_worker.py --output-dir build/vault_worker`
///
/// Security invariants:
/// - Vault keys live strictly inside worker memory; never serialized/returned.
/// - No test KDF overrides are accepted; only production Argon2id parameters.
/// - No console logging; errors return sanitized [VaultFailure] enum names.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/security/seed_phrase.dart';
import 'package:atomic_notes_webapp/security/vault_crypto.dart';
import 'package:atomic_notes_webapp/security/vault_worker_protocol.dart';
import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

extension type _WorkerCrypto(JSObject _) implements JSObject {
  external void getRandomValues(JSUint8Array buffer);
}

extension type _WorkerGlobalScope(JSObject _) implements JSObject {
  external _WorkerCrypto get crypto;
  external void postMessage(JSAny? message);
  external set onmessage(JSFunction? callback);
  external set onerror(JSFunction? callback);
  external set onmessageerror(JSFunction? callback);
}

extension type _MessageEvent(JSObject _) implements JSObject {
  external JSAny? get data;
}

@JS('self')
external _WorkerGlobalScope get _self;

@JS('Object.keys')
external JSArray<JSString> _objectKeys(JSObject object);

@JS('Object.getPrototypeOf')
external JSObject? _getPrototypeOf(JSObject object);

@JS('Object.prototype')
external JSObject get _objectPrototype;

void main() {
  // cryptography 2.9.0's BrowserCryptography reads `window.isSecureContext`,
  // which does not exist in a classic DedicatedWorkerGlobalScope. Setting
  // DartCryptography here (before any VaultCrypto static initializer runs)
  // keeps SHA-256, Argon2id, and AES-256-GCM inside the pinned library with
  // zero `window` access while keeping all key material inside worker memory.
  Cryptography.instance = DartCryptography();
  final runtime = _VaultWorkerRuntime();
  _self.onmessage = ((JSAny? event) {
    unawaited(runtime.handleEvent(event));
  }).toJS;
  _self.onmessageerror = ((JSAny? _) {
    runtime.invalidate();
  }).toJS;
  _self.onerror = ((JSAny? _) {
    runtime.invalidate();
  }).toJS;
  runtime.postReady();
}

final class _VaultWorkerRuntime {
  SecretKey? _key;
  String? _boundOwner;
  int? _boundEpoch;
  int? _boundGeneration;
  String? _boundSessionRef;
  int _latestGeneration = 0;
  int? _lockedThroughGeneration;
  int _unlockSequence = 0;
  bool _busy = false;

  void postReady() {
    _postReply(const WorkerReadyReply());
  }

  void invalidate() {
    _unlockSequence++;
    _key = null;
    _boundOwner = null;
    _boundEpoch = null;
    _boundGeneration = null;
    _boundSessionRef = null;
  }

  Future<void> handleEvent(JSAny? event) async {
    Uint8List? phraseBytes;
    Uint8List? transferredView;
    try {
      if (event == null || !event.isA<JSObject>()) {
        return;
      }
      final data = _MessageEvent(event as JSObject).data;
      if (data == null ||
          !data.isA<JSObject>() ||
          !data.typeofEquals('object')) {
        return;
      }
      final obj = data as JSObject;
      final proto = _getPrototypeOf(obj);
      if (proto != null && proto != _objectPrototype) {
        return;
      }
      final keys = _objectKeys(obj).toDart;
      final map = <String, Object?>{};
      var invalidPhraseField = false;
      for (final jsKey in keys) {
        final key = jsKey.toDart;
        if (key == 'phrase') {
          final rawPhrase = obj.getProperty(jsKey);
          if (rawPhrase == null || !rawPhrase.isA<JSArrayBuffer>()) {
            invalidPhraseField = true;
            map[key] = null;
            continue;
          }
          final jsBuffer = rawPhrase as JSArrayBuffer;
          final view = jsBuffer.toDart.asUint8List();
          transferredView = view;
          if (view.isEmpty || view.length > kMaxVaultPhraseBytes) {
            invalidPhraseField = true;
            map[key] = null;
            continue;
          }
          phraseBytes = Uint8List.fromList(view);
          zeroVaultBytes(view);
          map[key] = null;
        } else {
          map[key] = _fromJsValue(obj.getProperty(jsKey));
        }
      }
      if (invalidPhraseField) {
        _tryPostEnvelopeFailure(map, VaultFailure.invalidPhrase);
        return;
      }
      final command = VaultWorkerProtocol.parseCommand(
        map,
        phraseBytes: phraseBytes,
      );
      switch (command) {
        case LockWorkerCommand():
          _handleLock(command);
        case UnlockWorkerCommand():
          await _handleUnlock(command);
        case SealWorkerCommand():
          await _handleSeal(command);
        case OpenWorkerCommand():
          await _handleOpen(command);
      }
    } on VaultException {
      // Malformed commands are dropped silently without echoing untrusted input.
    } catch (_) {
      // Never log or echo runtime exception details.
    } finally {
      if (phraseBytes != null) {
        zeroVaultBytes(phraseBytes);
      }
      if (transferredView != null) {
        try {
          zeroVaultBytes(transferredView);
        } catch (_) {}
      }
    }
  }

  void _handleLock(LockWorkerCommand command) {
    if (command.generation > _latestGeneration) {
      _latestGeneration = command.generation;
    } else if (_latestGeneration < kMaxVaultSafeInt) {
      _latestGeneration++;
    }
    final previousLock = _lockedThroughGeneration;
    _lockedThroughGeneration =
        previousLock == null || _latestGeneration > previousLock
            ? _latestGeneration
            : previousLock;
    invalidate();
  }

  Future<void> _handleUnlock(UnlockWorkerCommand command) async {
    final lockedThrough = _lockedThroughGeneration;
    if (command.generation < _latestGeneration ||
        (lockedThrough != null && command.generation <= lockedThrough)) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: VaultFailure.cancelled,
      );
      return;
    }
    if (_busy) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: VaultFailure.busy,
      );
      return;
    }
    _busy = true;
    invalidate();
    _latestGeneration = command.generation;
    final sequence = _unlockSequence;
    try {
      // Strictly reject any non-production KDF parameters in worker mode.
      command.kdf.validateProduction();
      if (command.verifier.isEmpty ||
          command.verifier.length > VaultKdfProfile.maxVerifierLength) {
        throw const VaultException(VaultFailure.unverifiable);
      }
      final rawPhrase = decodeVaultPhraseBytes(command.phraseBytes);
      zeroVaultBytes(command.phraseBytes);
      final canonicalPhrase = SeedPhrase.normalize(rawPhrase);
      if (canonicalPhrase.isEmpty) {
        throw const VaultException(VaultFailure.invalidPhrase);
      }
      final derived = await VaultCrypto.deriveProductionKey(
        canonicalPhrase,
        command.owner,
      );
      if (!_isUnlockCurrent(sequence, command.generation)) {
        _postFailure(
          jobId: command.jobId,
          generation: command.generation,
          owner: command.owner,
          epoch: command.epoch,
          sessionRef: command.sessionRef,
          code: VaultFailure.cancelled,
        );
        return;
      }
      final verified = await VaultCrypto.checkVerifier(
        command.verifier,
        derived,
      );
      if (!_isUnlockCurrent(sequence, command.generation)) {
        _postFailure(
          jobId: command.jobId,
          generation: command.generation,
          owner: command.owner,
          epoch: command.epoch,
          sessionRef: command.sessionRef,
          code: VaultFailure.cancelled,
        );
        return;
      }
      if (!verified) {
        throw const VaultException(VaultFailure.wrongPhrase);
      }
      _key = derived;
      _boundOwner = command.owner;
      _boundEpoch = command.epoch;
      _boundGeneration = command.generation;
      _boundSessionRef = command.sessionRef;
      _postReply(
        WorkerUnlockedReply(
          jobId: command.jobId,
          generation: command.generation,
          owner: command.owner,
          epoch: command.epoch,
          sessionRef: command.sessionRef,
        ),
      );
    } on VaultException catch (error) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: error.code,
      );
    } catch (_) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: VaultFailure.workerFailed,
      );
    } finally {
      zeroVaultBytes(command.phraseBytes);
      _busy = false;
    }
  }

  Future<void> _handleSeal(SealWorkerCommand command) async {
    final key = _authorizedKey(
      jobId: command.jobId,
      generation: command.generation,
      owner: command.owner,
      epoch: command.epoch,
      sessionRef: command.sessionRef,
    );
    if (key == null) return;
    if (_busy) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: VaultFailure.busy,
      );
      return;
    }
    _busy = true;
    try {
      final canonical = VaultNoteContent.fromJson(command.content.toJson());
      // cryptography 2.9.0's default newNonce() references
      // `window.crypto.getRandomValues`, which does not exist in a Web Worker.
      // Draw the 96-bit AES-GCM nonce directly from `self.crypto.getRandomValues`.
      final jsNonce = Uint8List(VaultCrypto.nonceLength).toJS;
      _self.crypto.getRandomValues(jsNonce);
      final nonceBytes = Uint8List.fromList(jsNonce.toDart);
      final box = await VaultCrypto.aes.encrypt(
        utf8.encode(jsonEncode(canonical.toJson())),
        secretKey: key,
        nonce: nonceBytes,
      );
      final payload = base64Encode(box.concatenation());
      if (!_stillMatchesKey(
        key,
        owner: command.owner,
        epoch: command.epoch,
        generation: command.generation,
        sessionRef: command.sessionRef,
      )) {
        _postFailure(
          jobId: command.jobId,
          generation: command.generation,
          owner: command.owner,
          epoch: command.epoch,
          sessionRef: command.sessionRef,
          code: VaultFailure.cancelled,
        );
        return;
      }
      if (payload.isEmpty ||
          payload.length > VaultKdfProfile.maxPayloadLength) {
        throw const VaultException(VaultFailure.invalidPayload);
      }
      _postReply(
        WorkerSealedReply(
          jobId: command.jobId,
          generation: command.generation,
          owner: command.owner,
          epoch: command.epoch,
          sessionRef: command.sessionRef,
          encVersion: VaultKdfProfile.supportedEncVersion,
          payload: payload,
        ),
      );
    } on VaultException catch (error) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: error.code,
      );
    } catch (_) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: VaultFailure.workerFailed,
      );
    } finally {
      _busy = false;
    }
  }

  Future<void> _handleOpen(OpenWorkerCommand command) async {
    final key = _authorizedKey(
      jobId: command.jobId,
      generation: command.generation,
      owner: command.owner,
      epoch: command.epoch,
      sessionRef: command.sessionRef,
    );
    if (key == null) return;
    if (_busy) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: VaultFailure.busy,
      );
      return;
    }
    _busy = true;
    try {
      if (command.encVersion != VaultKdfProfile.supportedEncVersion) {
        throw const VaultException(VaultFailure.unsupportedVersion);
      }
      if (command.payload.isEmpty ||
          command.payload.length > VaultKdfProfile.maxPayloadLength) {
        throw const VaultException(VaultFailure.invalidPayload);
      }
      final opened = await VaultCrypto.openJson(command.payload, key);
      if (!_stillMatchesKey(
        key,
        owner: command.owner,
        epoch: command.epoch,
        generation: command.generation,
        sessionRef: command.sessionRef,
      )) {
        _postFailure(
          jobId: command.jobId,
          generation: command.generation,
          owner: command.owner,
          epoch: command.epoch,
          sessionRef: command.sessionRef,
          code: VaultFailure.cancelled,
        );
        return;
      }
      final content = VaultNoteContent.fromJson(opened);
      _postReply(
        WorkerOpenedReply(
          jobId: command.jobId,
          generation: command.generation,
          owner: command.owner,
          epoch: command.epoch,
          sessionRef: command.sessionRef,
          content: content,
        ),
      );
    } on VaultException catch (error) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: error.code,
      );
    } catch (_) {
      _postFailure(
        jobId: command.jobId,
        generation: command.generation,
        owner: command.owner,
        epoch: command.epoch,
        sessionRef: command.sessionRef,
        code: VaultFailure.invalidPayload,
      );
    } finally {
      _busy = false;
    }
  }

  SecretKey? _authorizedKey({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
  }) {
    final key = _key;
    if (key == null) {
      _postFailure(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        code: VaultFailure.locked,
      );
      return null;
    }
    if (_boundOwner != owner) {
      _postFailure(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        code: VaultFailure.wrongOwner,
      );
      return null;
    }
    if (_boundEpoch != epoch || _boundGeneration != generation) {
      _postFailure(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        code: VaultFailure.epochMismatch,
      );
      return null;
    }
    if (_boundSessionRef != sessionRef) {
      _postFailure(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        code: VaultFailure.sessionInvalidated,
      );
      return null;
    }
    return key;
  }

  bool _isUnlockCurrent(int sequence, int generation) =>
      sequence == _unlockSequence && generation == _latestGeneration;

  bool _stillMatchesKey(
    SecretKey key, {
    required String owner,
    required int epoch,
    required int generation,
    required String sessionRef,
  }) =>
      identical(_key, key) &&
      _boundOwner == owner &&
      _boundEpoch == epoch &&
      _boundGeneration == generation &&
      _boundSessionRef == sessionRef;

  void _tryPostEnvelopeFailure(Map<String, Object?> map, VaultFailure code) {
    final jobId = map['jobId'];
    final generation = map['generation'];
    final owner = map['owner'];
    final epoch = map['epoch'];
    final sessionRef = map['sessionRef'];
    if (jobId is String &&
        isValidVaultOpaqueId(jobId) &&
        generation is int &&
        isValidVaultGeneration(generation) &&
        owner is String &&
        isValidVaultOwner(owner) &&
        epoch is int &&
        isValidVaultEpoch(epoch) &&
        sessionRef is String &&
        isValidVaultOpaqueId(sessionRef)) {
      _postFailure(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        code: code,
      );
    }
  }

  void _postFailure({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required VaultFailure code,
  }) {
    _postReply(
      WorkerFailedReply(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        code: code,
      ),
    );
  }

  void _postReply(VaultWorkerReply reply) {
    _self.postMessage(_toJsValue(reply.toWireMap()));
  }
}

JSAny? _toJsValue(Object? value) {
  if (value == null) return null;
  if (value is String) return value.toJS;
  if (value is bool) return value.toJS;
  if (value is int) return value.toJS;
  if (value is double) return value.toJS;
  if (value is List) {
    return <JSAny?>[for (final item in value) _toJsValue(item)].toJS;
  }
  if (value is Map) {
    final obj = JSObject();
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const VaultException(VaultFailure.invalidPayload);
      }
      obj.setProperty(key.toJS, _toJsValue(entry.value));
    }
    return obj;
  }
  throw const VaultException(VaultFailure.invalidPayload);
}

Object? _fromJsValue(JSAny? value, {int depth = 0}) {
  if (depth > 8) {
    throw const VaultException(VaultFailure.workerMalformedReply);
  }
  if (value == null) return null;
  if (value.isA<JSString>()) return (value as JSString).toDart;
  if (value.isA<JSBoolean>()) return (value as JSBoolean).toDart;
  if (value.isA<JSNumber>()) {
    final numValue = (value as JSNumber).toDartDouble;
    if (!numValue.isFinite) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    if (numValue == numValue.truncateToDouble() &&
        numValue.abs() <= kMaxVaultSafeInt) {
      return numValue.toInt();
    }
    return numValue;
  }
  if (value.isA<JSArray>()) {
    final list = (value as JSArray<JSAny?>).toDart;
    return <Object?>[
      for (final item in list) _fromJsValue(item, depth: depth + 1),
    ];
  }
  if (value.isA<JSObject>() && value.typeofEquals('object')) {
    final obj = value as JSObject;
    final proto = _getPrototypeOf(obj);
    if (proto != null && proto != _objectPrototype) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    final keys = _objectKeys(obj).toDart;
    final map = <String, Object?>{};
    for (final jsKey in keys) {
      final key = jsKey.toDart;
      map[key] = _fromJsValue(obj.getProperty(jsKey), depth: depth + 1);
    }
    return map;
  }
  throw const VaultException(VaultFailure.workerMalformedReply);
}
