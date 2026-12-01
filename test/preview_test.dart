import 'package:atomic_notes_webapp/main.dart' as app;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('preview is informational and has no editable routes', (tester) async {
    await app.main();
    await tester.pumpAndSettle();
    expect(find.text('WEBAPP IN DEVELOPMENT'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(ElevatedButton), findsNothing);
    final material = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(material.routes, isEmpty);
    expect(material.onGenerateRoute, isNull);
    expect(tester.takeException(), isNull);
  });
}
