import 'dart:typed_data';

import 'vault_crypto.dart';
import 'vault_worker_client.dart';
import 'vault_worker_protocol.dart';

/// Non-web stub. Always reports [VaultFailure.workerUnavailable] with no
/// main-thread cryptographic fallback.
final class _StubVaultWorkerClient implements VaultWorkerClient {
  bool _terminated = false;

  @override
  void attach({
    required void Function(VaultWorkerReply reply) onReply,
    required void Function(VaultFailure failure) onError,
  }) {}

  @override
  void start() {
    throw const VaultException(VaultFailure.workerUnavailable);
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
    zeroVaultBytes(phraseBytes);
    throw VaultException(
      _terminated
          ? VaultFailure.workerTerminated
          : VaultFailure.workerUnavailable,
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
    throw VaultException(
      _terminated
          ? VaultFailure.workerTerminated
          : VaultFailure.workerUnavailable,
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
    throw VaultException(
      _terminated
          ? VaultFailure.workerTerminated
          : VaultFailure.workerUnavailable,
    );
  }

  @override
  void sendLock(int generation) {}

  @override
  void terminate() {
    _terminated = true;
  }
}

VaultWorkerClient createBrowserVaultWorker({
  String scriptUrl = kDefaultVaultWorkerScriptUrl,
}) =>
    _StubVaultWorkerClient();
