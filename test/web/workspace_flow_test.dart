@TestOn('browser')
library;

import 'dart:convert';

import 'package:atomic_notes_webapp/api/browser_sync.dart';
import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/database/note.dart';
import 'package:atomic_notes_webapp/database/profile_store.dart';
import 'package:atomic_notes_webapp/platform/browser_record_boundary.dart';
import 'package:atomic_notes_webapp/platform/browser_workspace_web.dart';
import 'package:atomic_notes_webapp/theme/app_tokens.dart';
import 'package:atomic_notes_webapp/theme/editorial.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Gateway extends GatewayClient {
  String? activeOwner;
  bool beganLogin = false;
  final id = newId();
  final sent = <Map<String, dynamic>>[];

  @override
  Future<String?> owner() async => activeOwner;

  @override
  Future<void> beginLogin() async => beganLogin = true;

  @override
  Future<Map<String, dynamic>> pull(String owner, int after) async {
    expect(owner, id);
    return {'rows': [], 'nextCursor': after, 'hasMore': false};
  }

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    expect(owner, id);
    final data = jsonDecode(immutableEnvelope) as Map<String, dynamic>;
    final row = (data['rows'] as List).single as Map<String, dynamic>;
    sent.add(row);
    return (
      status: 200,
      data: {
        'ok': true,
        'results': [
          {
            'id': row['id'],
            'ok': true,
            'version': 1,
            'updated_at': '2026-12-15T08:05:00.000Z',
          },
        ],
      },
    );
  }

  @override
  Future<void> logout(String owner) async {
    expect(owner, id);
    activeOwner = null;
  }
}

// The daily grant belongs to the server. The browser sees only a refusal
// or a standard receipt, never a grant amount or a wallet balance.
class _EnergyGateway extends _Gateway {
  static const cost = 5;
  int balance = 0;
  final attempts = <String>[];

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    expect(owner, id);
    attempts.add(immutableEnvelope);
    final envelope = jsonDecode(immutableEnvelope) as Map;
    expect(envelope.keys, unorderedEquals(['requestId', 'mode', 'rows']));
    expect(envelope['mode'], 'standard');
    if (balance < cost) throw const GatewayFailure(409, 'insufficient_energy');
    final receipt = await super.push(owner, immutableEnvelope);
    balance -= cost;
    return (
      status: receipt.status,
      data: {...receipt.data, 'charged': cost, 'refunded': 0},
    );
  }
}

Future<void> _saveDraft(ProfileStore store, String title) async {
  const time = '2026-12-15T08:05:00.000Z';
  await store.commit(await store.read(), [
    ProfileNote(
        id: newId(),
        title: title,
        body: 'Local draft',
        dirty: true,
        createdAt: time,
        updatedAt: time),
  ]);
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var attempt = 0; attempt < 60; attempt++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty) return;
  }
  expect(finder, findsOneWidget);
}

class _CooldownGateway extends _Gateway {
  final attempts = <String>[];

  @override
  Future<PushReceipt> push(String owner, String immutableEnvelope) async {
    attempts.add(immutableEnvelope);
    if (attempts.length == 1) {
      throw const GatewayFailure(429, 'sync_cooldown', retryAfterSeconds: 300);
    }
    return super.push(owner, immutableEnvelope);
  }
}

void main() {
  testWidgets(
      'cooldown blocks duplicate upload but preserves manual replay after reload',
      (tester) async {
    final gateway = _CooldownGateway();
    gateway.activeOwner = gateway.id;
    await tester.runAsync(() async {
      final store = await ProfileStore.open(
          BrowserOwnerContext(owner: gateway.id, epoch: 1));
      try {
        await _saveDraft(store, 'Cooling down');
      } finally {
        store.close();
      }
    });
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('Cooling down'));
    await tester.tap(find.text('Sync'));
    await _waitFor(tester, find.textContaining('Sync is on cooldown.'));
    await tester.tap(find.text('Sync'));
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byType(LinearProgressIndicator).evaluate().isEmpty) break;
    }
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(gateway.attempts, hasLength(1));
    expect(find.text('Changes pending'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('Cooling down'));
    expect(gateway.attempts, hasLength(1));
    await tester.tap(find.text('Sync'));
    await _waitFor(tester, find.text('Notes are up to date.'));
    expect(gateway.attempts, hasLength(2));
    expect(gateway.attempts.first, gateway.attempts.last);
  });

  test('CT34 replays the same pending push across grants of 20, 21, then 20',
      () async {
    final gateway = _EnergyGateway();
    final owner = BrowserOwnerContext(owner: gateway.id, epoch: 1);
    var store = await ProfileStore.open(owner);
    addTearDown(() => store.close());
    for (final grant in [20, 21, 20]) {
      await _saveDraft(store, 'Draft ${gateway.sent.length}');
      await expectLater(
          BrowserSync(gateway, store).run(),
          throwsA(isA<GatewayFailure>()
              .having((e) => e.code, 'code', 'insufficient_energy')));
      final frozen = (await store.read()).push!.envelope.wireJson;
      expect(gateway.attempts.last, frozen);
      store.close();

      gateway.balance += grant;
      store = await ProfileStore.open(owner);
      expect(await BrowserSync(gateway, store).run(), SyncResult.current);
      expect(gateway.attempts.last, frozen);
      final saved = await store.read();
      expect(saved.push, isNull);
      expect(saved.notes.values.every((note) => !note.dirty), isTrue);
      // Model three other standard syncs between daily grants.
      gateway.balance -= 3 * _EnergyGateway.cost;
    }
    expect(gateway.balance, 1);
    expect(gateway.attempts, hasLength(6));
    expect(gateway.sent.map((row) => row['title']),
        ['Draft 0', 'Draft 1', 'Draft 2']);
  });

  testWidgets('insufficient energy explains the pending draft and allows retry',
      (tester) async {
    final gateway = _EnergyGateway();
    gateway.activeOwner = gateway.id;
    await tester.runAsync(() async {
      final store = await ProfileStore.open(
          BrowserOwnerContext(owner: gateway.id, epoch: 1));
      try {
        await _saveDraft(store, 'Waiting for energy');
      } finally {
        store.close();
      }
    });
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('Waiting for energy'));
    await tester.tap(find.text('Sync'));
    await _waitFor(tester, find.textContaining('Not enough energy'));
    expect(find.text('Changes pending'), findsOneWidget);
    final pending = gateway.attempts.single;
    gateway.balance = _EnergyGateway.cost;
    await tester.tap(find.text('Sync'));
    await _waitFor(tester, find.text('Notes are up to date.'));
    expect(gateway.attempts, [pending, pending]);
    expect(find.text('Changes pending'), findsNothing);
  });

  testWidgets('sign in entry, save local note, reopen, sync and sign out',
      (tester) async {
    final gateway = _Gateway();
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('Sign in with Google'));
    await tester.tap(find.text('Sign in with Google'));
    await tester.pumpAndSettle();
    expect(gateway.beganLogin, isTrue);

    // Model returning from Google with an authenticated same-origin session.
    gateway.activeOwner = gateway.id;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('New note'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New note'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.widgetWithText(TextField, 'Title'), 'Mixed case');
    await tester.enterText(
        find.widgetWithText(TextField, 'Body'), 'Saved on this device');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await _waitFor(tester, find.text('Changes pending'));
    expect(gateway.sent, isEmpty);

    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('Mixed case'));
    await tester.tap(find.text('Sync'));
    await _waitFor(tester, find.text('Notes are up to date.'));
    expect(gateway.sent.single['title'], 'Mixed case');
    expect(gateway.sent.single['body'], 'Saved on this device');

    await tester.tap(find.byTooltip('Account menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign out'));
    await _waitFor(tester, find.text('Sign in with Google'));
    expect(find.text('Mixed case'), findsNothing);
  });

  testWidgets('editorial workspace fits a narrow viewport with large text',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 568);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final gateway = _Gateway();
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('Sign in with Google'));
    await tester.pumpAndSettle();
    expect(find.byType(EditorialWorkspaceTitle), findsOneWidget);
    expect(find.byType(EditorialModule), findsOneWidget);
    final context = tester.element(find.byType(Scaffold));
    expect(Theme.of(context).scaffoldBackgroundColor, AppColors.paper);
    expect(tester.takeException(), isNull);

    gateway.activeOwner = gateway.id;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(browserWorkspace(gateway: gateway));
    await _waitFor(tester, find.text('New note'));
    await tester.pumpAndSettle();
    expect(find.byType(SectionHeader), findsOneWidget);
    expect(find.byTooltip('Account menu').hitTestable(), findsOneWidget);
    expect(find.text('Sync').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
