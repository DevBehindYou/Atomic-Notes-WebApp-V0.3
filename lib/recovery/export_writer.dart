import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'archive_manifest.dart';

/// Single-file container for an [ArchiveManifest] and its entries (App C12).
///
/// Layout (integers big-endian):
///
///     header  : 'ATNA' | version u8 = 1 | mode u8
///               mode 1 adds: kdf u8 = 1 (Argon2id) | memory u32 |
///               iterations u32 | parallelism u8 | salt (16 bytes)
///     frames  : length u32 | payload, repeated
///               frame 0 = manifest JSON, frames 1..n = entries in manifest
///               order, last frame = trailer JSON {"entries": n}
///
/// Mode 0 stores payloads as they are; each entry is still checked against
/// its manifest SHA-256, and the trailer detects truncation. Mode 1 seals each
/// payload with AES-256-GCM under a key derived from an export password with
/// the vault's own Argon2id parameters (65,536 KiB / 3 / 1). The associated
/// data binds every frame to SHA-256(header), its index, and whether it is the
/// trailer, so frames cannot be reordered, dropped, swapped across archives,
/// or cut off undetected.
abstract final class ArchiveContainer {
  static const magic = [0x41, 0x54, 0x4e, 0x41]; // ATNA
  static const version = 1;
  static const modePlain = 0;
  static const modePassword = 1;
  static const _kdfArgon2id = 1;
  static const saltLength = 16;
  static const nonceLength = 12;
  static const macLength = 16;
  static const kdfMemory = 65536;
  static const kdfIterations = 3;
  static const kdfParallelism = 1;
  static const _sealOverhead = nonceLength + macLength;
  static const _maxTrailerBytes = 1024;

  static final AesGcm _aes = AesGcm.with256bits();

  /// The only key-derivation profile an archive may use: the vault's own
  /// Argon2id parameters. The header is read before anything is authenticated,
  /// so any other profile is refused before derivation rather than letting an
  /// archive choose how much memory and time it costs.
  static bool supportedKdf(int memory, int iterations, int parallelism) =>
      memory == kdfMemory &&
      iterations == kdfIterations &&
      parallelism == kdfParallelism;
}

/// The export password's key and the context needed to derive it again.
/// The context (KDF parameters and salt) is stored in the archive header;
/// the password and key never are.
class ArchiveKey {
  ArchiveKey._(
    this.key,
    this.salt,
    this.memory,
    this.iterations,
    this.parallelism,
  );

  final SecretKey key;
  final Uint8List salt;
  final int memory;
  final int iterations;
  final int parallelism;

  /// Derives a fresh key with a random salt and the vault's Argon2id
  /// parameters (65,536 KiB, 3 iterations, parallelism 1).
  static Future<ArchiveKey> create(String password, {Random? random}) {
    final source = random ?? Random.secure();
    final salt = Uint8List.fromList(
      List<int>.generate(
        ArchiveContainer.saltLength,
        (_) => source.nextInt(256),
      ),
    );
    return derive(
      password,
      salt,
      memory: ArchiveContainer.kdfMemory,
      iterations: ArchiveContainer.kdfIterations,
      parallelism: ArchiveContainer.kdfParallelism,
    );
  }

  /// Derives the key for an archive whose header gave [salt] and parameters.
  static Future<ArchiveKey> derive(
    String password,
    List<int> salt, {
    required int memory,
    required int iterations,
    required int parallelism,
  }) async {
    if (!ArchiveContainer.supportedKdf(memory, iterations, parallelism)) {
      throw const ArchiveFormatException(
        'unsupported_kdf',
        'The archive key settings are not supported',
      );
    }
    if (salt.length != ArchiveContainer.saltLength) {
      throw const ArchiveFormatException(
        'malformed',
        'The archive salt length is invalid',
      );
    }
    if (password.isEmpty) {
      throw const ArchiveFormatException(
        'key_required',
        'Enter the export password',
      );
    }
    final argon = Argon2id(
      memory: memory,
      iterations: iterations,
      parallelism: parallelism,
      hashLength: 32,
    );
    final key = await argon.deriveKeyFromPassword(
      password: password,
      nonce: salt,
    );
    return ArchiveKey._(
      key,
      Uint8List.fromList(salt),
      memory,
      iterations,
      parallelism,
    );
  }

  /// A key whose derivation is skipped, for tests of the container only.
  static ArchiveKey forTesting(SecretKey key, List<int> salt) {
    if (salt.length != ArchiveContainer.saltLength) {
      throw const ArchiveFormatException(
        'malformed',
        'The archive salt length is invalid',
      );
    }
    return ArchiveKey._(
      key,
      Uint8List.fromList(salt),
      ArchiveContainer.kdfMemory,
      ArchiveContainer.kdfIterations,
      ArchiveContainer.kdfParallelism,
    );
  }
}

/// One immutable note to export (readable, or a sealed row with empty readable
/// fields and its vault `payload`).
class ArchiveSource {
  const ArchiveSource(this.note);
  final PortableNote note;
}

/// Where an export is written. A write goes to a temporary location and only
/// [commit] publishes it; [abort] discards temporary output and leaves any
/// previously committed export unchanged.
abstract class ExportTarget {
  Future<void> open();
  Future<void> write(List<int> bytes);
  Future<void> commit();
  Future<void> abort();
}

/// Browser-native in-memory export target. Writes accumulate in a temporary
/// buffer and only [commit] replaces [committed]; [abort] clears the temporary
/// buffer without altering any earlier export.
class MemoryExportTarget implements ExportTarget {
  BytesBuilder? _buffer;
  Uint8List? committed;

  @override
  Future<void> open() async {
    _buffer = BytesBuilder(copy: false);
  }

  @override
  Future<void> write(List<int> bytes) async {
    final buffer = _buffer;
    if (buffer == null) {
      throw StateError('Export target is not open');
    }
    buffer.add(bytes);
  }

  @override
  Future<void> commit() async {
    final buffer = _buffer;
    if (buffer == null) {
      throw StateError('Export target is not open');
    }
    _buffer = null;
    committed = buffer.takeBytes();
  }

  @override
  Future<void> abort() async {
    _buffer?.clear();
    _buffer = null;
  }
}

/// Cooperative cancellation, checked between entries and before commit.
class ExportCancel {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class ExportCancelled implements Exception {
  const ExportCancelled();
  @override
  String toString() => 'Export cancelled';
}

/// The export did not finish. Any previous export is untouched and no partial
/// bytes are published.
class ExportFailed implements Exception {
  const ExportFailed(this.message);
  final String message;
  @override
  String toString() => message;
}

class ExportResult {
  const ExportResult(this.manifest, this.bytesWritten);
  final ArchiveManifest manifest;
  final int bytesWritten;
}

class ExportWriter {
  ExportWriter({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;
  final DateTime Function() _clock;

  /// Writes [sources] as one `ATNA` archive to [target].
  ///
  /// Each entry is encoded twice (once for the manifest, once to write) and
  /// only one entry is held in memory at a time; the second encoding must
  /// match the manifest SHA-256 or the export fails.
  Future<ExportResult> write(
    ExportTarget target,
    List<ArchiveSource> sources, {
    ArchiveKey? key,
    ArchiveVault? vault,
    ExportCancel? cancel,
    void Function(int written, int total)? onProgress,
    Future<List<int>> Function()? nonceGenerator,
  }) async {
    final snapshot = List<ArchiveSource>.unmodifiable(sources);
    final entries = [
      for (final source in snapshot) ArchiveNoteCodec.encode(source.note).$2,
    ];
    final manifest = ArchiveManifest(
      createdAt: _clock().toUtc().toIso8601String(),
      entries: entries,
      vault: vault,
    );
    // Validate exactly as a reader will before opening or writing target.
    ArchiveManifest.parse(manifest.encode());

    final header = _header(key);
    final headerHash = const DartSha256().hashSync(header).bytes;
    var written = 0;
    var index = 0;
    Future<void> frame(List<int> payload, {bool trailer = false}) async {
      final body = key == null
          ? payload
          : await _seal(
              payload,
              key,
              headerHash,
              index,
              trailer,
              nonceGenerator: nonceGenerator,
            );
      final length = ByteData(4)..setUint32(0, body.length);
      await target.write(length.buffer.asUint8List());
      await target.write(body);
      written += 4 + body.length;
      index++;
    }

    try {
      await target.open();
      await target.write(header);
      written += header.length;
      await frame(manifest.encode());
      for (var i = 0; i < snapshot.length; i++) {
        if (cancel?.isCancelled ?? false) throw const ExportCancelled();
        final (bytes, entry) = ArchiveNoteCodec.encode(snapshot[i].note);
        if (entry.sha256 != entries[i].sha256) {
          throw const ExportFailed('A note changed during export. Try again.');
        }
        await frame(bytes);
        onProgress?.call(i + 1, snapshot.length);
      }
      if (cancel?.isCancelled ?? false) throw const ExportCancelled();
      await frame(
        utf8.encode(jsonEncode({'entries': snapshot.length})),
        trailer: true,
      );
      await target.commit();
      return ExportResult(manifest, written);
    } on ExportCancelled {
      await target.abort();
      rethrow;
    } on ExportFailed {
      await target.abort();
      rethrow;
    } catch (_) {
      await target.abort();
      throw const ExportFailed(
        'The export could not be written. Your notes are unchanged.',
      );
    }
  }

  static Uint8List _header(ArchiveKey? key) {
    final out = BytesBuilder()
      ..add(ArchiveContainer.magic)
      ..addByte(ArchiveContainer.version)
      ..addByte(
        key == null
            ? ArchiveContainer.modePlain
            : ArchiveContainer.modePassword,
      );
    if (key != null) {
      final params = ByteData(9)
        ..setUint32(0, key.memory)
        ..setUint32(4, key.iterations)
        ..setUint8(8, key.parallelism);
      out
        ..addByte(ArchiveContainer._kdfArgon2id)
        ..add(params.buffer.asUint8List())
        ..add(key.salt);
    }
    return out.toBytes();
  }
}

Uint8List _aad(List<int> headerHash, int index, bool trailer) {
  final tail = ByteData(5)
    ..setUint32(0, index)
    ..setUint8(4, trailer ? 1 : 0);
  return Uint8List.fromList([...headerHash, ...tail.buffer.asUint8List()]);
}

Future<Uint8List> _seal(
  List<int> payload,
  ArchiveKey key,
  List<int> headerHash,
  int index,
  bool trailer, {
  Future<List<int>> Function()? nonceGenerator,
}) async {
  final nonce = nonceGenerator == null
      ? ArchiveContainer._aes.newNonce()
      : await nonceGenerator();
  if (nonce.length != ArchiveContainer.nonceLength) {
    throw const ExportFailed('Invalid nonce length during export.');
  }
  final box = await ArchiveContainer._aes.encrypt(
    payload,
    secretKey: key.key,
    nonce: nonce,
    aad: _aad(headerHash, index, trailer),
  );
  return Uint8List.fromList([
    ...box.nonce,
    ...box.cipherText,
    ...box.mac.bytes,
  ]);
}

/// Reads frames one at a time, so memory stays bounded by the largest allowed
/// frame. Browser callers supply bytes or a custom chunked implementation.
abstract class ArchiveByteSource {
  Future<Uint8List> read(int count);

  factory ArchiveByteSource.bytes(List<int> bytes) = _MemorySource;
}

class _MemorySource implements ArchiveByteSource {
  _MemorySource(List<int> bytes) : _bytes = Uint8List.fromList(bytes);
  final Uint8List _bytes;
  int _offset = 0;

  @override
  Future<Uint8List> read(int count) async {
    final end = min(_offset + count, _bytes.length);
    final out = Uint8List.sublistView(_bytes, _offset, end);
    _offset = end;
    return out;
  }
}

/// What an archive header says about how to open it.
class ArchiveHeader {
  const ArchiveHeader._(
    this.encrypted,
    this.salt,
    this.memory,
    this.iterations,
    this.parallelism,
    this._bytes,
  );
  final bool encrypted;
  final Uint8List? salt;
  final int memory;
  final int iterations;
  final int parallelism;
  final Uint8List _bytes;
}

/// Verifies and yields an archive's contents in order: the header, the
/// manifest, each entry (checked against the manifest), then the trailer.
/// Nothing is returned for an entry until its frame has been authenticated
/// and its size and checksum match.
class ArchiveReader {
  ArchiveReader(this._source);
  final ArchiveByteSource _source;

  ArchiveHeader? _header;
  List<int>? _headerHash;
  Uint8List? _manifestBytes;
  ArchiveKey? _key;
  int _index = 0;

  /// SHA-256 of the header bytes, once [readHeader] has run.
  List<int>? get headerDigest => _headerHash;

  /// The authenticated manifest frame exactly as stored, once [readManifest]
  /// has run.
  Uint8List? get manifestBytes => _manifestBytes;

  Future<Uint8List> _exactly(int count, String what) async {
    final bytes = await _source.read(count);
    if (bytes.length != count) {
      throw ArchiveFormatException(
        'truncated',
        'The archive ends early ($what)',
      );
    }
    return bytes;
  }

  Future<ArchiveHeader> readHeader() async {
    final fixed = await _exactly(6, 'header');
    if (!_same(fixed.sublist(0, 4), ArchiveContainer.magic)) {
      throw const ArchiveFormatException(
        'malformed',
        'This is not an Atomic Notes archive',
      );
    }
    if (fixed[4] != ArchiveContainer.version) {
      throw const ArchiveFormatException(
        'unsupported_version',
        'This archive needs a newer version of Atomic Notes',
      );
    }
    final header = switch (fixed[5]) {
      ArchiveContainer.modePlain =>
        ArchiveHeader._(false, null, 0, 0, 0, Uint8List.fromList(fixed)),
      ArchiveContainer.modePassword => await _passwordHeader(fixed),
      _ => throw const ArchiveFormatException(
          'unsupported_version',
          'This archive needs a newer version of Atomic Notes',
        ),
    };
    _header = header;
    _headerHash = const DartSha256().hashSync(header._bytes).bytes;
    return header;
  }

  Future<ArchiveHeader> _passwordHeader(Uint8List fixed) async {
    final rest = await _exactly(10 + ArchiveContainer.saltLength, 'header');
    if (rest[0] != ArchiveContainer._kdfArgon2id) {
      throw const ArchiveFormatException(
        'unsupported_version',
        'This archive needs a newer version of Atomic Notes',
      );
    }
    final view = ByteData.sublistView(rest);
    final memory = view.getUint32(1);
    final iterations = view.getUint32(5);
    final parallelism = view.getUint8(9);
    // Checked here, before any key is derived: the header is not yet
    // authenticated, so it must not choose the derivation cost.
    if (!ArchiveContainer.supportedKdf(memory, iterations, parallelism)) {
      throw const ArchiveFormatException(
        'unsupported_kdf',
        'The archive key settings are not supported',
      );
    }
    return ArchiveHeader._(
      true,
      Uint8List.fromList(rest.sublist(10)),
      memory,
      iterations,
      parallelism,
      Uint8List.fromList([...fixed, ...rest]),
    );
  }

  /// Supplies the key for an encrypted archive, derived from its header.
  void useKey(ArchiveKey key) => _key = key;

  Future<Uint8List> _frame(int maxBytes, {bool trailer = false}) async {
    final header = _header!;
    final lengthBytes = await _exactly(4, 'frame length');
    final length = ByteData.sublistView(lengthBytes).getUint32(0);
    final limit =
        maxBytes + (header.encrypted ? ArchiveContainer._sealOverhead : 0);
    if (length > limit ||
        (header.encrypted && length < ArchiveContainer._sealOverhead)) {
      throw const ArchiveFormatException(
        'limit_exceeded',
        'An archive frame is too large',
      );
    }
    final body = await _exactly(length, 'frame');
    final index = _index++;
    if (!header.encrypted) return body;
    final key = _key;
    if (key == null) {
      throw const ArchiveFormatException(
        'key_required',
        'Enter the export password',
      );
    }
    try {
      final clear = await ArchiveContainer._aes.decrypt(
        SecretBox(
          body.sublist(
            ArchiveContainer.nonceLength,
            body.length - ArchiveContainer.macLength,
          ),
          nonce: body.sublist(0, ArchiveContainer.nonceLength),
          mac: Mac(body.sublist(body.length - ArchiveContainer.macLength)),
        ),
        secretKey: key.key,
        aad: _aad(_headerHash!, index, trailer),
      );
      return Uint8List.fromList(clear);
    } on SecretBoxAuthenticationError {
      // A wrong password and a damaged or reordered frame look the same.
      throw const ArchiveFormatException(
        'authentication_failed',
        'The password is wrong or the archive is damaged',
      );
    }
  }

  Future<ArchiveManifest> readManifest() async {
    final bytes = await _frame(ArchiveLimits.maxManifestBytes);
    final manifest = ArchiveManifest.parse(bytes);
    _manifestBytes = bytes;
    return manifest;
  }

  Future<ArchivedNote> readEntry(ArchiveEntry entry) async =>
      ArchiveNoteCodec.decode(
        await _frame(ArchiveLimits.maxEntryBytes),
        entry,
      );

  /// Confirms the archive is complete and nothing follows the trailer.
  Future<void> readTrailer(ArchiveManifest manifest) async {
    final body = await _frame(ArchiveContainer._maxTrailerBytes, trailer: true);
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(body));
    } on FormatException {
      throw const ArchiveFormatException(
        'truncated',
        'The archive is incomplete',
      );
    }
    if (json is! Map ||
        json.length != 1 ||
        json['entries'] != manifest.entries.length) {
      throw const ArchiveFormatException(
        'truncated',
        'The archive is incomplete',
      );
    }
    if ((await _source.read(1)).isNotEmpty) {
      throw const ArchiveFormatException(
        'malformed',
        'The archive has data after its end',
      );
    }
  }
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Hex SHA-256 of an archive byte sequence.
String archiveBytesSha256(List<int> bytes) => ArchiveNoteCodec.sha256Hex(bytes);
