final class GatewayFailure implements Exception {
  const GatewayFailure(this.status, this.code,
      {this.noRowsCommitted = false,
      this.availableSlots,
      this.limit,
      this.retryAfterSeconds,
      this.noteId,
      this.version});

  factory GatewayFailure.fromResponse(int status, Map<String, dynamic>? data) {
    final code = data?['error'];
    final quota = status == 409 && code == 'note_limit_reached';
    final refused = quota && data?['noRowsCommitted'] == true;
    final limit = quota ? _count(data?['limit']) : null;
    final slots = refused ? _count(data?['availableSlots']) : null;
    final wait = data?['retry_after_seconds'];
    final noteId = data?['noteId'];
    final version = data?['version'];
    return GatewayFailure(
      status,
      code is String ? code : null,
      noRowsCommitted: refused,
      limit: limit,
      availableSlots:
          limit != null && slots != null && slots > limit ? null : slots,
      retryAfterSeconds: status == 429 &&
              (code == 'sync_cooldown' ||
                  code == 'quota_refusal_rate_limited') &&
              wait is int &&
              wait > 0 &&
              wait <= (code == 'sync_cooldown' ? 604800 : 900)
          ? wait
          : null,
      noteId: noteId is String ? noteId : null,
      version: version is int ? version : null,
    );
  }

  // Allow purchased limits above today's tiers, within web integer precision.
  static int? _count(Object? value) =>
      value is int && value >= 0 && value <= 9007199254740991 ? value : null;

  final int status;
  final String? code;
  final bool noRowsCommitted;
  final int? availableSlots;
  final int? limit;
  final int? retryAfterSeconds;
  final String? noteId;
  final int? version;
  bool get invalidSession => status == 401 || code == 'owner_mismatch';
}
