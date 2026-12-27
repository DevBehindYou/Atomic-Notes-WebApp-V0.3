import 'dart:typed_data';

import 'local_note_document.dart';
import 'local_note_media_stub.dart'
    if (dart.library.js_interop) 'local_note_media_web.dart';

/// Shared image-input limits matching C07 and App `35b32609` `editor_media.dart`.
const int kLocalMaxSourceImageBytes = 8 * 1024 * 1024;
const int kLocalTargetImageDimension = 1024;
const Set<String> kLocalSupportedImageMimeTypes = <String>{
  'image/jpeg',
  'image/jpg',
  'image/png',
  'image/webp',
  'image/gif',
};
const String kLocalSupportedImageFormatsMessage =
    'Choose a JPEG, PNG, WebP or GIF image.';
const String kLocalInvalidImageMessage =
    'The image is invalid or too large. Choose a smaller image.';

/// Safe user-facing media error. Never includes local paths, filenames, or raw
/// image bytes.
final class LocalMediaException implements Exception {
  const LocalMediaException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Header dimensions extracted without decoding pixels.
final class LocalImageHeader {
  const LocalImageHeader({
    required this.mimeType,
    required this.width,
    required this.height,
  });

  final String mimeType;
  final int width;
  final int height;
}

/// Sniffs magic bytes and extracts declared dimensions for JPEG, PNG, GIF, and
/// WebP BEFORE invoking browser decoding so image bombs are rejected up front.
LocalImageHeader inspectLocalImageHeader(Uint8List bytes) {
  if (bytes.isEmpty) {
    throw const LocalMediaException(kLocalSupportedImageFormatsMessage);
  }
  if (bytes.length > kLocalMaxSourceImageBytes) {
    throw const LocalMediaException('Choose a smaller image (under 8 MB).');
  }
  if (bytes.length >= 2 && bytes[0] == 0xff && bytes[1] == 0xd8) {
    final dims = _readJpegSof(bytes);
    return _checkedHeader('image/jpeg', dims.$1, dims.$2);
  }
  if (bytes.length >= 24 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4e &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0d &&
      bytes[5] == 0x0a &&
      bytes[6] == 0x1a &&
      bytes[7] == 0x0a &&
      bytes[12] == 0x49 &&
      bytes[13] == 0x48 &&
      bytes[14] == 0x44 &&
      bytes[15] == 0x52) {
    final width = _u32be(bytes, 16);
    final height = _u32be(bytes, 20);
    return _checkedHeader('image/png', width, height);
  }
  if (bytes.length >= 10 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38) {
    final width = bytes[6] | (bytes[7] << 8);
    final height = bytes[8] | (bytes[9] << 8);
    return _checkedHeader('image/gif', width, height);
  }
  if (bytes.length >= 30 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    final dims = _readWebpDimensions(bytes);
    return _checkedHeader('image/webp', dims.$1, dims.$2);
  }
  throw const LocalMediaException(kLocalSupportedImageFormatsMessage);
}

LocalImageHeader _checkedHeader(String mime, int width, int height) {
  if (width < 1 ||
      height < 1 ||
      width > kLocalMaxImageDimension ||
      height > kLocalMaxImageDimension ||
      width * height > kLocalMaxImagePixels) {
    throw const LocalMediaException(kLocalInvalidImageMessage);
  }
  return LocalImageHeader(mimeType: mime, width: width, height: height);
}

int _u32be(Uint8List b, int o) =>
    (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];

(int, int) _readJpegSof(Uint8List bytes) {
  var offset = 2;
  while (offset < bytes.length - 2) {
    if (bytes[offset++] != 0xff) break;
    while (offset < bytes.length && bytes[offset] == 0xff) {
      offset++;
    }
    if (offset >= bytes.length) break;
    final marker = bytes[offset++];
    if (marker == 0xda || marker == 0xd9) break;
    if (marker == 0x01 || (marker >= 0xd0 && marker <= 0xd7)) continue;
    if (offset + 2 > bytes.length) break;
    final length = (bytes[offset] << 8) | bytes[offset + 1];
    if (length < 2 || offset + length > bytes.length) break;
    if (const <int>{
      0xc0,
      0xc1,
      0xc2,
      0xc3,
      0xc5,
      0xc6,
      0xc7,
      0xc9,
      0xca,
      0xcb,
      0xcd,
      0xce,
      0xcf,
    }.contains(marker)) {
      if (length < 8) break;
      final height = (bytes[offset + 3] << 8) | bytes[offset + 4];
      final width = (bytes[offset + 5] << 8) | bytes[offset + 6];
      return (width, height);
    }
    offset += length;
  }
  throw const LocalMediaException(kLocalInvalidImageMessage);
}

(int, int) _readWebpDimensions(Uint8List bytes) {
  if (bytes.length < 30) {
    throw const LocalMediaException(kLocalInvalidImageMessage);
  }
  final chunk = String.fromCharCodes(bytes.sublist(12, 16));
  if (chunk == 'VP8X' && bytes.length >= 30) {
    final width = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
    final height = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
    return (width, height);
  }
  if (chunk == 'VP8L' && bytes.length >= 25 && bytes[20] == 0x2f) {
    final b0 = bytes[21];
    final b1 = bytes[22];
    final b2 = bytes[23];
    final b3 = bytes[24];
    final width = 1 + (((b1 & 0x3f) << 8) | b0);
    final height = 1 + (((b3 & 0x0f) << 10) | (b2 << 2) | ((b1 & 0xc0) >> 6));
    return (width, height);
  }
  if (chunk == 'VP8 ' && bytes.length >= 30) {
    if (bytes[23] == 0x9d && bytes[24] == 0x01 && bytes[25] == 0x2a) {
      final width = (bytes[26] | (bytes[27] << 8)) & 0x3fff;
      final height = (bytes[28] | (bytes[29] << 8)) & 0x3fff;
      return (width, height);
    }
  }
  throw const LocalMediaException(kLocalInvalidImageMessage);
}

/// Result returned when an image is picked or pasted from the browser.
final class LocalImageSelection {
  const LocalImageSelection({
    required this.base64Jpeg,
    required this.rawByteLength,
  });

  final String base64Jpeg;
  final int rawByteLength;
}

/// Contract for local file picking, compression, and clipboard image paste.
/// Injectable for widget/unit tests without browser globals.
abstract interface class LocalEditorImageAdapter {
  /// Opens a file chooser and compresses the chosen image to JPEG within
  /// `maxBytes` (capped at `kLocalMaxNewImageBytes`). Cancellation returns null.
  Future<LocalImageSelection?> pickAndCompressImage({required int maxBytes});

  /// Compresses raw image bytes (e.g. from clipboard paste) through the exact
  /// same validation and compression path as file picking.
  Future<LocalImageSelection> compressImageBytes(
    Uint8List bytes, {
    required int maxBytes,
  });

  /// Registers a DOM paste listener for supported image clipboard payloads
  /// while the editor is mounted. When [canHandlePaste] returns false, the
  /// event is ignored without calling `preventDefault()`.
  void Function() listenForImagePaste(
    void Function(Future<Uint8List> Function() readBytes) onImage, {
    bool Function()? canHandlePaste,
  });
}

LocalEditorImageAdapter createLocalEditorImageAdapter() =>
    createPlatformLocalImageAdapter();
