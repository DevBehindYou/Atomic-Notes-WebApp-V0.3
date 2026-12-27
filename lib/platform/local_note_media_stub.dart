import 'dart:typed_data';

import 'local_note_media.dart';

final class _UnsupportedLocalImageAdapter implements LocalEditorImageAdapter {
  const _UnsupportedLocalImageAdapter();

  @override
  Future<LocalImageSelection?> pickAndCompressImage({
    required int maxBytes,
  }) async {
    throw const LocalMediaException(
      'Image selection is only available in browser mode.',
    );
  }

  @override
  Future<LocalImageSelection> compressImageBytes(
    Uint8List bytes, {
    required int maxBytes,
  }) async {
    throw const LocalMediaException(
      'Image compression is only available in browser mode.',
    );
  }

  @override
  void Function() listenForImagePaste(
    void Function(Future<Uint8List> Function() readBytes) onImage, {
    bool Function()? canHandlePaste,
  }) =>
      () {};
}

LocalEditorImageAdapter createPlatformLocalImageAdapter() =>
    const _UnsupportedLocalImageAdapter();
