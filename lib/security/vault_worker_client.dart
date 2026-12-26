import 'dart:typed_data';

import 'vault_crypto.dart';
import 'vault_worker_client_stub.dart'
    if (dart.library.js_interop) 'vault_worker_client_web.dart' as impl;
import 'vault_worker_protocol.dart';

/// Synchronous callback transport for one dedicated vault worker instance.
abstract interface class VaultWorkerClient {
  /// Attaches reply and fatal error handlers before calling [start].
  void attach({
    required void Function(VaultWorkerReply reply) onReply,
    required void Function(VaultFailure failure) onError,
  });

  /// Starts the dedicated worker. Throws [VaultException] if unavailable.
  void start();

  /// Sends an unlock command and takes ownership of [phraseBytes], zeroing it
  /// best-effort upon transfer/handoff.
  void sendUnlock({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required String verifier,
    required VaultKdfProfile kdf,
    required Uint8List phraseBytes,
  });

  /// Sends a seal command bound to the unlocked worker session.
  void sendSeal({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required VaultNoteContent content,
  });

  /// Sends an open command bound to the unlocked worker session.
  void sendOpen({
    required String jobId,
    required int generation,
    required String owner,
    required int epoch,
    required String sessionRef,
    required int encVersion,
    required String payload,
  });

  /// Sends a best-effort lock command before immediate termination.
  void sendLock(int generation);

  /// Synchronously and idempotently terminates the worker instance.
  void terminate();
}

/// Creates a dedicated classic same-origin browser worker client.
///
/// Never falls back to main-thread derivation or blob/remote worker URLs.
VaultWorkerClient createBrowserVaultWorker({
  String scriptUrl = kDefaultVaultWorkerScriptUrl,
}) =>
    impl.createBrowserVaultWorker(scriptUrl: scriptUrl);
