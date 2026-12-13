import 'dart:convert';

import 'package:atomic_notes_webapp/api/sync_envelope.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixtures/sync_envelope_vectors.dart';

void main() {
  final vector = (jsonDecode(syncEnvelopeVectorsJson) as List).first as Map;
  final original =
      Map<String, dynamic>.from((vector['rows'] as List).single as Map);
  final request = vector['requestId'] as String;

  for (final path in ['standard', 'instant', 'logout']) {
    Future<SyncEnvelope> prepare(Map<String, dynamic> row) => path == 'logout'
        ? SyncEnvelope.prepareLogout(
            attemptId: '00000000-0000-4000-8000-000000000004',
            requestId: request,
            rows: [row],
          )
        : SyncEnvelope.prepare(
            requestId: request,
            mode: SyncEnvelopeMode.values.byName(path),
            rows: [row],
          );

    test('$path distinguishes omitted, cleared and important notes', () async {
      final legacy = await prepare(original);
      expect(legacy.rows.single.containsKey('important'), isFalse);
      final hashes = {legacy.fingerprint};
      for (final flag in [false, true]) {
        final row = {...original, 'important': flag};
        final pending = prepare(row);
        row['important'] = !flag;
        final operation = await pending;
        final expected = legacy.wireJson.replaceFirst(
          '"pinned":false,"deleted":',
          '"pinned":false,"important":$flag,"deleted":',
        );
        expect(operation.wireJson, expected);
        expect(operation.wireBytes, utf8.encode(expected).length);
        final wire = jsonDecode(expected) as Map;
        final fingerprint = await Sha256().hash(utf8.encode(jsonEncode({
          'rows': wire['rows'],
          'mode': wire['mode'],
        })));
        expect(
            operation.fingerprint,
            fingerprint.bytes
                .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
                .join());
        hashes.add(operation.fingerprint);
      }
      expect(hashes, hasLength(3));
    });

    test('$path refuses malformed important flags', () async {
      for (final bad in [null, 0, 1, 'true']) {
        await expectLater(
            prepare({...original, 'important': bad}), throwsFormatException);
      }
    });
  }
}
