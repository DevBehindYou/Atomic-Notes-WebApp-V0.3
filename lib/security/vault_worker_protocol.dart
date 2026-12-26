import 'dart:convert';
import 'dart:typed_data';

import 'vault_crypto.dart';

/// Dedicated vault worker wire protocol version.
const int kVaultWorkerProtocolVersion = 1;

/// Maximum UTF-16 length and UTF-8 byte length for a vault owner identifier.
const int kMaxVaultOwnerLength = 128;

/// Maximum length for opaque job and session reference identifiers.
const int kMaxVaultOpaqueIdLength = 64;

/// Maximum JS-safe positive integer for epoch and generation fencing tokens.
const int kMaxVaultSafeInt = 9007199254740991;

/// Hard upper bound on transferred recovery phrase bytes.
const int kMaxVaultPhraseBytes = 4096;

/// Default same-origin classic worker script path.
const String kDefaultVaultWorkerScriptUrl = 'vault_worker.js';

final RegExp _opaqueIdPattern = RegExp(r'^[A-Za-z0-9._-]+$');

/// Returns whether [owner] is a valid non-empty UTF-8 owner identifier.
bool isValidVaultOwner(String owner) {
  if (owner.isEmpty || owner.length > kMaxVaultOwnerLength) return false;
  try {
    final bytes = utf8.encode(owner);
    if (bytes.isEmpty || bytes.length > kMaxVaultOwnerLength) return false;
    return utf8.decode(bytes, allowMalformed: false) == owner;
  } catch (_) {
    return false;
  }
}

/// Returns whether [epoch] is within the positive JS-safe integer range.
bool isValidVaultEpoch(int epoch) => epoch >= 1 && epoch <= kMaxVaultSafeInt;

/// Returns whether [generation] is within the non-negative JS-safe range.
bool isValidVaultGeneration(int generation) =>
    generation >= 0 && generation <= kMaxVaultSafeInt;

/// Returns whether [value] is a bounded ASCII-safe opaque identifier.
bool isValidVaultOpaqueId(String value) =>
    value.isNotEmpty &&
    value.length <= kMaxVaultOpaqueIdLength &&
    _opaqueIdPattern.hasMatch(value);

/// Returns whether [url] is a safe same-origin relative worker script path.
///
/// Rejects schemes (`https:`, `blob:`, `data:`, `javascript:`), protocol-
/// relative URLs (`//`), backslashes, parent traversal (`..`), and control
/// characters.
bool isValidSameOriginWorkerUrl(String url) {
  if (url.isEmpty || url.length > 256) return false;
  if (url.contains(':') || url.contains('//') || url.contains(r'\')) {
    return false;
  }
  if (url.contains('?') || url.contains('#')) return false;
  for (final codeUnit in url.codeUnits) {
    if (codeUnit <= 0x20 || codeUnit >= 0x7f) return false;
  }
  final segments = url.split('/');
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    if (segment == '..' || segment == '.') return false;
    if (segment.isEmpty && i != 0) return false;
  }
  return url.endsWith('.js');
}

/// Best-effort zeroing of a mutable short-lived byte buffer.
///
/// This does not guarantee erasure of copies made by a browser JS runtime or
/// garbage collector.
void zeroVaultBytes(Uint8List bytes) {
  if (bytes.isEmpty) return;
  bytes.fillRange(0, bytes.length, 0);
}

/// Encodes a phrase into a fresh mutable UTF-8 byte buffer for transfer.
Uint8List encodeVaultPhraseBytes(String phrase) {
  final encoded = Uint8List.fromList(utf8.encode(phrase));
  if (encoded.isEmpty || encoded.length > kMaxVaultPhraseBytes) {
    zeroVaultBytes(encoded);
    throw const VaultException(VaultFailure.invalidPhrase);
  }
  return encoded;
}

/// Strictly decodes non-empty bounded UTF-8 phrase bytes.
String decodeVaultPhraseBytes(Uint8List bytes) {
  if (bytes.isEmpty || bytes.length > kMaxVaultPhraseBytes) {
    throw const VaultException(VaultFailure.invalidPhrase);
  }
  try {
    return utf8.decode(bytes, allowMalformed: false);
  } catch (_) {
    throw const VaultException(VaultFailure.invalidPhrase);
  }
}

/// Strict command sent from the main thread to the dedicated vault worker.
///
/// `toString()` overrides never include phrase bytes, verifiers, payloads,
/// note content, or owner identifiers.
sealed class VaultWorkerCommand {
  const VaultWorkerCommand();

  String get type;
  int get generation;
}

final class UnlockWorkerCommand extends VaultWorkerCommand {
  UnlockWorkerCommand({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
    required this.verifier,
    required this.kdf,
    required this.phraseBytes,
  });

  final String jobId;
  @override
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;
  final String verifier;
  final VaultKdfProfile kdf;
  final Uint8List phraseBytes;

  @override
  String get type => 'unlock';

  Map<String, Object?> toMetadataMap() => <String, Object?>{
        'type': type,
        'jobId': jobId,
        'generation': generation,
        'owner': owner,
        'epoch': epoch,
        'sessionRef': sessionRef,
        'verifier': verifier,
        'kdf': kdf.toJson(),
      };

  @override
  String toString() =>
      'UnlockWorkerCommand(jobId: $jobId, generation: $generation, epoch: $epoch)';
}

final class SealWorkerCommand extends VaultWorkerCommand {
  const SealWorkerCommand({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
    required this.content,
  });

  final String jobId;
  @override
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;
  final VaultNoteContent content;

  @override
  String get type => 'seal';

  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'jobId': jobId,
        'generation': generation,
        'owner': owner,
        'epoch': epoch,
        'sessionRef': sessionRef,
        'content': content.toJson(),
      };

  @override
  String toString() =>
      'SealWorkerCommand(jobId: $jobId, generation: $generation, epoch: $epoch)';
}

final class OpenWorkerCommand extends VaultWorkerCommand {
  const OpenWorkerCommand({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
    required this.encVersion,
    required this.payload,
  });

  final String jobId;
  @override
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;
  final int encVersion;
  final String payload;

  @override
  String get type => 'open';

  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'jobId': jobId,
        'generation': generation,
        'owner': owner,
        'epoch': epoch,
        'sessionRef': sessionRef,
        'encVersion': encVersion,
        'payload': payload,
      };

  @override
  String toString() =>
      'OpenWorkerCommand(jobId: $jobId, generation: $generation, epoch: $epoch, encVersion: $encVersion)';
}

final class LockWorkerCommand extends VaultWorkerCommand {
  const LockWorkerCommand({required this.generation});

  @override
  final int generation;

  @override
  String get type => 'lock';

  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'generation': generation,
      };

  @override
  String toString() => 'LockWorkerCommand(generation: $generation)';
}

/// Strict reply posted by the dedicated vault worker back to the main thread.
///
/// `toString()` overrides never include payloads, note content, or owners.
sealed class VaultWorkerReply {
  const VaultWorkerReply();

  String get type;
  Map<String, Object?> toWireMap();
}

final class WorkerReadyReply extends VaultWorkerReply {
  const WorkerReadyReply({this.protocol = kVaultWorkerProtocolVersion});

  final int protocol;

  @override
  String get type => 'ready';

  @override
  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'protocol': protocol,
      };

  @override
  String toString() => 'WorkerReadyReply(protocol: $protocol)';
}

final class WorkerUnlockedReply extends VaultWorkerReply {
  const WorkerUnlockedReply({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
  });

  final String jobId;
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;

  @override
  String get type => 'unlocked';

  @override
  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'jobId': jobId,
        'generation': generation,
        'owner': owner,
        'epoch': epoch,
        'sessionRef': sessionRef,
      };

  @override
  String toString() =>
      'WorkerUnlockedReply(jobId: $jobId, generation: $generation, epoch: $epoch)';
}

final class WorkerSealedReply extends VaultWorkerReply {
  const WorkerSealedReply({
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

  @override
  String get type => 'sealed';

  @override
  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'jobId': jobId,
        'generation': generation,
        'owner': owner,
        'epoch': epoch,
        'sessionRef': sessionRef,
        'encVersion': encVersion,
        'payload': payload,
      };

  @override
  String toString() =>
      'WorkerSealedReply(jobId: $jobId, generation: $generation, epoch: $epoch, encVersion: $encVersion)';
}

final class WorkerOpenedReply extends VaultWorkerReply {
  const WorkerOpenedReply({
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

  @override
  String get type => 'opened';

  @override
  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'jobId': jobId,
        'generation': generation,
        'owner': owner,
        'epoch': epoch,
        'sessionRef': sessionRef,
        'content': content.toJson(),
      };

  @override
  String toString() =>
      'WorkerOpenedReply(jobId: $jobId, generation: $generation, epoch: $epoch)';
}

final class WorkerFailedReply extends VaultWorkerReply {
  const WorkerFailedReply({
    required this.jobId,
    required this.generation,
    required this.owner,
    required this.epoch,
    required this.sessionRef,
    required this.code,
  });

  final String jobId;
  final int generation;
  final String owner;
  final int epoch;
  final String sessionRef;
  final VaultFailure code;

  @override
  String get type => 'failed';

  @override
  Map<String, Object?> toWireMap() => <String, Object?>{
        'type': type,
        'jobId': jobId,
        'generation': generation,
        'owner': owner,
        'epoch': epoch,
        'sessionRef': sessionRef,
        'code': code.name,
      };

  @override
  String toString() =>
      'WorkerFailedReply(jobId: $jobId, generation: $generation, epoch: $epoch, code: ${code.name})';
}

/// Strict parser/validator for vault worker wire messages.
abstract final class VaultWorkerProtocol {
  static const _readyKeys = {'type', 'protocol'};
  static const _unlockedKeys = {
    'type',
    'jobId',
    'generation',
    'owner',
    'epoch',
    'sessionRef',
  };
  static const _sealedKeys = {
    'type',
    'jobId',
    'generation',
    'owner',
    'epoch',
    'sessionRef',
    'encVersion',
    'payload',
  };
  static const _openedKeys = {
    'type',
    'jobId',
    'generation',
    'owner',
    'epoch',
    'sessionRef',
    'content',
  };
  static const _failedKeys = {
    'type',
    'jobId',
    'generation',
    'owner',
    'epoch',
    'sessionRef',
    'code',
  };

  static const _unlockCommandKeys = {
    'type',
    'jobId',
    'generation',
    'owner',
    'epoch',
    'sessionRef',
    'verifier',
    'kdf',
    'phrase',
  };
  static const _sealCommandKeys = {
    'type',
    'jobId',
    'generation',
    'owner',
    'epoch',
    'sessionRef',
    'content',
  };
  static const _openCommandKeys = {
    'type',
    'jobId',
    'generation',
    'owner',
    'epoch',
    'sessionRef',
    'encVersion',
    'payload',
  };
  static const _lockCommandKeys = {'type', 'generation'};

  static final Map<String, VaultFailure> _failuresByName = {
    for (final value in VaultFailure.values) value.name: value,
  };

  static VaultWorkerReply parseReply(Object? raw) {
    final map = _asStrictStringMap(raw, VaultFailure.workerMalformedReply);
    final type = _requireString(map, 'type', VaultFailure.workerMalformedReply);
    return switch (type) {
      'ready' => _parseReady(map),
      'unlocked' => _parseUnlocked(map),
      'sealed' => _parseSealed(map),
      'opened' => _parseOpened(map),
      'failed' => _parseFailed(map),
      _ => throw const VaultException(VaultFailure.workerMalformedReply),
    };
  }

  static VaultWorkerCommand parseCommand(
    Object? raw, {
    Uint8List? phraseBytes,
  }) {
    final map = _asStrictStringMap(raw, VaultFailure.workerMalformedReply);
    final type = _requireString(map, 'type', VaultFailure.workerMalformedReply);
    return switch (type) {
      'unlock' => _parseUnlockCommand(map, phraseBytes),
      'seal' => _parseSealCommand(map),
      'open' => _parseOpenCommand(map),
      'lock' => _parseLockCommand(map),
      _ => throw const VaultException(VaultFailure.workerMalformedReply),
    };
  }

  static WorkerReadyReply _parseReady(Map<String, Object?> map) {
    _requireExactKeys(map, _readyKeys, VaultFailure.workerMalformedReply);
    final protocol =
        _requireInt(map, 'protocol', VaultFailure.workerMalformedReply);
    if (protocol != kVaultWorkerProtocolVersion) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    return WorkerReadyReply(protocol: protocol);
  }

  static WorkerUnlockedReply _parseUnlocked(Map<String, Object?> map) {
    _requireExactKeys(map, _unlockedKeys, VaultFailure.workerMalformedReply);
    final env = _parseReplyEnvelope(map);
    return WorkerUnlockedReply(
      jobId: env.jobId,
      generation: env.generation,
      owner: env.owner,
      epoch: env.epoch,
      sessionRef: env.sessionRef,
    );
  }

  static WorkerSealedReply _parseSealed(Map<String, Object?> map) {
    _requireExactKeys(map, _sealedKeys, VaultFailure.workerMalformedReply);
    final env = _parseReplyEnvelope(map);
    final encVersion =
        _requireInt(map, 'encVersion', VaultFailure.workerMalformedReply);
    if (encVersion != VaultKdfProfile.supportedEncVersion) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    final payload =
        _requireString(map, 'payload', VaultFailure.workerMalformedReply);
    if (payload.isEmpty || payload.length > VaultKdfProfile.maxPayloadLength) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    return WorkerSealedReply(
      jobId: env.jobId,
      generation: env.generation,
      owner: env.owner,
      epoch: env.epoch,
      sessionRef: env.sessionRef,
      encVersion: encVersion,
      payload: payload,
    );
  }

  static WorkerOpenedReply _parseOpened(Map<String, Object?> map) {
    _requireExactKeys(map, _openedKeys, VaultFailure.workerMalformedReply);
    final env = _parseReplyEnvelope(map);
    final rawContent = map['content'];
    final contentMap =
        _asStrictStringMap(rawContent, VaultFailure.workerMalformedReply);
    final VaultNoteContent content;
    try {
      content = VaultNoteContent.fromJson(contentMap);
    } catch (_) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    return WorkerOpenedReply(
      jobId: env.jobId,
      generation: env.generation,
      owner: env.owner,
      epoch: env.epoch,
      sessionRef: env.sessionRef,
      content: content,
    );
  }

  static WorkerFailedReply _parseFailed(Map<String, Object?> map) {
    _requireExactKeys(map, _failedKeys, VaultFailure.workerMalformedReply);
    final env = _parseReplyEnvelope(map);
    final rawCode =
        _requireString(map, 'code', VaultFailure.workerMalformedReply);
    final code = _failuresByName[rawCode];
    if (code == null) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    return WorkerFailedReply(
      jobId: env.jobId,
      generation: env.generation,
      owner: env.owner,
      epoch: env.epoch,
      sessionRef: env.sessionRef,
      code: code,
    );
  }

  static UnlockWorkerCommand _parseUnlockCommand(
    Map<String, Object?> map,
    Uint8List? phraseBytes,
  ) {
    _requireExactKeys(
        map, _unlockCommandKeys, VaultFailure.workerMalformedReply);
    if (phraseBytes == null ||
        phraseBytes.isEmpty ||
        phraseBytes.length > kMaxVaultPhraseBytes) {
      throw const VaultException(VaultFailure.invalidPhrase);
    }
    final env = _parseReplyEnvelope(map);
    final verifier = _requireString(map, 'verifier', VaultFailure.unverifiable);
    if (verifier.isEmpty ||
        verifier.length > VaultKdfProfile.maxVerifierLength) {
      throw const VaultException(VaultFailure.unverifiable);
    }
    final kdfMap = _asStrictStringMap(map['kdf'], VaultFailure.unsupportedKdf);
    final VaultKdfProfile kdf;
    try {
      kdf = VaultKdfProfile.fromJson(kdfMap);
      kdf.validateProduction();
    } on VaultException {
      rethrow;
    } catch (_) {
      throw const VaultException(VaultFailure.unsupportedKdf);
    }
    return UnlockWorkerCommand(
      jobId: env.jobId,
      generation: env.generation,
      owner: env.owner,
      epoch: env.epoch,
      sessionRef: env.sessionRef,
      verifier: verifier,
      kdf: kdf,
      phraseBytes: phraseBytes,
    );
  }

  static SealWorkerCommand _parseSealCommand(Map<String, Object?> map) {
    _requireExactKeys(map, _sealCommandKeys, VaultFailure.workerMalformedReply);
    final env = _parseReplyEnvelope(map);
    final contentMap =
        _asStrictStringMap(map['content'], VaultFailure.invalidPayload);
    final VaultNoteContent content;
    try {
      content = VaultNoteContent.fromJson(contentMap);
    } on VaultException {
      rethrow;
    } catch (_) {
      throw const VaultException(VaultFailure.invalidPayload);
    }
    return SealWorkerCommand(
      jobId: env.jobId,
      generation: env.generation,
      owner: env.owner,
      epoch: env.epoch,
      sessionRef: env.sessionRef,
      content: content,
    );
  }

  static OpenWorkerCommand _parseOpenCommand(Map<String, Object?> map) {
    _requireExactKeys(map, _openCommandKeys, VaultFailure.workerMalformedReply);
    final env = _parseReplyEnvelope(map);
    final encVersion =
        _requireInt(map, 'encVersion', VaultFailure.unsupportedVersion);
    if (encVersion != VaultKdfProfile.supportedEncVersion) {
      throw const VaultException(VaultFailure.unsupportedVersion);
    }
    final payload = _requireString(map, 'payload', VaultFailure.invalidPayload);
    if (payload.isEmpty || payload.length > VaultKdfProfile.maxPayloadLength) {
      throw const VaultException(VaultFailure.invalidPayload);
    }
    return OpenWorkerCommand(
      jobId: env.jobId,
      generation: env.generation,
      owner: env.owner,
      epoch: env.epoch,
      sessionRef: env.sessionRef,
      encVersion: encVersion,
      payload: payload,
    );
  }

  static LockWorkerCommand _parseLockCommand(Map<String, Object?> map) {
    _requireExactKeys(map, _lockCommandKeys, VaultFailure.workerMalformedReply);
    final generation =
        _requireInt(map, 'generation', VaultFailure.workerMalformedReply);
    if (!isValidVaultGeneration(generation)) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    return LockWorkerCommand(generation: generation);
  }

  static ({
    String jobId,
    int generation,
    String owner,
    int epoch,
    String sessionRef,
  }) _parseReplyEnvelope(Map<String, Object?> map) {
    final jobId =
        _requireString(map, 'jobId', VaultFailure.workerMalformedReply);
    final generation =
        _requireInt(map, 'generation', VaultFailure.workerMalformedReply);
    final owner =
        _requireString(map, 'owner', VaultFailure.workerMalformedReply);
    final epoch = _requireInt(map, 'epoch', VaultFailure.workerMalformedReply);
    final sessionRef =
        _requireString(map, 'sessionRef', VaultFailure.workerMalformedReply);
    if (!isValidVaultOpaqueId(jobId) ||
        !isValidVaultGeneration(generation) ||
        !isValidVaultOwner(owner) ||
        !isValidVaultEpoch(epoch) ||
        !isValidVaultOpaqueId(sessionRef)) {
      throw const VaultException(VaultFailure.workerMalformedReply);
    }
    return (
      jobId: jobId,
      generation: generation,
      owner: owner,
      epoch: epoch,
      sessionRef: sessionRef,
    );
  }

  static Map<String, Object?> _asStrictStringMap(
    Object? raw,
    VaultFailure failure,
  ) {
    if (raw is! Map) throw VaultException(failure);
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is! String) throw VaultException(failure);
      out[key] = entry.value;
    }
    return out;
  }

  static void _requireExactKeys(
    Map<String, Object?> map,
    Set<String> expected,
    VaultFailure failure,
  ) {
    if (map.length != expected.length) throw VaultException(failure);
    for (final key in expected) {
      if (!map.containsKey(key)) throw VaultException(failure);
    }
  }

  static String _requireString(
    Map<String, Object?> map,
    String key,
    VaultFailure failure,
  ) {
    final value = map[key];
    if (value is! String) throw VaultException(failure);
    return value;
  }

  static int _requireInt(
    Map<String, Object?> map,
    String key,
    VaultFailure failure,
  ) {
    final value = map[key];
    if (value is! int) throw VaultException(failure);
    return value;
  }
}
