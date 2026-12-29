import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_tokens.dart';

/// Read-only zoomable image viewer modal for the local browser workspace (C43).
///
/// Matches Atomic Notes App `35b32609` `note_image_viewer.dart`:
/// - Black backdrop with 44 px circular controls inside 48 px targets.
/// - Image-proportional sizing within safe screen bounds (`applyBoxFit`).
/// - Pinch / button zoom (`1x`–`5x`), double-tap toggle, and explicit
///   `Reset zoom` semantics button (`onTap` wired).
/// - Escape closes the dialog safely; `Remove image` closes the viewer first so
///   the editor owns the confirmation dialog with `Cancel` as default.
/// - Evicts the decoded [MemoryImage] on dispose/swap to release resources.
class LocalNoteImageViewer extends StatefulWidget {
  const LocalNoteImageViewer({
    required this.bytes,
    this.imageIndex,
    this.imageCount,
    this.onRemove,
    super.key,
  });

  final Uint8List bytes;
  final int? imageIndex;
  final int? imageCount;
  final VoidCallback? onRemove;

  @override
  State<LocalNoteImageViewer> createState() => _LocalNoteImageViewerState();
}

class _LocalNoteImageViewerState extends State<LocalNoteImageViewer> {
  final TransformationController _transform = TransformationController();
  late MemoryImage _provider;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  Size? _imageSize;
  Size? _viewport;
  bool _failed = false;

  static const Color _backdrop = AtomicPalette.black;
  static const Color _content = AppColors.paper;
  static const Color _muted = Color(0xFFB4B6BC);
  static const Color _disabled = Color(0xFF6B6E75);
  static final Color _translucent = _content.withValues(alpha: 0.14);
  static const String _hintText =
      'Pinch or use the buttons to zoom, up to 5×. Double-tap to fit.';

  @override
  void initState() {
    super.initState();
    _provider = MemoryImage(widget.bytes);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_imageSize == null && !_failed && _stream == null) _resolveImage();
  }

  @override
  void didUpdateWidget(LocalNoteImageViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.bytes, widget.bytes)) {
      _detachListener();
      _release();
      _provider = MemoryImage(widget.bytes);
      _imageSize = null;
      _failed = false;
      _resetZoom();
      _resolveImage();
    }
  }

  void _resolveImage() {
    _stream = _provider.resolve(createLocalImageConfiguration(context));
    _listener = ImageStreamListener(
      (ImageInfo info, bool _) {
        final size =
            Size(info.image.width.toDouble(), info.image.height.toDouble());
        info.dispose();
        _detachListener();
        if (mounted) setState(() => _imageSize = size);
      },
      onError: (Object _, StackTrace? __) {
        _detachListener();
        if (mounted) setState(() => _failed = true);
      },
    );
    _stream!.addListener(_listener!);
  }

  void _detachListener() {
    if (_stream != null && _listener != null) {
      _stream!.removeListener(_listener!);
    }
    _stream = null;
    _listener = null;
  }

  void _release() {
    PaintingBinding.instance.imageCache.evict(_provider, includeLive: false);
  }

  @override
  void dispose() {
    _detachListener();
    _release();
    _transform.dispose();
    super.dispose();
  }

  void _resetZoom() {
    _transform.value = Matrix4.identity();
  }

  void _zoom(double factor) {
    final viewport = _viewport;
    if (viewport == null) return;
    final current = _transform.value;
    final oldScale = current.getMaxScaleOnAxis();
    final scale = (oldScale * factor).clamp(1.0, 5.0);
    final ratio = scale / oldScale;
    final translation = current.getTranslation();
    final x = (viewport.width / 2 * (1 - ratio) + translation.x * ratio)
        .clamp(viewport.width * (1 - scale), 0.0);
    final y = (viewport.height / 2 * (1 - ratio) + translation.y * ratio)
        .clamp(viewport.height * (1 - scale), 0.0);
    _transform.value = Matrix4.diagonal3Values(scale, scale, 1)
      ..setTranslationRaw(x, y, 0);
  }

  void _toggleDoubleTapZoom() {
    final scale = _transform.value.getMaxScaleOnAxis();
    if (scale > 1.01) {
      _resetZoom();
    } else {
      _zoom(2.0);
    }
  }

  String _zoomLabel(double scale) {
    if (scale <= 1.01) return 'Fit';
    final rounded = (scale * 10).round() / 10;
    return '${rounded == rounded.roundToDouble() ? rounded.toInt() : rounded}×';
  }

  String _headerTitle(String zoomText) {
    final idx = widget.imageIndex;
    final count = widget.imageCount;
    if (idx != null && count != null && count > 1) {
      return 'Image $idx of $count · $zoomText';
    }
    return 'Image · $zoomText';
  }

  Widget _control(
    String label,
    IconData icon,
    VoidCallback? action, {
    Color? foreground,
    Color? background,
    bool autofocus = false,
  }) =>
      MergeSemantics(
        child: Tooltip(
          message: label,
          child: SizedBox.square(
            dimension: 48,
            child: Center(
              child: IconButton(
                autofocus: autofocus,
                onPressed: action,
                style: IconButton.styleFrom(
                  minimumSize: const Size(44, 44),
                  fixedSize: const Size(44, 44),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.padded,
                  foregroundColor: foreground ?? _content,
                  backgroundColor: background ?? _translucent,
                  disabledForegroundColor: _disabled,
                  disabledBackgroundColor: Colors.transparent,
                  shape: const CircleBorder(),
                ).copyWith(
                  side: WidgetStateProperty.resolveWith<BorderSide?>(
                    (states) => states.contains(WidgetState.focused)
                        ? const BorderSide(color: _content, width: 2)
                        : null,
                  ),
                ),
                icon: Icon(icon, size: 22),
              ),
            ),
          ),
        ),
      );

  Widget _resetPill(String zoomText, bool enabled) {
    const label = 'Reset zoom';
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: enabled,
        label: label,
        value: zoomText,
        onTap: enabled ? _resetZoom : null,
        child: Tooltip(
          message: label,
          excludeFromSemantics: true,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: Center(
              child: FilledButton(
                onPressed: enabled ? _resetZoom : null,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(56, 44),
                  padding: const EdgeInsets.symmetric(horizontal: AppSpace.md),
                  backgroundColor: _content,
                  foregroundColor: _backdrop,
                  disabledBackgroundColor: _translucent,
                  disabledForegroundColor: _disabled,
                  shape: const StadiumBorder(),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  elevation: 0,
                ).copyWith(
                  backgroundColor: WidgetStateProperty.resolveWith<Color?>(
                    (states) {
                      if (states.contains(WidgetState.disabled)) {
                        return _translucent;
                      }
                      if (states.contains(WidgetState.focused)) {
                        return _backdrop;
                      }
                      return _content;
                    },
                  ),
                  foregroundColor: WidgetStateProperty.resolveWith<Color?>(
                    (states) {
                      if (states.contains(WidgetState.disabled)) {
                        return _disabled;
                      }
                      if (states.contains(WidgetState.focused)) {
                        return _content;
                      }
                      return _backdrop;
                    },
                  ),
                  side: WidgetStateProperty.resolveWith<BorderSide?>(
                    (states) => states.contains(WidgetState.focused)
                        ? const BorderSide(color: _content, width: 2)
                        : null,
                  ),
                ),
                child: ExcludeSemantics(
                  child: Text(
                    zoomText,
                    maxLines: 1,
                    softWrap: false,
                    textScaler: MediaQuery.textScalerOf(context)
                        .clamp(maxScaleFactor: 1.5),
                    style: AppType.labelMono.copyWith(
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final viewPadding = MediaQuery.viewPaddingOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final safeBottom = math.max(0.0, viewPadding.bottom - viewInsets.bottom);
    final insetPadding = EdgeInsets.fromLTRB(
      math.max(AppSpace.md, viewPadding.left + AppSpace.sm),
      math.max(AppSpace.md, viewPadding.top + AppSpace.sm),
      math.max(AppSpace.md, viewPadding.right + AppSpace.sm),
      math.max(AppSpace.md, safeBottom + AppSpace.sm),
    );
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            Navigator.of(context).pop(),
      },
      child: FocusScope(
        autofocus: true,
        child: Dialog(
          backgroundColor: _backdrop,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          insetPadding: insetPadding,
          shape: const RoundedRectangleBorder(borderRadius: AppRadius.lg),
          clipBehavior: Clip.antiAlias,
          child: LayoutBuilder(
            builder: (context, bounds) {
              final pillScaler =
                  MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.5);
              final pillPainter = TextPainter(
                text: const TextSpan(text: '2.5×', style: AppType.labelMono),
                textDirection: Directionality.of(context),
                textScaler: pillScaler,
                maxLines: 1,
              )..layout();
              final pillMinWidth =
                  math.max(56.0, pillPainter.width + AppSpace.md * 2 + 4.0);
              pillPainter.dispose();
              final capsuleMinWidth = 48.0 * 2 + 8.0 + 12.0 + pillMinWidth;
              final minDialogWidth =
                  math.max(248.0, capsuleMinWidth + AppSpace.md * 2);
              final minContentWidth = math.min(bounds.maxWidth, minDialogWidth);
              final showHint = bounds.maxHeight >= 460 &&
                  MediaQuery.textScalerOf(context).scale(1) <= 1.6;
              var hintHeight = 0.0;
              if (showHint) {
                final hintPainter = TextPainter(
                  text: TextSpan(
                    text: _hintText,
                    style: AppType.bodySm.copyWith(color: _muted),
                  ),
                  textDirection: Directionality.of(context),
                  textScaler: MediaQuery.textScalerOf(context),
                  maxLines: 2,
                )..layout(
                    maxWidth: math.max(1.0, minContentWidth - AppSpace.md * 2),
                  );
                hintHeight = hintPainter.height + AppSpace.sm;
                hintPainter.dispose();
              }
              final chromeHeight =
                  48.0 + 60.0 + hintHeight + AppSpace.sm * 2 + AppSpace.md * 2;
              final maxWidth = math.max(1.0, bounds.maxWidth - AppSpace.md * 2);
              final maxHeight = math.max(48.0, bounds.maxHeight - chromeHeight);
              final size = _imageSize;
              final fitted = size == null
                  ? Size(math.min(maxWidth, 240), math.min(maxHeight, 120))
                  : applyBoxFit(BoxFit.contain, size, Size(maxWidth, maxHeight))
                      .destination;
              if (_viewport != fitted) {
                final previous = _viewport;
                _viewport = fitted;
                if (previous != null) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _resetZoom();
                  });
                }
              }
              final contentWidth = math.min(
                bounds.maxWidth,
                math.max(fitted.width + AppSpace.md * 2, minContentWidth),
              );

              Widget buildViewport() {
                if (_failed) {
                  return Center(
                    heightFactor: 1,
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        'Image could not be displayed.',
                        textAlign: TextAlign.center,
                        style: AppType.bodyMd.copyWith(color: _content),
                      ),
                    ),
                  );
                }
                if (size == null) {
                  final reduceMotion = MediaQuery.disableAnimationsOf(context);
                  return SizedBox(
                    width: fitted.width,
                    height: fitted.height,
                    child: Center(
                      child: reduceMotion
                          ? Semantics(
                              liveRegion: true,
                              child: Text(
                                'Loading image…',
                                style: AppType.bodySm.copyWith(color: _content),
                              ),
                            )
                          : const CircularProgressIndicator(
                              semanticsLabel: 'Loading image',
                              color: _content,
                            ),
                    ),
                  );
                }
                return SizedBox.fromSize(
                  size: fitted,
                  child: GestureDetector(
                    onDoubleTap: _toggleDoubleTapZoom,
                    child: ClipRRect(
                      borderRadius: AppRadius.sm,
                      child: InteractiveViewer(
                        transformationController: _transform,
                        minScale: 1,
                        maxScale: 5,
                        child: Image(
                          image: _provider,
                          width: fitted.width,
                          height: fitted.height,
                          fit: BoxFit.contain,
                          semanticLabel: 'Full size note image',
                          errorBuilder: (_, __, ___) => Center(
                            heightFactor: 1,
                            child: Text(
                              'Image could not be displayed.',
                              textAlign: TextAlign.center,
                              style: AppType.bodyMd.copyWith(color: _content),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }

              final column = Padding(
                padding: const EdgeInsets.all(AppSpace.md),
                child: ValueListenableBuilder<Matrix4>(
                  valueListenable: _transform,
                  builder: (context, transform, _) {
                    final scale = transform.getMaxScaleOnAxis();
                    final zoomText = _zoomLabel(scale);
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            _control(
                              'Close image',
                              Icons.close,
                              () => Navigator.of(context).pop(),
                              autofocus: true,
                            ),
                            Expanded(
                              child: Semantics(
                                namesRoute: true,
                                header: true,
                                child: Text(
                                  _headerTitle(zoomText),
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppType.bodySm.copyWith(
                                    color: _muted,
                                    fontFeatures: const <FontFeature>[
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            if (widget.onRemove != null)
                              _control(
                                'Remove image',
                                Icons.delete_outline,
                                () {
                                  Navigator.of(context).pop();
                                  widget.onRemove!();
                                },
                                foreground: const Color(0xFFFF8A80),
                              )
                            else
                              const SizedBox.square(dimension: 48),
                          ],
                        ),
                        const SizedBox(height: AppSpace.sm),
                        buildViewport(),
                        if (showHint) ...<Widget>[
                          const SizedBox(height: AppSpace.sm),
                          Text(
                            _hintText,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppType.bodySm.copyWith(color: _muted),
                          ),
                        ],
                        const SizedBox(height: AppSpace.sm),
                        Container(
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: _translucent,
                            borderRadius: AppRadius.chip,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              _control(
                                'Zoom out',
                                Icons.remove,
                                size != null && scale > 1.01
                                    ? () => _zoom(1 / 1.5)
                                    : null,
                                background: Colors.transparent,
                              ),
                              const SizedBox(width: AppSpace.xs),
                              _resetPill(zoomText, size != null),
                              const SizedBox(width: AppSpace.xs),
                              _control(
                                'Zoom in',
                                Icons.add,
                                size != null && scale < 5
                                    ? () => _zoom(1.5)
                                    : null,
                                background: Colors.transparent,
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  },
                ),
              );

              return SingleChildScrollView(
                child: SizedBox(width: contentWidth, child: column),
              );
            },
          ),
        ),
      ),
    );
  }
}
