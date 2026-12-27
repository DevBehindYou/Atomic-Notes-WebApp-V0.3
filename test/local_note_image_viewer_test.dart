import 'dart:convert';

import 'package:atomic_notes_webapp/platform/local_note_image_viewer.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// 1x1 PNG (portrait/square baseline) and valid 20x10 / 10x24 PNG bytes generated cleanly.
final Uint8List _sample1x1Png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

final Uint8List _invalidBytes = Uint8List.fromList(<int>[0, 1, 2, 3, 4, 5]);

void _setSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}

void main() {
  testWidgets(
      'viewer sizes safely, supports zoom/reset/double-tap, Escape, and semantic tap on Reset zoom',
      (tester) async {
    _setSize(tester, const Size(390, 844));
    final semantics = tester.ensureSemantics();
    try {
      var removed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () {
                    showDialog<void>(
                      context: context,
                      builder: (_) => LocalNoteImageViewer(
                        bytes: _sample1x1Png,
                        imageIndex: 1,
                        imageCount: 3,
                        onRemove: () => removed = true,
                      ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pumpAndSettle();

      expect(find.text('Image 1 of 3 · Fit'), findsOneWidget);
      expect(find.byTooltip('Close image'), findsOneWidget);
      expect(find.byTooltip('Zoom in'), findsOneWidget);
      expect(find.byTooltip('Zoom out'), findsOneWidget);

      // Zoom in updates header & pill label.
      await tester.tap(find.byTooltip('Zoom in'));
      await tester.pumpAndSettle();
      expect(find.text('Image 1 of 3 · 1.5×'), findsOneWidget);

      // Reset zoom exposes an explicit SemanticsAction.tap action.
      final resetNode =
          tester.getSemantics(find.bySemanticsLabel('Reset zoom'));
      expect(resetNode.flagsCollection.isButton, isTrue);
      expect(
          resetNode.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      tester.semantics.tap(find.semantics.byLabel('Reset zoom'));
      await tester.pumpAndSettle();
      expect(find.text('Image 1 of 3 · Fit'), findsOneWidget);

      // Double-tap zooms to 2×, second double-tap resets to Fit.
      await tester.tap(find.byType(InteractiveViewer));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byType(InteractiveViewer));
      await tester.pumpAndSettle();
      expect(find.text('Image 1 of 3 · 2×'), findsOneWidget);

      // Escape closes viewer without invoking onRemove.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Image 1 of 3 · 2×'), findsNothing);
      expect(removed, isFalse);

      // Reopen and click Remove image -> closes viewer and requests removal.
      await tester.tap(find.text('Open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Remove image'));
      await tester.pumpAndSettle();
      expect(find.byType(LocalNoteImageViewer), findsNothing);
      expect(removed, isTrue);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets(
      'viewer handles invalid bytes gracefully and releases image cache',
      (tester) async {
    _setSize(tester, const Size(1280, 800));
    final cache = PaintingBinding.instance.imageCache;
    cache.clear();
    await tester.pumpWidget(
      MaterialApp(
        home: LocalNoteImageViewer(bytes: _invalidBytes),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Image could not be displayed.'), findsOneWidget);

    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();
    expect(cache.currentSize, 0);
  });
}
