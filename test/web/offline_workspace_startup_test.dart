@TestOn('browser')
library;

import 'dart:js_interop';

import 'package:atomic_notes_webapp/platform/local_notes_store_web.dart';
import 'package:atomic_notes_webapp/platform/local_workspace_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

@JS('eval')
external JSPromise<JSAny?> _evalPromise(JSString code);

Future<void> _deleteDb(String name) async {
  await _evalPromise(
    'new Promise((ok, fail)=>{const req=indexedDB.deleteDatabase("$name");req.onsuccess=ok;req.onerror=req.onblocked=fail;})'
        .toJS,
  ).toDart;
}

Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var attempt = 0; attempt < 60; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));
    if (finder.evaluate().isNotEmpty) return;
  }
  expect(finder, findsOneWidget);
}

void main() {
  tearDown(() async {
    await _deleteDb(LocalProfileNotesStore.localDatabaseName);
  });

  testWidgets('LocalWorkspaceApp creates and reloads a note in IndexedDB',
      (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(const LocalWorkspaceApp());
    await _waitFor(tester, find.text('No local notes yet.'));

    await tester.tap(find.widgetWithText(ElevatedButton, 'Text note'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Title'),
      'Browser persisted note',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Body'),
      'Saved directly to IndexedDB',
    );
    await tester.tap(find.widgetWithText(ElevatedButton, 'Save'));
    await _waitFor(tester, find.text('Saved in this browser.'));

    // Unmount and remount to simulate fresh page open against same IndexedDB.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(const LocalWorkspaceApp());
    await _waitFor(tester, find.text('Browser persisted note'));
    expect(tester.takeException(), isNull);
  });
}
