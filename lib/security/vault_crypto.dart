import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Stable, secret-free failure codes for vault operations.
enum VaultFailure {
  busy,
  cancelled,
  invalidPhrase,
  unverifiable,
  wrongPhrase,
  wrongOwner,
  epochMismatch,
  sessionInvalidated,
  unsupportedKdf,
  unsupportedVersion,
  invalidFixture,
  invalidPayload,
  locked,
  workerUnavailable,
  workerFailed,
  workerTerminated,
  workerMalformedReply,
  workerTimeout,
  disposed,
}

/// Vault error carrying only a [VaultFailure] code.
///
/// Never retains phrases, keys, salts, verifiers, or note payloads.
class VaultException implements Exception {
  const VaultException(this.code);

  final VaultFailure code;

  @override
  String toString() => 'VaultException(${code.name})';
}

/// Thrown when a phrase cannot be verified because no verifier is available.
class VaultUnverifiableError implements Exception {
  const VaultUnverifiableError();

  @override
  String toString() => 'VaultUnverifiableError';
}

/// Strict KDF and encryption profile metadata for an Atomic Notes vault.
class VaultKdfProfile {
  const VaultKdfProfile({
    required this.kdf,
    required this.memory,
    required this.iterations,
    required this.parallelism,
    required this.encVersion,
  });

  const VaultKdfProfile.production()
      : kdf = supportedKdf,
        memory = productionMemoryKiB,
        iterations = productionIterations,
        parallelism = productionParallelism,
        encVersion = supportedEncVersion;

  static const int supportedEncVersion = 1;
  static const String supportedKdf = 'argon2id';
  static const int productionMemoryKiB = 65536;
  static const int productionIterations = 3;
  static const int productionParallelism = 1;
  static const int maxMemoryKiB = 65536;
  static const int maxIterations = 3;
  static const int maxParallelism = 1;
  static const int maxVerifierLength = 4096;
  static const int maxPayloadLength = 393216;

  static const Set<String> _requiredKeys = <String>{
    'kdf',
    'memory',
    'iterations',
    'parallelism',
    'encVersion',
  };

  final String kdf;
  final int memory;
  final int iterations;
  final int parallelism;
  final int encVersion;

  /// Parses a strict JSON map with exact keys and exact primitive types.
  ///
  /// Throws [VaultException] with [VaultFailure.unsupportedVersion] for a
  /// wrong integer `encVersion`, or [VaultFailure.unsupportedKdf] for invalid
  /// keys, types, KDF names, or parameters.
  factory VaultKdfProfile.fromJson(Map<String, Object?> json) {
    if (json.length != _requiredKeys.length ||
        !_requiredKeys.every(json.containsKey)) {
      throw const VaultException(VaultFailure.unsupportedKdf);
    }
    final kdf = json['kdf'];
    final memory = json['memory'];
    final iterations = json['iterations'];
    final parallelism = json['parallelism'];
    final encVersion = json['encVersion'];
    if (kdf is! String ||
        memory is! int ||
        iterations is! int ||
        parallelism is! int ||
        encVersion is! int) {
      throw const VaultException(VaultFailure.unsupportedKdf);
    }
    final profile = VaultKdfProfile(
      kdf: kdf,
      memory: memory,
      iterations: iterations,
      parallelism: parallelism,
      encVersion: encVersion,
    );
    profile.validateProduction();
    return profile;
  }

  /// Validates that this profile matches the exact supported production policy.
  ///
  /// Rejects unsupported versions, non-positive values, excessive bounds, and
  /// legacy parameters before any Argon2id allocation occurs.
  void validateProduction() {
    if (encVersion != supportedEncVersion) {
      throw const VaultException(VaultFailure.unsupportedVersion);
    }
    if (kdf != supportedKdf ||
        memory <= 0 ||
        iterations <= 0 ||
        parallelism <= 0 ||
        memory > maxMemoryKiB ||
        iterations > maxIterations ||
        parallelism > maxParallelism ||
        memory != productionMemoryKiB ||
        iterations != productionIterations ||
        parallelism != productionParallelism) {
      throw const VaultException(VaultFailure.unsupportedKdf);
    }
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'kdf': kdf,
        'memory': memory,
        'iterations': iterations,
        'parallelism': parallelism,
        'encVersion': encVersion,
      };
}

/// Validated metadata describing an encrypted vault instance.
class VaultDescriptor {
  const VaultDescriptor({
    required this.owner,
    required this.verifier,
    this.kdf = const VaultKdfProfile.production(),
  });

  final String owner;
  final String? verifier;
  final VaultKdfProfile kdf;

  /// Validates owner length, verifier presence/encoding, and KDF policy.
  void validate() {
    if (owner.isEmpty ||
        owner.length > 128 ||
        utf8.encode(owner).length > 128) {
      throw const VaultException(VaultFailure.invalidFixture);
    }
    final value = verifier;
    if (value == null || value.isEmpty) {
      throw const VaultException(VaultFailure.unverifiable);
    }
    if (value.length > VaultKdfProfile.maxVerifierLength) {
      throw const VaultException(VaultFailure.invalidFixture);
    }
    final Uint8List decoded;
    try {
      decoded = base64Decode(value);
    } on FormatException {
      throw const VaultException(VaultFailure.invalidFixture);
    }
    if (decoded.length < VaultCrypto.nonceLength + VaultCrypto.macLength) {
      throw const VaultException(VaultFailure.invalidFixture);
    }
    kdf.validateProduction();
  }
}

/// Decrypted note content matching Atomic Notes App's sealed JSON contract.
class VaultNoteContent {
  VaultNoteContent({
    required this.title,
    required this.body,
    List<Map<String, Object?>> items = const <Map<String, Object?>>[],
  }) : items = List<Map<String, Object?>>.unmodifiable(
          items.map(
            (item) => Map<String, Object?>.unmodifiable(
              Map<String, Object?>.from(item),
            ),
          ),
        );

  final String title;
  final String body;
  final List<Map<String, Object?>> items;

  factory VaultNoteContent.fromJson(Map<String, Object?> json) {
    final title = json['title'];
    final body = json['body'];
    final rawItems = json['items'];
    if (title is! String || body is! String || rawItems is! List) {
      throw const VaultException(VaultFailure.invalidPayload);
    }
    final items = <Map<String, Object?>>[];
    for (final entry in rawItems) {
      if (entry is! Map) {
        throw const VaultException(VaultFailure.invalidPayload);
      }
      final normalized = <String, Object?>{};
      for (final pair in entry.entries) {
        final key = pair.key;
        if (key is! String) {
          throw const VaultException(VaultFailure.invalidPayload);
        }
        normalized[key] = pair.value;
      }
      items.add(normalized);
    }
    return VaultNoteContent(title: title, body: body, items: items);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'title': title,
        'body': body,
        'items': items
            .map((item) => Map<String, Object?>.from(item))
            .toList(growable: false),
      };
}

/// Pure, side-effect-free cryptography for the vault.
///
/// No network, no storage, no Flutter bindings, so every primitive here is
/// directly unit-testable. Matches Atomic Notes App commit `35b32609...`.
///
/// A sealed blob is base64( nonce(12) ++ ciphertext ++ mac(16) ): the AES-GCM
/// output concatenated and base64-encoded.
class VaultCrypto {
  VaultCrypto._();

  static final AesGcm aes = AesGcm.with256bits();

  /// AES-GCM standard 96-bit nonce.
  static const int nonceLength = 12;

  /// AES-GCM authentication tag.
  static const int macLength = 16;

  /// Domain separator, mixed into the salt. Bumping this would invalidate every
  /// existing vault, so it is versioned rather than edited.
  static const String saltDomain = 'atomic-notes-vault-v1';

  /// The constant sealed into the server-side verifier.
  static const String verifierPlaintext = 'atomic-notes-vault-check-v1';

  /// The per-user KDF salt, derived deterministically from the account id.
  static Future<Uint8List> saltForUser(String userId) async {
    final digest = await Sha256().hash(utf8.encode('$saltDomain|$userId'));
    return Uint8List.fromList(digest.bytes);
  }

  /// Derive the 256-bit vault key from the recovery phrase.
  static Future<SecretKey> deriveKey(
    String canonicalPhrase,
    List<int> salt, {
    required int memory,
    required int iterations,
    required int parallelism,
  }) {
    final argon = Argon2id(
      memory: memory,
      iterations: iterations,
      parallelism: parallelism,
      hashLength: 32,
    );
    return argon.deriveKeyFromPassword(password: canonicalPhrase, nonce: salt);
  }

  /// Derive the 256-bit vault key using the strict production Argon2id profile.
  static Future<SecretKey> deriveProductionKey(
    String canonicalPhrase,
    String owner,
  ) async {
    final salt = await saltForUser(owner);
    return deriveKey(
      canonicalPhrase,
      salt,
      memory: VaultKdfProfile.productionMemoryKiB,
      iterations: VaultKdfProfile.productionIterations,
      parallelism: VaultKdfProfile.productionParallelism,
    );
  }

  /// Seal raw bytes. Returns base64( nonce ++ ciphertext ++ mac ).
  static Future<String> seal(List<int> clear, SecretKey key) async {
    final box = await aes.encrypt(clear, secretKey: key);
    return base64Encode(box.concatenation());
  }

  /// Open a sealed blob.
  ///
  /// Throws [SecretBoxAuthenticationError] if the key is wrong or the data was
  /// tampered with, which is what makes phrase verification trustworthy.
  static Future<Uint8List> open(String b64, SecretKey key) async {
    final box = SecretBox.fromConcatenation(
      base64Decode(b64),
      nonceLength: nonceLength,
      macLength: macLength,
    );
    final clear = await aes.decrypt(box, secretKey: key);
    return Uint8List.fromList(clear);
  }

  /// Seal a note's content map.
  static Future<String> sealJson(Map<String, dynamic> content, SecretKey key) =>
      seal(utf8.encode(jsonEncode(content)), key);

  /// Open a sealed content blob back into a map.
  static Future<Map<String, dynamic>> openJson(
    String b64,
    SecretKey key,
  ) async {
    final bytes = await open(b64, key);
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }

  /// Seal the known constant, for storing server-side.
  static Future<String> makeVerifier(SecretKey key) =>
      seal(utf8.encode(verifierPlaintext), key);

  /// True when [key] opens [verifier] and finds the expected constant. False on
  /// a wrong key rather than throwing, since "wrong phrase" is a normal outcome.
  static Future<bool> checkVerifier(String verifier, SecretKey key) async {
    try {
      final bytes = await open(verifier, key);
      return utf8.decode(bytes) == verifierPlaintext;
    } catch (_) {
      return false;
    }
  }
}
