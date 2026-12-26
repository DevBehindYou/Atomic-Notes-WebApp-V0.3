import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'vault_crypto.dart';
import 'vault_worker_client.dart';
import 'vault_worker_protocol.dart';

@JS('Worker')
extension type _Worker._(JSObject _) implements JSObject {
  external factory _Worker(JSString scriptUrl);
  external void postMessage(JSAny? message, [JSArray<JSAny?> transfer]);
  external void terminate();
  external set onmessage(JSFunction? callback);
  external set onerror(JSFunction? callback);
  external set onmessageerror(JSFunction? callback);
}

extension type _MessageEvent(JSObject _) implements JSObject {
  external JSAny? get data;
}

@JS('Object.keys')
external JSArray<JSString> _objectKeys(JSObject object);

@JS('Object.getPrototypeOf')
external JSObject? _getPrototypeOf(JSObject object);

@JS('Object.prototype')
external JSObject get _objectPrototype;

/// Dedicated classic same-origin Web Worker client.
///
/// Never uses blob URLs, remote scripts, or main-thread key derivation.
/// Never reads or exposes DOM error event messages.
final class _WebVaultWorkerClient implements VaultWorkerClient {
  _WebVaultWorkerClient(this._scriptUrl);

  final String _scriptUrl;
  _Worker? _worker;
  void Function(VaultWorkerReply reply)? _onReply;
  void Function(VaultFailure failure)? _onError;
  bool _started = false;
  bool _terminated = false;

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
    if (_terminated) {
      throw const VaultException(VaultFailure.workerTerminated);
    }
    if (_started) return;
    _started = true;
    if (!isValidSameOriginWorkerUrl(_scriptUrl)) {
      _terminated = true;
      throw const VaultException(VaultFailure.workerUnavailable);
    }
    try {
      if (!globalContext.has('Worker')) {
        _terminated = true;
        throw const VaultException(VaultFailure.workerUnavailable);
      }
      final worker = _Worker(_scriptUrl.toJS);
      _worker = worker;
      worker.onmessage = ((JSAny? event) {
        if (_terminated || !identical(_worker, worker)) return;
        _handleMessage(event);
      }).toJS;
      worker.onerror = ((JSAny? event) {
        if (_terminated || !identical(_worker, worker)) return;
        // Prevent browser default surfacing of worker error details and never
        // retain ErrorEvent.message.
        if (event != null && event.isA<JSObject>()) {
          final obj = event as JSObject;
          if (obj.has('preventDefault')) {
            try {
              obj.callMethod('preventDefault'.toJS);
            } catch (_) {}
          }
        }
        _emitError(VaultFailure.workerFailed);
      }).toJS;
      worker.onmessageerror = ((JSAny? _) {
        if (_terminated || !identical(_worker, worker)) return;
        _emitError(VaultFailure.workerMalformedReply);
      }).toJS;
    } on VaultException {
      rethrow;
    } catch (_) {
      _terminated = true;
      _worker = null;
      throw const VaultException(VaultFailure.workerUnavailable);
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
    final transferCopy = Uint8List.fromList(phraseBytes);
    zeroVaultBytes(phraseBytes);
    final worker = _requireActiveWorker();
    try {
      final jsBytes = transferCopy.toJS;
      final jsBuffer = jsBytes.getProperty('buffer'.toJS);
      if (jsBuffer == null || !jsBuffer.isA<JSArrayBuffer>()) {
        throw const VaultException(VaultFailure.workerFailed);
      }
      final msg = JSObject();
      msg.setProperty('type'.toJS, 'unlock'.toJS);
      msg.setProperty('jobId'.toJS, jobId.toJS);
      msg.setProperty('generation'.toJS, generation.toJS);
      msg.setProperty('owner'.toJS, owner.toJS);
      msg.setProperty('epoch'.toJS, epoch.toJS);
      msg.setProperty('sessionRef'.toJS, sessionRef.toJS);
      msg.setProperty('verifier'.toJS, verifier.toJS);
      msg.setProperty('kdf'.toJS, _toJsValue(kdf.toJson()));
      msg.setProperty('phrase'.toJS, jsBuffer);
      worker.postMessage(msg, <JSAny?>[jsBuffer].toJS);
    } on VaultException {
      rethrow;
    } catch (_) {
      throw const VaultException(VaultFailure.workerFailed);
    } finally {
      // On dart2js the buffer is detached by transfer; on dart2wasm it may be
      // a copy. Best-effort zero without failing if already detached.
      try {
        if (transferCopy.isNotEmpty) {
          zeroVaultBytes(transferCopy);
        }
      } catch (_) {}
    }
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
    final worker = _requireActiveWorker();
    try {
      final command = SealWorkerCommand(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        content: content,
      );
      worker.postMessage(_toJsValue(command.toWireMap()));
    } catch (_) {
      throw const VaultException(VaultFailure.workerFailed);
    }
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
    final worker = _requireActiveWorker();
    try {
      final command = OpenWorkerCommand(
        jobId: jobId,
        generation: generation,
        owner: owner,
        epoch: epoch,
        sessionRef: sessionRef,
        encVersion: encVersion,
        payload: payload,
      );
      worker.postMessage(_toJsValue(command.toWireMap()));
    } catch (_) {
      throw const VaultException(VaultFailure.workerFailed);
    }
  }

  @override
  void sendLock(int generation) {
    final worker = _worker;
    if (_terminated || worker == null) return;
    try {
      final command = LockWorkerCommand(generation: generation);
      worker.postMessage(_toJsValue(command.toWireMap()));
    } catch (_) {
      // Caller immediately terminates the worker right after sendLock.
    }
  }

  @override
  void terminate() {
    if (_terminated) return;
    _terminated = true;
    final worker = _worker;
    _worker = null;
    _onReply = null;
    _onError = null;
    if (worker == null) return;
    try {
      worker.onmessage = null;
      worker.onerror = null;
      worker.onmessageerror = null;
    } catch (_) {}
    try {
      worker.terminate();
    } catch (_) {}
  }

  _Worker _requireActiveWorker() {
    final worker = _worker;
    if (_terminated || worker == null) {
      throw const VaultException(VaultFailure.workerTerminated);
    }
    return worker;
  }

  void _handleMessage(JSAny? event) {
    try {
      if (event == null || !event.isA<JSObject>()) {
        throw const VaultException(VaultFailure.workerMalformedReply);
      }
      final data = _MessageEvent(event as JSObject).data;
      final dartData = _fromJsValue(data);
      final reply = VaultWorkerProtocol.parseReply(dartData);
      final listener = _onReply;
      if (!_terminated && listener != null) {
        listener(reply);
      }
    } on VaultException catch (error) {
      _emitError(error.code);
    } catch (_) {
      _emitError(VaultFailure.workerMalformedReply);
    }
  }

  void _emitError(VaultFailure failure) {
    final listener = _onError;
    if (!_terminated && listener != null) {
      listener(failure);
    }
  }
}

JSAny? _toJsValue(Object? value) {
  if (value == null) return null;
  if (value is String) return value.toJS;
  if (value is bool) return value.toJS;
  if (value is int) return value.toJS;
  if (value is double) return value.toJS;
  if (value is List) {
    final items = <JSAny?>[for (final item in value) _toJsValue(item)];
    return items.toJS;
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
    final array = value as JSArray<JSAny?>;
    final list = array.toDart;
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

VaultWorkerClient createBrowserVaultWorker({
  String scriptUrl = kDefaultVaultWorkerScriptUrl,
}) =>
    _WebVaultWorkerClient(scriptUrl);
