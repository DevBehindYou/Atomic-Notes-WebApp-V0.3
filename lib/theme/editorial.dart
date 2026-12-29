import 'package:flutter/material.dart';
import 'dart:ui' as ui;
import 'package:flutter/services.dart';
import 'app_tokens.dart';

/// Surface shared by the gate, account screens and both workspace modes.
class EditorialModule extends StatelessWidget {
  const EditorialModule(
      {required this.child,
      this.margin,
      this.padding = const EdgeInsets.all(AppSpace.modulePadding),
      this.fill,
      this.accent = false,
      super.key});
  final Widget child;
  final Color? fill;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;
  final bool accent;
  @override
  Widget build(BuildContext context) => Container(
      margin: margin,
      padding: padding,
      decoration: BoxDecoration(
          color: fill ?? context.colors.surface,
          borderRadius: AppRadius.std,
          border: accent
              ? Border.all(color: context.colors.accentText, width: 2)
              : null),
      child: child);
}

class MonoLabel extends StatelessWidget {
  const MonoLabel(this.text,
      {this.color, this.small = false, this.align, super.key});
  final String text;
  final Color? color;
  final bool small;
  final TextAlign? align;
  @override
  Widget build(BuildContext context) => Text(text.toUpperCase(),
      textAlign: align,
      style: (small ? AppType.labelMonoSm : AppType.label)
          .copyWith(color: color ?? context.colors.textSecondary));
}

class EditorialHeading extends StatelessWidget {
  const EditorialHeading(this.text,
      {this.style = AppType.headlineMd, this.maxLines, super.key});
  final String text;
  final TextStyle style;
  final int? maxLines;
  @override
  Widget build(BuildContext context) => Text(text,
      style: style,
      maxLines: maxLines,
      overflow: maxLines == null ? null : TextOverflow.ellipsis);
}

class EditorialWorkspaceTitle extends StatelessWidget {
  const EditorialWorkspaceTitle(
      {required this.section,
      required this.title,
      this.compact = false,
      super.key});
  final String section, title;
  final bool compact;
  @override
  Widget build(BuildContext context) => Semantics(
      header: true,
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!compact && section.isNotEmpty)
              Text(section,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.labelMonoSm
                      .copyWith(color: context.colors.textSecondary)),
            FittedBox(
                fit: BoxFit.scaleDown,
                alignment: AlignmentDirectional.centerStart,
                child: Text(title,
                    style: compact ? AppType.headlineSm : AppType.headlineMd,
                    maxLines: 1)),
          ]));
}

class HairRule extends StatelessWidget {
  const HairRule({super.key});
  @override
  Widget build(BuildContext context) =>
      Container(height: AppStroke.rule, color: context.colors.outline);
}

class SectionHeader extends StatelessWidget {
  const SectionHeader(this.label, {super.key});
  final String label;
  @override
  Widget build(BuildContext context) => Semantics(
      header: true,
      child: Text(label.toUpperCase(),
          style: AppType.labelMonoSm.copyWith(
              color: context.colors.textSecondary, letterSpacing: 0.8)));
}

class DataChip extends StatelessWidget {
  const DataChip(this.label,
      {this.active = false, this.activeColor, super.key});
  final String label;
  final bool active;
  final Color? activeColor;
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return DecoratedBox(
        decoration: BoxDecoration(
            borderRadius: AppRadius.chip,
            color: active ? (activeColor ?? c.inverseSurface) : c.surfaceInset),
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            child: Text(label.toUpperCase(),
                style: AppType.labelMonoSm
                    .copyWith(color: active ? c.onInverse : c.textSecondary))));
  }
}

/// The original bundled Android mascot. Decode one frame to avoid a continuous idle animation.
class MascotStage extends StatelessWidget {
  const MascotStage({this.size = 72, super.key});
  final double size;
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
      child: Container(
          height: size,
          width: size,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
              shape: BoxShape.circle, color: context.colors.mascotStage),
          child: Padding(
              padding: EdgeInsets.all(size * .08),
              child: const _MascotFrame())));
}

class _MascotFrame extends StatefulWidget {
  const _MascotFrame();
  @override
  State<_MascotFrame> createState() => _MascotFrameState();
}

class _MascotFrameState extends State<_MascotFrame> {
  late final Future<RawImage> frame = _load();
  Future<RawImage> _load() async {
    final bytes = await rootBundle.load('assets/vaulty.gif');
    final codec = await ui.instantiateImageCodec(Uint8List.sublistView(bytes),
        targetWidth: 192);
    try {
      final image = (await codec.getNextFrame()).image;
      if (!mounted) {
        image.dispose();
        return const RawImage();
      }
      _image = image;
      return RawImage(image: image, fit: BoxFit.contain);
    } finally {
      codec.dispose();
    }
  }

  ui.Image? _image;
  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<RawImage>(
      future: frame,
      builder: (context, snapshot) =>
          snapshot.data ??
          const Icon(Icons.view_in_ar_outlined,
              color: AtomicPalette.black, size: 32));
}
