@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:atomic_notes_webapp/api/browser_update_policy.dart';
import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/platform/browser_rewards_view.dart';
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

extension type _Request(JSObject _) implements JSObject {
  external String? get body;
}

@JS('localStorage.getItem')
external String? _read(String key);

@JS('localStorage.setItem')
external void _write(String key, String value);

@JS('localStorage.removeItem')
external void _remove(String key);

const _bucketKey = 'atomic-notes.update-policy.bucket';
const _destination = 'https://atomic-notes-webapp-staging.vercel.app/';
const _requiredCopy =
    'Update to use new rewards. Notes and recovery remain available.';
const _id = '51111111-1111-4111-8111-111111111111';
const _owner = '11111111-1111-4111-8111-111111111111';
const _otherOwner = '22222222-2222-4222-8222-222222222222';
const _code = '0123456789abcdef0123456789abcdef';
const _time = '2027-01-10T19:30:00.000Z';
const _policy = BrowserUpdatePolicy(releaseVersion: '2.03.9');
const _current = {'status': 'current'};
const _required = {
  'status': 'required',
  'release_version': '2.4.0',
  'download_url': _destination,
};
const _rewards = {
  'rewards': [
    {
      'id': _id,
      'title': 'Welcome gift',
      'kind': 'welcome',
      'coins': 5,
      'ends_at': _time
    },
  ],
};
const _receipt = {
  'reward_id': _id,
  'receipt_id': _otherOwner,
  'coins': 5,
  'claimed_at': _time,
};

Future<void> _wait(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 40 && finder.evaluate().isEmpty; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(finder, findsOneWidget);
}

void browserUpdatePolicyCases() {
  final gateway = GatewayClient();
  late Object result;
  late int status;
  late bool offline;
  late List<(Uri, Map<Object?, Object?>)> requests;
  late List<(Uri, String)> submissions;
  late bool loseReceipt;
  Completer<void>? hold;

  setUp(() {
    result = _current;
    status = 200;
    offline = false;
    requests = [];
    submissions = [];
    loseReceipt = false;
    hold = null;
    final originalFetch = _fetch;
    final originalBucket = _read(_bucketKey);
    _remove(_bucketKey);
    addTearDown(() {
      _fetch = originalFetch;
      if (originalBucket == null) {
        _remove(_bucketKey);
      } else {
        _write(_bucketKey, originalBucket);
      }
    });
    _fetch = ((JSString input, _Request options) {
      JSPromise<_Response> reply(Object json, int code) =>
          Future.value(_Response(
                  jsonEncode(json).toJS, {'status': code}.jsify()! as JSObject))
              .toJS;
      final uri = Uri.parse(input.toDart);
      if (uri.path == '/api/browser/rewards') return reply(_rewards, 200);
      if (uri.path == '/api/browser/rewards/claim' ||
          uri.path == '/api/browser/rewards/redeem') {
        submissions.add((uri, options.body!));
        return loseReceipt ? reply({}, 503) : reply(_receipt, 200);
      }
      requests.add((uri, options.dartify()! as Map));
      final pending = hold;
      final failure = offline;
      final response = _Response(
          jsonEncode(result).toJS, {'status': status}.jsify()! as JSObject);
      return Future<_Response>.value(response).then((value) async {
        if (pending != null) await pending.future;
        if (failure) throw StateError('Offline');
        return value;
      }).toJS;
    }).toJS;
  });

  Future<void> open(WidgetTester tester, {String owner = _owner}) async {
    await tester.pumpWidget(MaterialApp(
      home: BrowserRewardsView(
        gateway: gateway,
        owner: owner,
        onBack: () {},
        onSessionChanged: () {},
        updatePolicy: _policy,
      ),
    ));
    await _wait(tester, find.text('Claim'));
  }

  Finder button(String name) => find.widgetWithText(FilledButton, name);
  VoidCallback? action(WidgetTester tester, String name) =>
      tester.widget<FilledButton>(button(name)).onPressed;

  test('only valid opt-in sends the anonymous request and persists the bucket',
      () async {
    for (final version in ['', '2.3', '2.3.4+1', '2.3.4\n', ' 2.3.4']) {
      expect(
          await BrowserUpdatePolicy(releaseVersion: version).check(), isNull);
    }
    expect(requests, isEmpty);
    expect(_read(_bucketKey), isNull);
    _write(_bucketKey, '100');
    result = _required;
    expect(await _policy.check(),
        (required: true, version: '2.4.0', destination: _destination));
    final bucket = _read(_bucketKey)!;
    expect(int.parse(bucket), inInclusiveRange(0, 99));
    expect(await const BrowserUpdatePolicy(releaseVersion: '2.03.9').check(),
        isNotNull);
    expect(requests, hasLength(2));
    for (final (uri, options) in requests) {
      expect(uri.path, '/api/public/update-policy');
      expect(uri.hasAuthority, isFalse);
      expect(uri.queryParameters,
          {'platform': 'web', 'client_version': '2.03.9', 'bucket': bucket});
      expect(options['method'], 'GET');
      expect(options['credentials'], 'omit');
      expect(options['cache'], 'no-store');
      expect(options['mode'], 'same-origin');
      expect(options['redirect'], 'error');
      expect(options['referrerPolicy'], 'no-referrer');
      expect(options['headers'], {'Accept': 'application/json'});
      expect(options.containsKey('body'), isFalse);
      expect(options['signal'], isNotNull);
    }
  });

  test('unexpected, stale, oversized and non-200 decisions never gate',
      () async {
    for (final invalid in [
      _current,
      {..._required, 'status': 'blocked'},
      {..._required, 'release_version': '2.03.9'},
      {..._required, 'release_version': '2.3.8'},
      {..._required, 'release_version': 240},
      {..._required, 'download_url': '${_destination}extra'},
      {..._required, 'download_url': 'https://example.com/'},
      {..._required, 'extra': true},
      ' ' * 2048,
    ]) {
      result = invalid;
      expect(await _policy.check(), isNull, reason: '$invalid');
    }
    result = _required;
    status = 503;
    expect(await _policy.check(), isNull);
  });

  for (final redeem in [false, true]) {
    testWidgets(
        'required gates new ${redeem ? 'redemptions' : 'claims'}; '
        'same receipt retries skip admission and failure releases the gate',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await open(tester);
      expect(requests, isEmpty);
      final actionName = redeem ? 'Redeem' : 'Claim';
      final exact = (
        Uri.parse(
            '/api/browser/rewards/${redeem ? 'redeem' : 'claim'}?owner=$_owner'),
        jsonEncode(redeem ? {'code': _code} : {'reward_id': _id}),
      );
      Future<void> submit() async {
        if (redeem) await tester.enterText(find.byType(TextField), _code);
        await tester.tap(button(actionName));
      }

      loseReceipt = true;
      await submit();
      final retry = button(redeem ? 'Retry redemption' : 'Retry claim');
      await _wait(tester, retry);
      expect(submissions, [exact]);
      expect(requests, hasLength(1));

      result = _required;
      await tester.tap(retry);
      await tester.pump();
      await _wait(tester, retry);
      expect(submissions, [exact, exact]);
      expect(requests, hasLength(1));
      await tester.tap(find.text(redeem ? 'Discard code' : 'Stop retrying'));
      await tester.pump();

      loseReceipt = false;
      await submit();
      await _wait(tester, find.text(_requiredCopy));
      expect(requests, hasLength(2));
      expect(submissions, [exact, exact]);
      expect(action(tester, 'Claim'), isNull);
      expect(action(tester, 'Redeem'), isNull);
      expect(find.text(_destination), findsOneWidget);

      offline = true;
      await tester.tap(find.text('Recheck update'));
      await tester.pump();
      await _wait(tester, button('Redeem'));
      expect(find.text(_requiredCopy), findsNothing);
      expect(action(tester, actionName), isNotNull);
      expect(submissions, [exact, exact]);
      await submit();
      await _wait(tester, find.textContaining('confirmed for 5 coins.'));
      expect(submissions, [exact, exact, exact]);
      expect(requests, hasLength(4));
    });
  }

  testWidgets('optional remains visible alongside the action result',
      (tester) async {
    await open(tester);
    result = {..._required, 'status': 'optional'};
    await tester.tap(button('Claim'));
    await _wait(tester, find.text('Claim confirmed for 5 coins.'));
    expect(find.text('Version 2.4.0 available'), findsOneWidget);
    expect(find.text(_destination), findsOneWidget);
    expect(find.text(_requiredCopy), findsNothing);
    expect(action(tester, 'Redeem'), isNotNull);
  });

  testWidgets('current releases a required policy without sending a submission',
      (tester) async {
    await open(tester);
    result = _required;
    await tester.tap(button('Claim'));
    await _wait(tester, find.text(_requiredCopy));
    result = _current;
    await tester.tap(find.text('Recheck update'));
    await tester.pump();
    await _wait(tester, button('Redeem'));
    expect(action(tester, 'Claim'), isNotNull);
    expect(find.text(_requiredCopy), findsNothing);
    expect(submissions, isEmpty);
  });

  testWidgets('a pending policy serializes admission and cannot cross owners',
      (tester) async {
    await open(tester);
    hold = Completer<void>();
    final staleAction = action(tester, 'Claim')!;
    staleAction();
    staleAction();
    expect(requests, hasLength(1));
    await open(tester, owner: _otherOwner);
    hold!.complete();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    expect(submissions, isEmpty);
    hold = null;
    await tester.tap(button('Claim'));
    await _wait(tester, find.text('Claim confirmed for 5 coins.'));
    expect(submissions.single.$1.queryParameters, {'owner': _otherOwner});
    expect(requests, hasLength(2));
  });

  testWidgets('leaving during policy admission prevents the submission',
      (tester) async {
    await open(tester);
    hold = Completer<void>();
    await tester.tap(button('Claim'));
    await tester.tap(find.byType(BackButton));
    hold!.complete();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    expect(requests, hasLength(1));
    expect(submissions, isEmpty);
  });

  testWidgets('a lifecycle transition invalidates pending admission',
      (tester) async {
    await open(tester);
    hold = Completer<void>();
    await tester.tap(button('Claim'));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    hold!.complete();
    await tester.pump();
    await _wait(tester, button('Redeem'));
    expect(submissions, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    hold = null;
    await tester.tap(button('Claim'));
    await _wait(tester, find.text('Claim confirmed for 5 coins.'));
    expect(submissions, hasLength(1));
    expect(requests, hasLength(2));
  });
}
