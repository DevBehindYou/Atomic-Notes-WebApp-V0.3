@TestOn('browser')
library;

import 'dart:convert';

import 'package:atomic_notes_webapp/api/gateway_client.dart';
import 'package:atomic_notes_webapp/database/note.dart';
import 'package:atomic_notes_webapp/platform/browser_workspace_web.dart';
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

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var attempt = 0; attempt < 60; attempt++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(milliseconds: 100));
    if (finder.evaluate().isNotEmpty) return;
  }
  expect(finder, findsOneWidget);
}

void main() {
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
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'Mixed case');
    await tester.enterText(
        find.byType(TextField).at(1), 'Saved on this device');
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
}
