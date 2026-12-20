import 'dart:async';

import 'package:atomic_notes_webapp/api/gateway_failure.dart';
import 'package:atomic_notes_webapp/platform/sync_feedback.dart';
import 'package:atomic_notes_webapp/platform/upload_cooldown.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const standard = '{"mode":"standard"}';
  const instant = '{"mode":"instant"}';
  const refusal = GatewayFailure(429, 'sync_cooldown', retryAfterSeconds: 60);
  final paused = throwsA(isA<UploadPaused>());
  late DateTime now;
  late UploadCooldown session;
  late int attempts;

  Future<int> send({String wire = standard, GatewayFailure? failure}) =>
      session.send('a', wire, () async {
        attempts++;
        if (failure != null) throw failure;
        return attempts;
      });

  setUp(() {
    now = DateTime.utc(2026, 12, 31, 23, 59, 30, 500);
    session = UploadCooldown('a', now: () => now);
    attempts = 0;
  });

  test('early clicks never send or extend the deadline, expiry is manual',
      () async {
    final deadline = now.add(const Duration(minutes: 1));
    await expectLater(send(failure: refusal), paused);
    expect(session.retryAt, deadline);
    await expectLater(send(), paused);
    now = deadline.subtract(const Duration(microseconds: 1));
    await expectLater(send(), paused);
    expect(session.retryAt, deadline);
    expect(attempts, 1);
    now = deadline;
    expect(session.retryAt, isNull);
    expect(attempts, 1);
    expect(await send(), 2);
  });

  test('local retry time rounds forward across midnight and preserves seconds',
      () {
    final midnight = DateTime(2027, 1, 1).toUtc();
    final message = uploadCooldownMessage(
        midnight.subtract(const Duration(milliseconds: 400)));
    expect(message, contains('2027-01-01 00:00:00 local time'));
    expect(message, contains('No energy was charged'));
    expect(message, contains('saved in this browser'));
    expect(uploadCooldownMessage(midnight.add(const Duration(seconds: 1))),
        contains('2027-01-01 00:00:01 local time'));
  });

  test('unconfirmed and malformed hints pass through without a lock', () async {
    for (final failure in [
      for (final hint in [null, false, '60', 1.5, -1, 0, 604801])
        GatewayFailure.fromResponse(
            429, {'error': 'sync_cooldown', 'retry_after_seconds': hint}),
      const GatewayFailure(429, 'sync_cooldown', retryAfterSeconds: 0),
      const GatewayFailure(429, 'sync_cooldown', retryAfterSeconds: 604801),
      const GatewayFailure(409, 'sync_cooldown', retryAfterSeconds: 60),
      const GatewayFailure(429, 'quota_refusal_rate_limited',
          retryAfterSeconds: 60),
      const GatewayFailure(401, 'owner_mismatch'),
    ]) {
      await expectLater(send(failure: failure), throwsA(same(failure)));
      expect(session.retryAt, isNull);
    }
    final before = attempts;
    expect(await send(), before + 1);
  });

  test('instant replays neither create nor consume a standard wait', () async {
    await expectLater(
        send(wire: instant, failure: refusal), throwsA(same(refusal)));
    expect(session.retryAt, isNull);
    await expectLater(send(failure: refusal), paused);
    expect(await send(wire: instant), 3);
    await expectLater(send(), paused);
    expect(attempts, 3);
  });

  test('a different owner or a reopened session starts without a wait',
      () async {
    await expectLater(send(failure: refusal), paused);
    await expectLater(
        session.send('b', standard, () async => ++attempts),
        throwsA(isA<GatewayFailure>().having(
            (failure) => failure.invalidSession, 'invalid session', true)));
    expect(attempts, 1);
    final other = UploadCooldown('b', now: () => now);
    expect(other.retryAt, isNull);
    expect(await other.send('b', standard, () async => ++attempts), 2);
    session = UploadCooldown('a', now: () => now);
    expect(session.retryAt, isNull);
    expect(await send(), 3);
  });

  test('a late response only affects the profile that issued the upload',
      () async {
    final old = session;
    final response = Completer<int>();
    final pending = old.send('a', standard, () => response.future);
    session = UploadCooldown('a', now: () => now);
    now = now.add(const Duration(seconds: 5));
    response.completeError(GatewayFailure.fromResponse(
        429, {'error': 'sync_cooldown', 'retry_after_seconds': 604800}));
    await expectLater(pending, paused);
    expect(old.retryAt, now.add(const Duration(days: 7)));
    expect(session.retryAt, isNull);
    expect(await send(), 1);
  });
}
