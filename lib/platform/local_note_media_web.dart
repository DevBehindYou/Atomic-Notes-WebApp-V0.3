import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'local_note_document.dart';
import 'local_note_media.dart';

@JS('document')
external JSObject get _document;

@JS('window')
external JSObject get _window;

@JS('URL')
external _UrlStatic get _urlApi;

extension type _UrlStatic._(JSObject _) implements JSObject {
  external JSString createObjectURL(JSObject blob);
  external void revokeObjectURL(JSString url);
}

@JS('Blob')
extension type _Blob._(JSObject _) implements JSObject {
  external factory _Blob(JSArray<JSAny?> parts, JSObject options);
  external int get size;
  external JSPromise<JSArrayBuffer> arrayBuffer();
}

@JS('createImageBitmap')
external JSPromise<_ImageBitmap> _createImageBitmap(
  JSObject source, [
  JSObject? options,
]);

extension type _ImageBitmap._(JSObject _) implements JSObject {
  external int get width;
  external int get height;
  external void close();
}

extension type _CanvasElement._(JSObject _) implements JSObject {
  external int get width;
  external set width(int v);
  external int get height;
  external set height(int v);
  external _CanvasContext2D? getContext(JSString type);
  external void toBlob(
    JSFunction callback, [
    JSString? mimeType,
    JSNumber? quality,
  ]);
}

extension type _CanvasContext2D._(JSObject _) implements JSObject {
  external set fillStyle(JSString v);
  external void fillRect(num x, num y, num w, num h);
  external void drawImage(
    JSObject image,
    num dx,
    num dy,
    num dw,
    num dh,
  );
}

extension type _FileInputElement._(JSObject _) implements JSObject {
  external set type(JSString v);
  external set accept(JSString v);
  external set multiple(JSBoolean v);
  external _StyleDecl get style;
  external _FileList? get files;
  external void click();
  external void remove();
  external void addEventListener(JSString type, JSFunction listener);
  external void removeEventListener(JSString type, JSFunction listener);
}

extension type _StyleDecl._(JSObject _) implements JSObject {
  external set display(JSString v);
}

extension type _FileList._(JSObject _) implements JSObject {
  external int get length;
  external _Blob? item(int index);
}

extension type _ClipboardEvent._(JSObject _) implements JSObject {
  external JSObject? get clipboardData;
  external void preventDefault();
}

final class _WebLocalImageAdapter implements LocalEditorImageAdapter {
  bool _picking = false;

  @override
  Future<LocalImageSelection?> pickAndCompressImage({
    required int maxBytes,
  }) async {
    if (maxBytes <= 0) {
      throw const LocalMediaException(
        'This note has no room for another image.',
      );
    }
    if (_picking) {
      throw const LocalMediaException(
        'Finish the current image selection first.',
      );
    }
    _picking = true;
    try {
      final bytes = await _pickFileBytes();
      if (bytes == null) return null;
      return await compressImageBytes(bytes, maxBytes: maxBytes);
    } finally {
      _picking = false;
    }
  }

  Future<Uint8List?> _pickFileBytes() async {
    final input = _document.callMethodVarArgs<JSObject>(
      'createElement'.toJS,
      <JSAny?>['input'.toJS],
    ) as _FileInputElement;
    input.type = 'file'.toJS;
    input.accept = 'image/jpeg,image/png,image/webp,image/gif'.toJS;
    input.multiple = false.toJS;
    input.style.display = 'none'.toJS;

    final body = _document.getProperty<JSObject?>('body'.toJS);
    body?.callMethodVarArgs<JSAny?>('appendChild'.toJS, <JSAny?>[input]);

    final completer = Completer<_Blob?>();
    Timer? cancelFallback;

    void finish(_Blob? file) {
      cancelFallback?.cancel();
      if (!completer.isCompleted) completer.complete(file);
    }

    late final JSFunction onChange;
    late final JSFunction onCancel;
    late final JSFunction onWindowFocus;

    onChange = ((JSAny? _) {
      final files = input.files;
      if (files == null || files.length == 0) {
        finish(null);
      } else {
        finish(files.item(0));
      }
    }).toJS;
    onCancel = ((JSAny? _) => finish(null)).toJS;
    onWindowFocus = ((JSAny? _) {
      cancelFallback?.cancel();
      cancelFallback = Timer(const Duration(milliseconds: 350), () {
        if (!completer.isCompleted) {
          final files = input.files;
          finish(files != null && files.length > 0 ? files.item(0) : null);
        }
      });
    }).toJS;

    input.addEventListener('change'.toJS, onChange);
    input.addEventListener('cancel'.toJS, onCancel);
    _window.callMethodVarArgs<JSAny?>(
      'addEventListener'.toJS,
      <JSAny?>['focus'.toJS, onWindowFocus],
    );

    try {
      input.click();
      final blob = await completer.future;
      if (blob == null) return null;
      if (blob.size > kLocalMaxSourceImageBytes) {
        throw const LocalMediaException('Choose a smaller image (under 8 MB).');
      }
      final buffer = await blob.arrayBuffer().toDart;
      return buffer.toDart.asUint8List();
    } finally {
      cancelFallback?.cancel();
      input.removeEventListener('change'.toJS, onChange);
      input.removeEventListener('cancel'.toJS, onCancel);
      _window.callMethodVarArgs<JSAny?>(
        'removeEventListener'.toJS,
        <JSAny?>['focus'.toJS, onWindowFocus],
      );
      input.remove();
    }
  }

  @override
  Future<LocalImageSelection> compressImageBytes(
    Uint8List bytes, {
    required int maxBytes,
  }) async {
    final targetMax = maxBytes.clamp(1, kLocalMaxNewImageBytes);
    final header = inspectLocalImageHeader(bytes);
    final blobOpts = JSObject()..setProperty('type'.toJS, header.mimeType.toJS);
    final blob = _Blob(<JSAny?>[bytes.toJS].toJS, blobOpts);
    final decoded = await _decodeBitmapWithOrientation(blob, header);
    try {
      final sourceW = decoded.width;
      final sourceH = decoded.height;
      if (sourceW < 1 ||
          sourceH < 1 ||
          sourceW > kLocalMaxImageDimension ||
          sourceH > kLocalMaxImageDimension ||
          sourceW * sourceH > kLocalMaxImagePixels) {
        throw const LocalMediaException(kLocalInvalidImageMessage);
      }
      final longest = sourceW >= sourceH ? sourceW : sourceH;
      final startLongest = longest > kLocalTargetImageDimension
          ? kLocalTargetImageDimension
          : longest;
      final dimensions = <int>{
        startLongest,
        768,
        512,
        384,
        256,
        192,
        128,
      };
      const qualities = <double>[0.85, 0.75, 0.65, 0.50, 0.40];
      for (final dim in dimensions) {
        if (dim > startLongest) continue;
        final scale = longest <= dim ? 1.0 : dim / longest;
        final w = (sourceW * scale).round().clamp(1, sourceW);
        final h = (sourceH * scale).round().clamp(1, sourceH);
        final canvas = _document.callMethodVarArgs<JSObject>(
          'createElement'.toJS,
          <JSAny?>['canvas'.toJS],
        ) as _CanvasElement;
        canvas.width = w;
        canvas.height = h;
        try {
          final ctx = canvas.getContext('2d'.toJS);
          if (ctx == null) {
            throw const LocalMediaException(
              'Image processing is unavailable in this browser.',
            );
          }
          // Flatten onto opaque white so transparent PNG/WebP/GIF images never
          // turn black and EXIF/GPS metadata is stripped in fresh pixels.
          ctx.fillStyle = '#FFFFFF'.toJS;
          ctx.fillRect(0, 0, w, h);
          ctx.drawImage(decoded.drawable, 0, 0, w, h);
          for (final q in qualities) {
            final jpeg = await _canvasToJpegBytes(canvas, q);
            if (jpeg != null && jpeg.length <= targetMax) {
              final b64 = base64Encode(jpeg);
              // Confirm canonical JPEG bounds match the shared reader contract.
              final verified =
                  LocalNoteImageContent.decode(b64, maxBytes: targetMax);
              return LocalImageSelection(
                base64Jpeg: b64,
                rawByteLength: verified.length,
              );
            }
          }
        } finally {
          canvas.width = 0;
          canvas.height = 0;
        }
      }
      throw const LocalMediaException(
        'This image could not fit within 60 KB and the note’s remaining image space. Choose a smaller image or remove another image.',
      );
    } finally {
      decoded.dispose();
    }
  }

  Future<_DecodedImage> _decodeBitmapWithOrientation(
    _Blob blob,
    LocalImageHeader header,
  ) async {
    try {
      final opts = JSObject()
        ..setProperty('imageOrientation'.toJS, 'from-image'.toJS);
      final bitmap = await _createImageBitmap(blob, opts).toDart;
      return _DecodedImage(
        drawable: bitmap,
        width: bitmap.width,
        height: bitmap.height,
        dispose: () => bitmap.close(),
      );
    } catch (_) {
      // Fallback via HTMLImageElement + revoked object URL.
      final url = _urlApi.createObjectURL(blob);
      final img = _document.callMethodVarArgs<JSObject>(
        'createElement'.toJS,
        <JSAny?>['img'.toJS],
      );
      final completer = Completer<void>();
      late final JSFunction onLoad;
      late final JSFunction onError;
      onLoad = ((JSAny? _) {
        if (!completer.isCompleted) completer.complete();
      }).toJS;
      onError = ((JSAny? _) {
        if (!completer.isCompleted) {
          completer.completeError(
            const LocalMediaException(
              'The image could not be read. Choose another image.',
            ),
          );
        }
      }).toJS;
      img.callMethodVarArgs<JSAny?>(
        'addEventListener'.toJS,
        <JSAny?>['load'.toJS, onLoad],
      );
      img.callMethodVarArgs<JSAny?>(
        'addEventListener'.toJS,
        <JSAny?>['error'.toJS, onError],
      );
      try {
        img.setProperty('src'.toJS, url);
        await completer.future;
        final w =
            (img.getProperty<JSNumber?>('naturalWidth'.toJS)?.toDartInt) ??
                header.width;
        final h =
            (img.getProperty<JSNumber?>('naturalHeight'.toJS)?.toDartInt) ??
                header.height;
        return _DecodedImage(
          drawable: img,
          width: w,
          height: h,
          dispose: () {
            img.setProperty('src'.toJS, ''.toJS);
            _urlApi.revokeObjectURL(url);
          },
        );
      } catch (error) {
        _urlApi.revokeObjectURL(url);
        if (error is LocalMediaException) rethrow;
        throw const LocalMediaException(
          'The image could not be read. Choose another image.',
        );
      } finally {
        img.callMethodVarArgs<JSAny?>(
          'removeEventListener'.toJS,
          <JSAny?>['load'.toJS, onLoad],
        );
        img.callMethodVarArgs<JSAny?>(
          'removeEventListener'.toJS,
          <JSAny?>['error'.toJS, onError],
        );
      }
    }
  }

  Future<Uint8List?> _canvasToJpegBytes(
    _CanvasElement canvas,
    double quality,
  ) async {
    final completer = Completer<_Blob?>();
    canvas.toBlob(
      ((JSAny? blob) {
        if (!completer.isCompleted) {
          completer.complete(blob as _Blob?);
        }
      }).toJS,
      'image/jpeg'.toJS,
      quality.toJS,
    );
    final blob = await completer.future;
    if (blob == null) return null;
    final buf = await blob.arrayBuffer().toDart;
    return buf.toDart.asUint8List();
  }

  @override
  void Function() listenForImagePaste(
    void Function(Future<Uint8List> Function() readBytes) onImage, {
    bool Function()? canHandlePaste,
  }) {
    final listener = ((JSAny? rawEvent) {
      if (rawEvent == null) return;
      final event = rawEvent as _ClipboardEvent;
      final alreadyPrevented =
          event.getProperty<JSBoolean?>('defaultPrevented'.toJS)?.toDart ??
              false;
      if (alreadyPrevented) return;
      if (canHandlePaste != null && !canHandlePaste()) return;
      final data = event.clipboardData;
      if (data == null) return;

      void consumeBlob(_Blob file) {
        event.preventDefault();
        onImage(() async {
          if (file.size > kLocalMaxSourceImageBytes) {
            throw const LocalMediaException(
              'Choose a smaller image (under 8 MB).',
            );
          }
          final buf = await file.arrayBuffer().toDart;
          return buf.toDart.asUint8List();
        });
      }

      final items = data.getProperty<JSObject?>('items'.toJS);
      final itemCount =
          items?.getProperty<JSNumber?>('length'.toJS)?.toDartInt ?? 0;
      if (items != null && itemCount > 0) {
        for (var i = 0; i < itemCount; i++) {
          // DataTransferItemList has no `.item()` method; use indexed access.
          final itemObj = items.getProperty<JSObject?>('$i'.toJS);
          if (itemObj == null) continue;
          final kind = itemObj.getProperty<JSString?>('kind'.toJS)?.toDart;
          if (kind != 'file') continue;
          final rawType =
              (itemObj.getProperty<JSString?>('type'.toJS)?.toDart ?? '')
                  .trim()
                  .toLowerCase();
          if (rawType.isNotEmpty &&
              !kLocalSupportedImageMimeTypes.contains(rawType)) {
            continue;
          }
          final getAsFileProp = itemObj.getProperty<JSAny?>('getAsFile'.toJS);
          if (!getAsFileProp.isA<JSFunction>()) continue;
          final file = itemObj.callMethodVarArgs<JSObject?>(
            'getAsFile'.toJS,
            const <JSAny?>[],
          ) as _Blob?;
          if (file == null) continue;
          if (rawType.isEmpty) {
            final fileType =
                (file.getProperty<JSString?>('type'.toJS)?.toDart ?? '')
                    .trim()
                    .toLowerCase();
            if (!kLocalSupportedImageMimeTypes.contains(fileType)) continue;
          }
          consumeBlob(file);
          return;
        }
        return;
      }

      final files = data.getProperty<JSObject?>('files'.toJS);
      final fileCount =
          files?.getProperty<JSNumber?>('length'.toJS)?.toDartInt ?? 0;
      if (files != null && fileCount > 0) {
        for (var i = 0; i < fileCount; i++) {
          final file = files.getProperty<JSObject?>('$i'.toJS) as _Blob?;
          if (file == null) continue;
          final fileType =
              (file.getProperty<JSString?>('type'.toJS)?.toDart ?? '')
                  .trim()
                  .toLowerCase();
          if (!kLocalSupportedImageMimeTypes.contains(fileType)) continue;
          consumeBlob(file);
          return;
        }
      }
    }).toJS;

    _document.callMethodVarArgs<JSAny?>(
      'addEventListener'.toJS,
      <JSAny?>['paste'.toJS, listener],
    );
    return () {
      _document.callMethodVarArgs<JSAny?>(
        'removeEventListener'.toJS,
        <JSAny?>['paste'.toJS, listener],
      );
    };
  }
}

final class _DecodedImage {
  const _DecodedImage({
    required this.drawable,
    required this.width,
    required this.height,
    required this.dispose,
  });

  final JSObject drawable;
  final int width;
  final int height;
  final void Function() dispose;
}

LocalEditorImageAdapter createPlatformLocalImageAdapter() =>
    _WebLocalImageAdapter();
