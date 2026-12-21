import 'dart:convert';

import '../api/gateway_failure.dart';

/// The outbox must keep its frozen request until the next manual attempt.
final class UploadPaused implements Exception {
  const UploadPaused();
}

/// One instance per open profile. Nothing is persisted or scheduled for upload.
final class UploadCooldown {
  UploadCooldown(this.owner, {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final String owner;
  final DateTime Function() _now;
  DateTime? _retryAt;

  DateTime? get retryAt {
    if (_retryAt?.isAfter(_now()) == false) _retryAt = null;
    return _retryAt;
  }

  Future<T> send<T>(
    String requestOwner,
    String envelope,
    Future<T> Function() upload,
  ) async {
    if (requestOwner != owner) {
      throw const GatewayFailure(409, 'owner_mismatch');
    }
    // Only inspect the already validated wire on a refusal or during a wait.
    // Always forward the original bytes, including for instant replays.
    late final standard = jsonDecode(envelope)['mode'] == 'standard';
    if (retryAt != null && standard) throw const UploadPaused();
    try {
      return await upload();
    } on GatewayFailure catch (failure) {
      final seconds = failure.retryAfterSeconds;
      if (failure.status != 429 ||
          failure.code != 'sync_cooldown' ||
          seconds == null ||
          seconds <= 0 ||
          seconds > 604800 ||
          !standard) {
        rethrow;
      }
      _retryAt = _now().toUtc().add(Duration(seconds: seconds));
      throw const UploadPaused();
    }
  }
}
