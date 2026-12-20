import '../api/gateway_failure.dart';

String uploadCooldownMessage(DateTime retryAt) {
  // Round the displayed second up so following the prompt is never early.
  final instant = retryAt.toUtc();
  final local = instant.add(const Duration(microseconds: 999999)).toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  final date = '${local.year}-${two(local.month)}-${two(local.day)}';
  final time = '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
  return 'Sync is on cooldown. No energy was charged. '
      'Your changes are saved in this browser. '
      'Select Sync again at $date $time local time.';
}

String _waitTime(int seconds) {
  final wait = Duration(seconds: seconds);
  String unit(int count, String name) => '$count $name${count == 1 ? '' : 's'}';
  return [
    if (wait.inDays > 0) unit(wait.inDays, 'day'),
    if (wait.inHours % 24 > 0) unit(wait.inHours % 24, 'hour'),
    if (wait.inMinutes % 60 > 0) unit(wait.inMinutes % 60, 'minute'),
    if (seconds % 60 > 0) unit(seconds % 60, 'second'),
  ].join(' ');
}

String syncFailureMessage(GatewayFailure failure) {
  const saved = 'Your changes are saved in this browser.';
  final wait = failure.retryAfterSeconds;
  final retry = wait == null ? 'later' : 'in ${_waitTime(wait)}';
  switch ((failure.status, failure.code)) {
    case (429, 'sync_cooldown'):
      return 'Sync is on cooldown. No energy was charged. $saved Select Sync again $retry.';
    case (429, 'quota_refusal_rate_limited'):
      return 'Too many note limit checks. $saved Select Sync again $retry.';
    case (409, 'insufficient_energy'):
      return 'Not enough energy to sync. $saved Try again when you have more energy.';
    case (409, 'note_limit_reached'):
      final limit = failure.limit;
      final slots = failure.availableSlots;
      final capacity = limit == null
          ? 'These changes exceed your note limit.'
          : 'These changes exceed your limit of $limit notes.';
      final room = switch (slots) {
        null => '',
        0 => ' No slots available for new notes.',
        1 => ' 1 slot available for a new note.',
        _ => ' $slots slots available for new notes.',
      };
      final charge = failure.noRowsCommitted ? ' No energy was charged.' : '';
      return '$capacity$room$charge $saved';
    default:
      return 'The server could not complete the request. Local edits are kept.';
  }
}
