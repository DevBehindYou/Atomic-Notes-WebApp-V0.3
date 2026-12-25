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

import 'browser_update_policy_cases.dart';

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
const _code = '0123456789abcdef0123456789abcdef';
const _formatted = ' 01234567-89ABCDEF 01234567-89abcdef ';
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

Future<void> _freezeNote(_Session session, BrowserOwnerContext context) async {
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
}

void main() {
  group('Browser Rewards', _existingRewardsCases);
  group('CT47 browser update policy', browserUpdatePolicyCases);
}

void _existingRewardsCases() {
  late _Session session;
  late List<({String url, _Options options})> calls;
  late Object result;
  late int status;
  late bool loseResponse;
  Completer<void>? hold;

  setUp(() {
    session = _Session();
    calls = [];
    status = 200;
    loseResponse = false;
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
        if (loseResponse) throw StateError('Response lost');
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

  test('redemption accepts only canonical codes and complete UTC receipts',
      () async {
    final owner = session.active!;
    await expectLater(
        session.redeemReward('$owner&owner=x', _code), throwsFormatException);
    for (final code in [
      '',
      'a' * 31,
      'a' * 33,
      _formatted,
      _code.toUpperCase(),
      '$_code\n',
      _code.replaceFirst('0', '０'),
      'g' * 32,
    ]) {
      await expectLater(
          session.redeemReward(owner, code), throwsFormatException);
    }
    expect(calls, isEmpty);
    for (final bad in [
      {'reward_id': _id.replaceFirst('-4', '-3')},
      {'receipt_id': null},
      {'coins': 0},
      {'coins': 101},
      {'coins': 1.5},
      {'claimed_at': '2027-02-31T19:30:00Z'},
      {'claimed_at': '2027-01-10T19:30:00+01:00'},
      {'code': _code},
    ]) {
      result = {..._receipt, ...bad};
      await expectLater(
          session.redeemReward(owner, _code), throwsFormatException);
    }
    result = {..._receipt, 'coins': 100};
    final first = await session.redeemReward(owner, _code);
    expect(first.rewardId, _id);
    expect(first.coins, 100);
    expect(await session.redeemReward(owner, _code), first);
    status = 502;
    result = {'error': _code, 'noteId': _code};
    await expectLater(
        session.redeemReward(owner, _code),
        throwsA(isA<GatewayFailure>()
            .having((e) => e.code, 'code', isNull)
            .having((e) => e.noteId, 'noteId', isNull)));
  });

  testWidgets(
      'lost redemption retries only the same POST, leaving storage and edits intact',
      (tester) async {
    final owner = session.active!;
    final context = BrowserOwnerContext(owner: owner, epoch: 1);
    late BrowserRecordBoundary raw;
    late Map<String, String> before;
    await tester.runAsync(() async {
      await _freezeNote(session, context);
      raw = await BrowserRecordBoundary.open(ProfileStore.databaseName(owner));
      before = await raw.readSnapshot();
    });
    addTearDown(raw.close);
    result = {'rewards': []};
    await _open(tester, session);
    final field = find.byType(TextField);
    await _wait(tester, field);
    final input = tester.widget<TextField>(field);
    expect(input.obscureText, isTrue);
    expect(input.autofillHints, isNull);
    expect(input.autocorrect, isFalse);
    expect(input.enableSuggestions, isFalse);
    expect(input.enableIMEPersonalizedLearning, isFalse);
    await tester.enterText(field, _code.replaceFirst('0', '０'));
    await tester.tap(find.text('Redeem'));
    await tester.pump();
    expect(find.textContaining('Enter 32'), findsOneWidget);
    expect(calls.single.options.method, 'GET');
    await tester.enterText(field, _formatted);
    result = {..._receipt, 'coins': 1};
    loseResponse = true;
    hold = Completer<void>();
    await tester.tap(find.text('Redeem'));
    await tester.pump();
    expect(input.controller!.text, isEmpty);
    expect(calls, hasLength(2));
    hold!.complete();
    await _wait(tester, find.text('Retry redemption'));
    expect(find.textContaining('confirmed for'), findsNothing);
    expect(find.textContaining(_code), findsNothing);
    await tester.runAsync(() async => expect(await raw.readSnapshot(), before));
    loseResponse = false;
    await tester.tap(find.text('Retry redemption'));
    await _wait(tester, find.text('Redemption confirmed for 1 coin.'));
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(calls, hasLength(3));
    for (final call in calls.skip(1)) {
      expect(call.url, '/api/browser/rewards/redeem?owner=$owner');
      final options = call.options;
      expect(options.method, 'POST');
      expect(options.credentials, 'same-origin');
      expect(options.mode, 'same-origin');
      expect(options.redirect, 'error');
      expect(options.cache, 'no-store');
      expect(options.headers.dartify(), {
        'Accept': 'application/json',
        'X-Atomic-Client': 'web',
        'Content-Type': 'application/json',
      });
      expect(options.body, '{"code":"$_code"}');
    }
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('Changes pending'), findsOneWidget);
    expect(session.pushes, hasLength(1));
    await tester.runAsync(() async => expect(await raw.readSnapshot(), before));
  });

  testWidgets('redemption errors clear input and never fall back to claim',
      (tester) async {
    await _open(tester, session);
    final field = find.byType(TextField);
    await _wait(tester, field);
    for (final (http, error, message) in [
      (400, 'invalid_request', 'Check the reward code and try again.'),
      (409, 'reward_unavailable', 'This code is unavailable.'),
      (403, 'operation_denied', 'Rewards are unavailable for this account.'),
    ]) {
      status = http;
      result = {'error': error, 'message': _code};
      await tester.enterText(field, _code);
      await tester.tap(find.text('Redeem'));
      await _wait(tester, find.text(message));
      expect(find.textContaining(_code), findsNothing);
      expect(find.textContaining('confirmed for'), findsNothing);
      expect(find.text('Retry redemption'), findsNothing);
      if (http != 403) {
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        expect(find.text('Welcome gift'), findsOneWidget);
      }
    }
    expect(field, findsNothing);
    expect(calls, hasLength(4));
    expect(calls.skip(1).map((call) => Uri.parse(call.url).path),
        everyElement('/api/browser/rewards/redeem'));
    expect(session.pushes, isEmpty);
  });

  for (final (http, error) in [
    (401, 'invalid_token'),
    (403, 'owner_mismatch')
  ]) {
    testWidgets('redemption closes the profile on $error', (tester) async {
      await _open(tester, session);
      final field = find.byType(TextField);
      await _wait(tester, field);
      status = http;
      result = {'error': error};
      hold = Completer<void>();
      await tester.enterText(field, _code);
      await tester.tap(find.text('Redeem'));
      await tester.pump();
      await tester.tap(find.text('Claim'));
      expect(calls, hasLength(2));
      hold!.complete();
      await _wait(tester, find.text('Sign in with Google'));
      expect(field, findsNothing);
      expect(find.text('Welcome gift'), findsNothing);
      expect(find.text('Retry redemption'), findsNothing);
      expect(session.pushes, isEmpty);
    });
  }

  testWidgets(
      'manual claim retries the same ID and leaves a frozen note untouched',
      (tester) async {
    // The ListView creates card controls lazily. Keep both reward cards and
    // the redemption form in the viewport while the confirmation banner grows.
    await tester.binding.setSurfaceSize(const Size(1000, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final owner = session.active!;
    final context = BrowserOwnerContext(owner: owner, epoch: 1);
    await tester.runAsync(() => _freezeNote(session, context));
    result = {
      'rewards': [
        _reward,
        {
          ..._reward,
          'id': newId(),
          'title': 'Another gift',
          'coins': 7,
          'ends_at': '2027-01-11T19:30:00.000Z',
        },
      ],
    };
    await _open(tester, session);
    await _wait(tester, find.text('Welcome gift'));
    expect(calls.single.options.method, 'GET');
    expect(find.text('Welcome · 5 coins'), findsOneWidget);
    expect(find.text('Ends 2027-01-10 19:30:00 UTC'), findsOneWidget);
    result = {..._receipt, 'coins': 10};
    final firstCard = find.ancestor(
        of: find.text('Welcome gift'), matching: find.byType(Card));
    final otherCard = find.ancestor(
        of: find.text('Another gift'), matching: find.byType(Card));
    await tester
        .tap(find.descendant(of: firstCard, matching: find.text('Claim')));
    await _wait(tester, find.text('Retry claim'));
    expect(
        tester
            .widget<IconButton>(find.byWidgetPredicate((widget) =>
                widget is IconButton && widget.tooltip == 'Refresh rewards'))
            .onPressed,
        isNull);
    expect(find.text('Reward code'), findsNothing);
    expect(
        tester
            .widget<FilledButton>(find.descendant(
                of: otherCard,
                matching: find.widgetWithText(FilledButton, 'Claim')))
            .onPressed,
        isNull);
    expect(calls, hasLength(2));
    result = _receipt;
    await tester.tap(find.text('Retry claim'));
    await _wait(tester, find.text('Claim confirmed for 5 coins.'));
    expect(find.text('Welcome gift'), findsNothing);
    expect(find.text('Claim'), findsOneWidget);
    expect(find.text('Reward code'), findsOneWidget);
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

  testWidgets('ending an uncertain claim retry restores manual refresh',
      (tester) async {
    await _open(tester, session);
    await _wait(tester, find.text('Claim'));
    loseResponse = true;
    await tester.tap(find.text('Claim'));
    await _wait(tester, find.text('Stop retrying'));
    loseResponse = false;
    result = {'rewards': []};
    await tester.tap(find.text('Stop retrying'));
    await tester.pump();
    expect(calls, hasLength(2));
    await tester.tap(find.byTooltip('Refresh rewards'));
    await _wait(tester, find.text('No rewards available right now.'));
    expect(calls, hasLength(3));
    expect(calls.last.options.method, 'GET');
    expect(find.textContaining('confirmed for'), findsNothing);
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
