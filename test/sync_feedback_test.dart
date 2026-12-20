import 'package:atomic_notes_webapp/api/gateway_failure.dart';
import 'package:atomic_notes_webapp/platform/sync_feedback.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  GatewayFailure cooldown(Object? wait) => GatewayFailure.fromResponse(
      429, {'error': 'sync_cooldown', 'retry_after_seconds': wait});

  test('configured waits preserve exact seconds through seven days', () {
    for (final (seconds, text) in [
      (1, '1 second'),
      (60, '1 minute'),
      (3599, '59 minutes 59 seconds'),
      (3600, '1 hour'),
      (90061, '1 day 1 hour 1 minute 1 second'),
      (604800, '7 days'),
    ]) {
      final failure = cooldown(seconds);
      expect(failure.retryAfterSeconds, seconds);
      final message = syncFailureMessage(failure);
      expect(message, contains('Select Sync again in $text.'));
      expect(message, contains('saved in this browser'));
      expect(message, contains('No energy was charged'));
    }
  });

  test('invalid cooldown hints never invent a window', () {
    for (final value in [
      null,
      true,
      '60',
      1.5,
      -1,
      0,
      604801,
      [2]
    ]) {
      final failure = cooldown(value);
      expect(failure.retryAfterSeconds, isNull);
      expect(syncFailureMessage(failure), endsWith('Select Sync again later.'));
    }
  });

  test('quota throttling cannot retire a request or masquerade as cooldown',
      () {
    final failure = GatewayFailure.fromResponse(429, {
      'error': 'quota_refusal_rate_limited',
      'retry_after_seconds': 45,
      'availableSlots': 2,
      'noRowsCommitted': true,
    });
    for (final seconds in [900, 901]) {
      final hint = GatewayFailure.fromResponse(429, {
        'error': 'quota_refusal_rate_limited',
        'retry_after_seconds': seconds,
      });
      expect(hint.retryAfterSeconds, seconds == 900 ? 900 : null);
    }
    expect(failure.noRowsCommitted, isFalse);
    expect(failure.availableSlots, isNull);
    expect(syncFailureMessage(failure), contains('note limit checks'));
    expect(syncFailureMessage(failure), contains('45 seconds'));
    expect(syncFailureMessage(failure), isNot(contains('cooldown')));
  });

  test('status and error must match, with session and repair fields intact',
      () {
    for (final (status, code) in [
      (409, 'sync_cooldown'),
      (429, 'note_limit_reached'),
      (429, 'unrecognized'),
      (401, 'sync_cooldown'),
      (409, 'owner_mismatch'),
      (409, 'note_content_mismatch'),
    ]) {
      final failure = GatewayFailure.fromResponse(status, {
        'error': code,
        'retry_after_seconds': 90,
        'availableSlots': 2,
        'noRowsCommitted': true,
        'noteId': 'fixture',
        'version': 4,
      });
      expect(failure.retryAfterSeconds, isNull);
      for (final seconds in [900, 901]) {
      final hint = GatewayFailure.fromResponse(429, {
        'error': 'quota_refusal_rate_limited',
        'retry_after_seconds': seconds,
      });
      expect(hint.retryAfterSeconds, seconds == 900 ? 900 : null);
    }
    expect(failure.noRowsCommitted, isFalse);
      expect(failure.availableSlots, isNull);
      expect(failure.invalidSession, status == 401 || code == 'owner_mismatch');
      expect(failure.noteId, 'fixture');
      expect(failure.version, 4);
      expect(syncFailureMessage(failure), isNot(contains('charged')));
    }
  });

  test('confirmed quota refusal reports purchased capacity and remaining slots',
      () {
    for (final (count, text) in [
      (0, 'No slots'),
      (1, '1 slot'),
      (3, '3 slots')
    ]) {
      final failure = GatewayFailure.fromResponse(409, {
        'error': 'note_limit_reached',
        'limit': 173,
        'noRowsCommitted': true,
        'availableSlots': count,
      });
      expect(failure.noRowsCommitted, isTrue);
      expect(failure.availableSlots, count);
      final message = syncFailureMessage(failure);
      expect(message, contains('173 notes'));
      expect(message, contains('$text available'));
      expect(message, contains('saved in this browser'));
    }
  });

  test('ambiguous quota failures and invalid counts offer no smaller batch',
      () {
    for (final (proof, slots) in [
      (null, 1),
      (false, 1),
      ('true', 1),
      (true, -1),
      (true, 2.2),
      (true, '1'),
      (true, 11),
      (true, null),
    ]) {
      final failure = GatewayFailure.fromResponse(409, {
        'error': 'note_limit_reached',
        'limit': 10,
        'noRowsCommitted': proof,
        'availableSlots': slots,
      });
      expect(failure.noRowsCommitted, proof == true);
      expect(failure.availableSlots, isNull);
      expect(syncFailureMessage(failure), isNot(contains('slot')));
    }
  });
}
