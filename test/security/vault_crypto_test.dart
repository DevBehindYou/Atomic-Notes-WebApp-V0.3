import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:atomic_notes_webapp/security/seed_phrase.dart';
import 'package:atomic_notes_webapp/security/vault_crypto.dart';
import 'package:atomic_notes_webapp/security/wordlist.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import '../fixtures/security/vault_vectors.dart';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

String _flipByte(String b64, int index) {
  final raw = Uint8List.fromList(base64Decode(b64));
  raw[index] ^= 0x01;
  return base64Encode(raw);
}

Matcher _throwsVaultFailure(VaultFailure code) => throwsA(
      isA<VaultException>().having((e) => e.code, 'code', code),
    );

void main() {
  group('Wordlist integrity', () {
    test('has 1024 unique sorted lowercase words and exact App SHA-256',
        () async {
      expect(kBitsPerWord, 10);
      expect(kWordList.length, 1024);
      expect(kWordList.toSet().length, 1024);

      final pattern = RegExp(r'^[a-z]{3,12}$');
      for (var i = 0; i < kWordList.length; i++) {
        expect(pattern.hasMatch(kWordList[i]), isTrue, reason: 'index $i');
        if (i > 0) {
          expect(
            kWordList[i - 1].compareTo(kWordList[i]),
            lessThan(0),
            reason: 'not sorted at index $i',
          );
        }
      }

      final file = File('lib/security/wordlist.dart');
      final bytes = await file.readAsBytes();
      expect(bytes.contains(13), isFalse, reason: 'wordlist must remain LF');
      final digest = await Sha256().hash(bytes);
      expect(_hex(digest.bytes), kFixtureWordlistSha256);
    });
  });

  group('SeedPhrase', () {
    test('normalizes, splits, validates, matches, and generates 60-bit phrases',
        () {
      expect(SeedPhrase.wordCount, 6);
      expect(SeedPhrase.entropyBits, 60);

      final generated = SeedPhrase.generate();
      expect(generated.length, 6);
      expect(SeedPhrase.unknownWords(generated), isEmpty);

      expect(SeedPhrase.normalize('  ACORN\t\n  Harbor   '), 'acorn harbor');
      expect(
        SeedPhrase.canonical(<String>['  Acorn ', 'HARBOR\n', 'lantern']),
        'acorn harbor lantern',
      );
      expect(
        SeedPhrase.split('  Acorn, harbor\nlantern\t  meadow ,quartz  tackle '),
        kFixturePhrase,
      );
      expect(SeedPhrase.isKnownWord('  QUARTZ '), isTrue);
      expect(SeedPhrase.isKnownWord('notaword'), isFalse);
      expect(
        SeedPhrase.unknownWords(<String>['acorn', '', 'zzzbad', 'tackle']),
        <String>['zzzbad'],
      );
      expect(
        SeedPhrase.matches(
          <String>['ACORN', 'harbor', 'LANTERN', 'meadow', 'quartz', 'tackle'],
          kFixturePhrase,
        ),
        isTrue,
      );
      expect(SeedPhrase.matches(kFixturePhrase, kFixtureWrongPhrase), isFalse);
    });
  });

  group('VaultKdfProfile & VaultDescriptor validation', () {
    test('accepts exact production profile and round-trips JSON', () {
      const profile = VaultKdfProfile.production();
      profile.validateProduction();
      final json = profile.toJson();
      final parsed = VaultKdfProfile.fromJson(json);
      expect(parsed.kdf, 'argon2id');
      expect(parsed.memory, 65536);
      expect(parsed.iterations, 3);
      expect(parsed.parallelism, 1);
      expect(parsed.encVersion, 1);
    });

    test('rejects unsupported encVersion before allocation', () {
      for (final version in <int>[0, 2, -1, 99]) {
        expect(
          () => VaultKdfProfile(
            kdf: 'argon2id',
            memory: 65536,
            iterations: 3,
            parallelism: 1,
            encVersion: version,
          ).validateProduction(),
          _throwsVaultFailure(VaultFailure.unsupportedVersion),
        );
        expect(
          () => VaultKdfProfile.fromJson(<String, Object?>{
            'kdf': 'argon2id',
            'memory': 65536,
            'iterations': 3,
            'parallelism': 1,
            'encVersion': version,
          }),
          _throwsVaultFailure(VaultFailure.unsupportedVersion),
        );
      }
    });

    test('rejects unsupported kdf, legacy, non-positive, and excessive params',
        () {
      const badProfiles = <VaultKdfProfile>[
        VaultKdfProfile(
          kdf: 'pbkdf2',
          memory: 65536,
          iterations: 3,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'Argon2id',
          memory: 65536,
          iterations: 3,
          parallelism: 1,
          encVersion: 1,
        ),
        // Legacy / fast test-only parameters must never pass live validation.
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 32,
          iterations: 1,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: kFixtureFastMemoryKiB,
          iterations: kFixtureFastIterations,
          parallelism: kFixtureFastParallelism,
          encVersion: 1,
        ),
        // Non-positive parameters.
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 0,
          iterations: 3,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 65536,
          iterations: 0,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 65536,
          iterations: 3,
          parallelism: -1,
          encVersion: 1,
        ),
        // Excessive parameters.
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 131072,
          iterations: 3,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 65536,
          iterations: 4,
          parallelism: 1,
          encVersion: 1,
        ),
        VaultKdfProfile(
          kdf: 'argon2id',
          memory: 65536,
          iterations: 3,
          parallelism: 2,
          encVersion: 1,
        ),
      ];
      for (final profile in badProfiles) {
        expect(
          profile.validateProduction,
          _throwsVaultFailure(VaultFailure.unsupportedKdf),
        );
        expect(
          () => VaultKdfProfile.fromJson(profile.toJson()),
          _throwsVaultFailure(VaultFailure.unsupportedKdf),
        );
      }
    });

    test('rejects extra keys, missing keys, and coerced JSON types', () {
      const valid = <String, Object?>{
        'kdf': 'argon2id',
        'memory': 65536,
        'iterations': 3,
        'parallelism': 1,
        'encVersion': 1,
      };
      expect(
        () => VaultKdfProfile.fromJson(<String, Object?>{
          ...valid,
          'extra': true,
        }),
        _throwsVaultFailure(VaultFailure.unsupportedKdf),
      );
      expect(
        () => VaultKdfProfile.fromJson(<String, Object?>{
          'kdf': 'argon2id',
          'memory': 65536,
          'iterations': 3,
          'parallelism': 1,
        }),
        _throwsVaultFailure(VaultFailure.unsupportedKdf),
      );
      final badTypeCases = <Map<String, Object?>>[
        <String, Object?>{...valid, 'kdf': 123},
        <String, Object?>{...valid, 'memory': '65536'},
        <String, Object?>{...valid, 'memory': 65536.0},
        <String, Object?>{...valid, 'iterations': true},
        <String, Object?>{...valid, 'parallelism': 1.0},
        <String, Object?>{...valid, 'encVersion': '1'},
        <String, Object?>{...valid, 'encVersion': 1.0},
        <String, Object?>{...valid, 'encVersion': null},
      ];
      for (final map in badTypeCases) {
        expect(
          () => VaultKdfProfile.fromJson(map),
          _throwsVaultFailure(VaultFailure.unsupportedKdf),
        );
      }
    });

    test('validates descriptor owner, verifier presence, length, and base64',
        () {
      const VaultDescriptor(
        owner: kFixtureOwner,
        verifier: kFixtureProductionVerifier,
      ).validate();

      expect(
        () => const VaultDescriptor(
          owner: '',
          verifier: kFixtureProductionVerifier,
        ).validate(),
        _throwsVaultFailure(VaultFailure.invalidFixture),
      );
      expect(
        () => VaultDescriptor(
          owner: 'a' * 129,
          verifier: kFixtureProductionVerifier,
        ).validate(),
        _throwsVaultFailure(VaultFailure.invalidFixture),
      );
      // 65 chars, 130 UTF-8 bytes -> exceeds 128-byte UTF-8 cap.
      expect(
        () => VaultDescriptor(
          owner: 'é' * 65,
          verifier: kFixtureProductionVerifier,
        ).validate(),
        _throwsVaultFailure(VaultFailure.invalidFixture),
      );
      expect(
        () => const VaultDescriptor(
          owner: kFixtureOwner,
          verifier: null,
        ).validate(),
        _throwsVaultFailure(VaultFailure.unverifiable),
      );
      expect(
        () => const VaultDescriptor(
          owner: kFixtureOwner,
          verifier: '',
        ).validate(),
        _throwsVaultFailure(VaultFailure.unverifiable),
      );
      expect(
        () => VaultDescriptor(
          owner: kFixtureOwner,
          verifier: 'A' * (VaultKdfProfile.maxVerifierLength + 1),
        ).validate(),
        _throwsVaultFailure(VaultFailure.invalidFixture),
      );
      expect(
        () => const VaultDescriptor(
          owner: kFixtureOwner,
          verifier: '%%%not-base64%%%',
        ).validate(),
        _throwsVaultFailure(VaultFailure.invalidFixture),
      );
      expect(
        () => VaultDescriptor(
          owner: kFixtureOwner,
          verifier: base64Encode(List<int>.filled(27, 0)),
        ).validate(),
        _throwsVaultFailure(VaultFailure.invalidFixture),
      );
      expect(
        () => const VaultDescriptor(
          owner: kFixtureOwner,
          verifier: kFixtureFastVerifier,
          kdf: VaultKdfProfile(
            kdf: 'argon2id',
            memory: kFixtureFastMemoryKiB,
            iterations: kFixtureFastIterations,
            parallelism: kFixtureFastParallelism,
            encVersion: 1,
          ),
        ).validate(),
        _throwsVaultFailure(VaultFailure.unsupportedKdf),
      );
    });
  });

  group('VaultNoteContent validation', () {
    test('defensively copies items and rejects malformed shapes', () {
      final inputItem = <String, Object?>{'t': 'First', 'd': false};
      final inputItems = <Map<String, Object?>>[inputItem];
      final note = VaultNoteContent(
        title: 'Title',
        body: 'Body',
        items: inputItems,
      );
      inputItem['d'] = true;
      inputItems.clear();
      expect(note.items.length, 1);
      expect(note.items.first['d'], isFalse);

      final roundTrip =
          jsonDecode(jsonEncode(note.toJson())) as Map<String, Object?>;
      final decoded = VaultNoteContent.fromJson(roundTrip);
      expect(decoded.title, 'Title');
      expect(decoded.body, 'Body');
      expect(decoded.items, <Map<String, Object?>>[
        <String, Object?>{'t': 'First', 'd': false},
      ]);

      final malformed = <Map<String, Object?>>[
        <String, Object?>{'title': 1, 'body': '', 'items': <Object?>[]},
        <String, Object?>{'title': 't', 'body': null, 'items': <Object?>[]},
        <String, Object?>{'title': 't', 'body': 'b', 'items': 'bad'},
        <String, Object?>{
          'title': 't',
          'body': 'b',
          'items': <Object?>['not-a-map'],
        },
        <String, Object?>{
          'title': 't',
          'body': 'b',
          'items': <Object?>[
            <Object?, Object?>{123: 'bad-key'},
          ],
        },
      ];
      for (final bad in malformed) {
        expect(
          () => VaultNoteContent.fromJson(bad),
          _throwsVaultFailure(VaultFailure.invalidPayload),
        );
      }
    });
  });

  group('VaultCrypto cross-runtime compatibility (TEST_FIXTURE_ONLY 1024/1/1)',
      () {
    Future<SecretKey> deriveFast(List<String> phrase, String owner) async {
      final salt = await VaultCrypto.saltForUser(owner);
      return VaultCrypto.deriveKey(
        SeedPhrase.canonical(phrase),
        salt,
        memory: kFixtureFastMemoryKiB,
        iterations: kFixtureFastIterations,
        parallelism: kFixtureFastParallelism,
      );
    }

    test('opens App-generated fast verifier and note and seals fresh note',
        () async {
      final key = await deriveFast(kFixturePhrase, kFixtureOwner);
      expect(
          await VaultCrypto.checkVerifier(kFixtureFastVerifier, key), isTrue);

      final openedMap =
          await VaultCrypto.openJson(kFixtureFastNote.sealedPayload, key);
      final opened = VaultNoteContent.fromJson(openedMap);
      expect(opened.title, kFixtureFastNote.title);
      expect(opened.body, kFixtureFastNote.body);
      expect(opened.items, kFixtureFastNote.items);

      final freshContent = VaultNoteContent(
        title: 'Fresh note 🧪',
        body: 'Sealed on browser-side path',
        items: <Map<String, Object?>>[
          <String, Object?>{'t': 'Verify fresh seal', 'd': true},
        ],
      );
      final sealed = await VaultCrypto.sealJson(freshContent.toJson(), key);
      final freshKey = await deriveFast(kFixturePhrase, kFixtureOwner);
      final reopened = VaultNoteContent.fromJson(
        await VaultCrypto.openJson(sealed, freshKey),
      );
      expect(reopened.title, freshContent.title);
      expect(reopened.body, freshContent.body);
      expect(reopened.items, freshContent.items);
    });

    test('rejects wrong phrase, wrong owner, and tampered blobs', () async {
      final rightKey = await deriveFast(kFixturePhrase, kFixtureOwner);
      final wrongPhraseKey =
          await deriveFast(kFixtureWrongPhrase, kFixtureOwner);
      final wrongOwnerKey =
          await deriveFast(kFixturePhrase, kFixtureOtherOwner);

      expect(
        await VaultCrypto.checkVerifier(kFixtureFastVerifier, wrongPhraseKey),
        isFalse,
      );
      expect(
        await VaultCrypto.checkVerifier(kFixtureFastVerifier, wrongOwnerKey),
        isFalse,
      );
      await expectLater(
        VaultCrypto.open(kFixtureFastNote.sealedPayload, wrongPhraseKey),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
      await expectLater(
        VaultCrypto.open(kFixtureFastNote.sealedPayload, wrongOwnerKey),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );

      final rawLen = base64Decode(kFixtureFastNote.sealedPayload).length;
      final tamperedIndices = <int>[0, VaultCrypto.nonceLength + 4, rawLen - 1];
      for (final idx in tamperedIndices) {
        final tamperedNote = _flipByte(kFixtureFastNote.sealedPayload, idx);
        await expectLater(
          VaultCrypto.open(tamperedNote, rightKey),
          throwsA(isA<SecretBoxAuthenticationError>()),
        );
      }

      final verifierLen = base64Decode(kFixtureFastVerifier).length;
      for (final idx in <int>[
        0,
        VaultCrypto.nonceLength + 2,
        verifierLen - 1
      ]) {
        final tamperedVerifier = _flipByte(kFixtureFastVerifier, idx);
        expect(
          await VaultCrypto.checkVerifier(tamperedVerifier, rightKey),
          isFalse,
        );
      }
    });

    test('uses a fresh 12-byte nonce on every seal', () async {
      final key = await deriveFast(kFixturePhrase, kFixtureOwner);
      final clear = utf8.encode('identical plaintext');
      final first = await VaultCrypto.seal(clear, key);
      final second = await VaultCrypto.seal(clear, key);
      expect(first, isNot(second));

      final firstNonce =
          base64Decode(first).sublist(0, VaultCrypto.nonceLength);
      final secondNonce =
          base64Decode(second).sublist(0, VaultCrypto.nonceLength);
      expect(firstNonce, isNot(secondNonce));
      expect(await VaultCrypto.open(first, key), clear);
      expect(await VaultCrypto.open(second, key), clear);
    });
  });

  group('VaultCrypto cross-runtime compatibility (production 65536/3/1)', () {
    test(
        'verifies and opens all App-generated production vectors and round-trips',
        () async {
      final watch = Stopwatch()..start();
      final key = await VaultCrypto.deriveProductionKey(
        SeedPhrase.canonical(kFixturePhrase),
        kFixtureOwner,
      );
      watch.stop();
      // ignore: avoid_print
      print(
        'Production Argon2id (65536/3/1) VM duration: '
        '${watch.elapsedMilliseconds} ms',
      );

      expect(
        await VaultCrypto.checkVerifier(kFixtureProductionVerifier, key),
        isTrue,
      );

      for (final fixture in kFixtureProductionNotes) {
        final opened = VaultNoteContent.fromJson(
          await VaultCrypto.openJson(fixture.sealedPayload, key),
        );
        expect(opened.title, fixture.title, reason: fixture.id);
        expect(opened.body, fixture.body, reason: fixture.id);
        expect(opened.items, fixture.items, reason: fixture.id);
      }

      final browserNote = VaultNoteContent(
        title: 'Browser seal 東京 ✅',
        body: 'Cross-runtime production seal check — naïve café',
        items: <Map<String, Object?>>[
          <String, Object?>{'t': 'Re-open with App reference', 'd': true},
        ],
      );
      final sealed = await VaultCrypto.sealJson(browserNote.toJson(), key);

      // Re-derive via raw App reference primitives (saltForUser + deriveKey).
      final salt = await VaultCrypto.saltForUser(kFixtureOwner);
      final appKey = await VaultCrypto.deriveKey(
        SeedPhrase.canonical(kFixturePhrase),
        salt,
        memory: VaultKdfProfile.productionMemoryKiB,
        iterations: VaultKdfProfile.productionIterations,
        parallelism: VaultKdfProfile.productionParallelism,
      );
      final reopened = VaultNoteContent.fromJson(
        await VaultCrypto.openJson(sealed, appKey),
      );
      expect(reopened.title, browserNote.title);
      expect(reopened.body, browserNote.body);
      expect(reopened.items, browserNote.items);

      // Confirm wrong phrase and wrong owner fail at production cost too.
      final wrongPhraseKey = await VaultCrypto.deriveProductionKey(
        SeedPhrase.canonical(kFixtureWrongPhrase),
        kFixtureOwner,
      );
      final wrongOwnerKey = await VaultCrypto.deriveProductionKey(
        SeedPhrase.canonical(kFixturePhrase),
        kFixtureOtherOwner,
      );
      expect(
        await VaultCrypto.checkVerifier(
          kFixtureProductionVerifier,
          wrongPhraseKey,
        ),
        isFalse,
      );
      expect(
        await VaultCrypto.checkVerifier(
          kFixtureProductionVerifier,
          wrongOwnerKey,
        ),
        isFalse,
      );
    });
  });

  group('Secret-free error formatting', () {
    test('exceptions never leak phrase words, owner IDs, or verifiers', () {
      final secrets = <String>[
        ...kFixturePhrase,
        ...kFixtureWrongPhrase,
        kFixtureOwner,
        kFixtureOtherOwner,
        kFixtureProductionVerifier,
        kFixtureFastVerifier,
      ];
      for (final code in VaultFailure.values) {
        final text = VaultException(code).toString();
        expect(text, 'VaultException(${code.name})');
        for (final secret in secrets) {
          expect(text, isNot(contains(secret)));
        }
      }
      const unverifiable = VaultUnverifiableError();
      expect(unverifiable.toString(), 'VaultUnverifiableError');
      for (final secret in secrets) {
        expect(unverifiable.toString(), isNot(contains(secret)));
      }
    });
  });
}
