@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:atomic_notes_webapp/api/browser_sync.dart';
import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/database/note.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/browser_workspace_web.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

@JS('fetch')
external JSFunction get _fetch;
@JS('fetch')
external set _fetch(JSFunction handler);

@JS('Response')
extension type _Response._(JSObject _) implements JSObject {
  external _Response(JSString body, JSObject options);
}

extension type _Options(JSObject _) implements JSObject {
  external String get method;
  external String get credentials;
  external String get mode;
  external String get cache;
  external String get redirect;
  external JSObject get headers;
  external String? get body;
}

const _id = '51111111-1111-4111-8111-111111111111';
const _time = '2027-01-10T19:30:00.000Z';
const _reward = {
  'id': _id,
  'kind': 'welcome',
  'title': 'Welcome gift',
  'coins': 5,
  'ends_at': _time,
};
const _list = {
  'rewards': [_reward]
};
const _receipt = {
  'reward_id': _id,
  'receipt_id': '22222222-2222-4222-a222-222222222222',
  'claimed_at': _time,
  'coins': 5,
};

class _Session extends GatewayClient {
  String? active = newId();
  final pushes = <String>[];

  @override
  Future<String?> owner() async => active;

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) async =>
      {'rows': [], 'nextCursor': after, 'hasMore': false};

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    pushes.add(immutableEnvelope);
    throw const GatewayFailure(409, 'insufficient_energy');
  }
}

Future<void> _wait(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 60; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty) return;
  }
  expect(finder, findsOneWidget);
}

Future<void> _open(WidgetTester tester, _Session session) async {
  await tester.pumpWidget(browserWorkspace(gateway: session));
  await _wait(tester, find.byTooltip('Account menu'));
  await tester.tap(find.byTooltip('Account menu'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Rewards'));
  await tester.pump();
}

void main() {
  late _Session session;
  late List<({String url, _Options options})> calls;
  late Object result;
  late int status;
  Completer<void>? hold;

  setUp(() {
    session = _Session();
    calls = [];
    status = 200;
    result = _list;
    hold = null;
    final original = _fetch;
    addTearDown(() => _fetch = original);
    _fetch = ((JSString url, _Options options) {
      calls.add((url: url.toDart, options: options));
      final response = _Response(
          jsonEncode(result).toJS, {'status': status}.jsify()! as JSObject);
      return Future<_Response>.value(response).then((value) async {
        if (hold != null) await hold!.future;
        return value;
      }).toJS;
    }).toJS;
  });

  test(
      'same-origin list and immutable claim replay send only owner and reward ID',
      () async {
    final owner = session.active!;
    for (final kind in RewardKind.values) {
      result = {
        'rewards': [
          {..._reward, 'kind': kind.name}
        ]
      };
      expect((await session.listRewards(owner)).single.kind, kind);
    }
    result = _receipt;
    final first = await session.claimReward(owner, _id);
    expect(first.receiptId, _receipt['receipt_id']);
    expect(await session.claimReward(owner, _id), first);
    expect(calls, hasLength(7));
    for (final (index, call) in calls.indexed) {
      final claim = index >= 5;
      expect(call.url,
          '/api/browser/rewards${claim ? "/claim" : ""}?owner=$owner');
      final options = call.options;
      expect(options.method, claim ? 'POST' : 'GET');
      expect(options.credentials, 'same-origin');
      expect(options.mode, 'same-origin');
      expect(options.redirect, 'error');
      expect(options.cache, 'no-store');
      expect(options.headers.dartify(), {
        'Accept': 'application/json',
        if (claim) 'X-Atomic-Client': 'web',
        if (claim) 'Content-Type': 'application/json',
      });
      expect(options.body, claim ? '{"reward_id":"$_id"}' : null);
    }
  });

  test(
      'invalid inputs never dispatch and malformed rewards and receipts fail closed',
      () async {
    final owner = session.active!;
    await expectLater(session.listRewards(''), throwsFormatException);
    await expectLater(
        session.claimReward('$owner&owner=x', _id), throwsFormatException);
    await expectLater(session.claimReward(owner, 'bad'), throwsFormatException);
    expect(calls, isEmpty);
    for (final bad in [
      {'id': _id.replaceFirst('-4', '-3')},
      {'kind': 'other'},
      {'title': ''},
      {'title': 'Fake\u202e claim'},
      {'title': 'Gift\nClaim'},
      {'title': 'a' * 81},
      {'coins': 0},
      {'coins': 101},
      {'coins': 1.5},
      {'ends_at': '2027-02-31T19:30:00Z'},
      {'ends_at': '2027-01-10T19:30:00+01:00'},
      {'ends_at': '2027-01-10T19:30:00'},
    ]) {
      result = {
        'rewards': [
          {..._reward, ...bad}
        ]
      };
      await expectLater(session.listRewards(owner), throwsFormatException);
    }
    result = {
      'rewards': [_reward, _reward]
    };
    await expectLater(session.listRewards(owner), throwsFormatException);
    for (final bad in [
      {'reward_id': newId()},
      {'receipt_id': 'bad'},
      {'coins': -1},
      {'claimed_at': 'invalid'},
    ]) {
      result = {..._receipt, ...bad};
      await expectLater(session.claimReward(owner, _id), throwsFormatException);
    }
  });

  testWidgets(
      'manual claim retries the same ID and leaves a frozen note untouched',
      (tester) async {
    final owner = session.active!;
    final context = BrowserOwnerContext(owner: owner, epoch: 1);
    await tester.runAsync(() async {
      final store = await ProfileStore.open(context);
      try {
        await store.commit(await store.read(), [
          ProfileNote(
              id: newId(),
              title: 'Pending',
              dirty: true,
              createdAt: _time,
              updatedAt: _time),
        ]);
        await expectLater(
            BrowserSync(session, store).run(), throwsA(isA<GatewayFailure>()));
      } finally {
        store.close();
      }
    });
    await _open(tester, session);
    await _wait(tester, find.text('Welcome gift'));
    expect(calls.single.options.method, 'GET');
    expect(find.text('Welcome · 5 coins'), findsOneWidget);
    expect(find.text('Ends 2027-01-10 19:30:00 UTC'), findsOneWidget);
    result = {..._receipt, 'coins': 10};
    await tester.tap(find.text('Claim'));
    await _wait(tester, find.text('Retry claim'));
    expect(calls, hasLength(2));
    result = _receipt;
    await tester.tap(find.text('Retry claim'));
    await _wait(tester, find.text('Claim confirmed for 5 coins.'));
    expect(find.text('Claim'), findsNothing);
    expect(calls, hasLength(3));
    expect(calls[1].options.body, calls[2].options.body);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('Changes pending'), findsOneWidget);
    await tester.runAsync(() async {
      final store = await ProfileStore.open(context);
      try {
        expect((await store.read()).push!.envelope.wireJson,
            session.pushes.single);
      } finally {
        store.close();
      }
    });
  });

  testWidgets(
      'no startup requests, denial and unavailability never show credit',
      (tester) async {
    session.active = null;
    await tester.pumpWidget(browserWorkspace(gateway: session));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Account menu'), findsNothing);
    expect(calls, isEmpty);
    await tester.pumpWidget(const SizedBox());
    session.active = newId();
    await _open(tester, session);
    await _wait(tester, find.text('Claim'));
    status = 409;
    result = {'error': 'reward_unavailable'};
    await tester.tap(find.text('Claim'));
    await _wait(tester, find.text('This reward is no longer available.'));
    expect(find.text('Claim'), findsNothing);
    status = 403;
    result = {'error': 'operation_denied'};
    await tester.tap(find.byTooltip('Refresh rewards'));
    await _wait(tester, find.text('Rewards are unavailable for this account.'));
    expect(find.textContaining('Claim confirmed'), findsNothing);
    status = 401;
    await tester.tap(find.byTooltip('Refresh rewards'));
    await _wait(tester, find.text('Sign in with Google'));
    expect(find.text('Welcome gift'), findsNothing);
  });

  testWidgets('owner mismatch closes profile and prevents a second claim',
      (tester) async {
    await _open(tester, session);
    await _wait(tester, find.text('Claim'));
    status = 403;
    result = {'error': 'owner_mismatch'};
    hold = Completer<void>();
    await tester.tap(find.text('Claim'));
    await tester.pump();
    await tester.tap(find.text('Claim'));
    expect(calls, hasLength(2));
    hold!.complete();
    await _wait(tester, find.text('Sign in with Google'));
    expect(find.text('Welcome gift'), findsNothing);
  });
}
