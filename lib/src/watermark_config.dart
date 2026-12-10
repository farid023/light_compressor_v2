import 'package:flutter/widgets.dart';

/// How the watermark is positioned on the video frame.
enum WatermarkPositionMode {
  /// Stays at a single [WatermarkConfig.alignment] for the whole video.
  fixed,

  /// Jumps between the four corners on each appearance (or interval), never
  /// picking the same corner twice in a row.
  randomCorner,

  /// Jumps to a random `(x, y)` inside the safe margin bounds on each
  /// appearance (or interval).
  randomEverywhere,
}

/// Anchor alignment used when [WatermarkPositionMode.fixed] is active.
enum WatermarkAlignment {
  /// Top-left corner, inset by margins.
  topLeft,

  /// Top edge, horizontally centred.
  topCenter,

  /// Top-right corner, inset by margins.
  topRight,

  /// Left edge, vertically centred.
  centerLeft,

  /// Dead centre of the frame.
  center,

  /// Right edge, vertically centred.
  centerRight,

  /// Bottom-left corner, inset by margins.
  bottomLeft,

  /// Bottom edge, horizontally centred.
  bottomCenter,

  /// Bottom-right corner, inset by margins.
  bottomRight,
}

/// Callback used by [WatermarkConfig.builder] to paint a custom watermark onto
/// a [Canvas] of logical [size].
typedef WatermarkDrawCallback = void Function(Canvas canvas, Size size);

/// Internal discriminator for how [WatermarkConfig] supplies its graphic.
enum WatermarkSourceType {
  /// An existing image file on disk.
  image,

  /// Text rasterized internally to a PNG before compression.
  text,

  /// A Flutter widget tree rendered offscreen to a PNG before compression.
  widget,

  /// A custom [Canvas] drawing callback rendered to a PNG before compression.
  builder,
}

/// Configuration for burning a static or dynamically moving watermark onto a
/// compressed video.
///
/// Watermarks can be supplied as:
/// * [WatermarkConfig.image] — an existing local PNG/JPEG file.
/// * [WatermarkConfig.text] — text auto-rasterized to a crisp PNG in Dart.
/// * [WatermarkConfig.widget] — any Flutter widget tree (logos, badges, IDs)
///   rendered offscreen to a PNG before native encoding starts.
/// * [WatermarkConfig.builder] — a lightweight `Canvas` drawing callback.
///
/// Timing and placement are controlled via [positionMode], [showDuration],
/// [intervalDuration], [initialDelay], and [fadeDuration].
@immutable
class WatermarkConfig {
  /// Creates a watermark from an existing local image file at [imagePath].
  const WatermarkConfig.image(
    String this.imagePath, {
    this.positionMode = WatermarkPositionMode.fixed,
    this.alignment = WatermarkAlignment.bottomRight,
    this.widthFraction = 0.25,
    this.opacity = 1.0,
    this.marginX = 0.03,
    this.marginY = 0.03,
    this.showDuration,
    this.intervalDuration,
    this.initialDelay = Duration.zero,
    this.fadeDuration = Duration.zero,
    this.seed,
  })  : sourceType = WatermarkSourceType.image,
        text = null,
        textStyle = null,
        backgroundColor = null,
        padding = EdgeInsets.zero,
        borderRadius = 0.0,
        textDirection = TextDirection.ltr,
        widget = null,
        context = null,
        maxSize = null,
        canvasSize = null,
        onDraw = null,
        pixelRatio = 1.0,
        imageLoadTimeout = Duration.zero,
        assert(widthFraction > 0.0 && widthFraction <= 1.0),
        assert(opacity >= 0.0 && opacity <= 1.0),
        assert(marginX >= 0.0 && marginX <= 0.45),
        assert(marginY >= 0.0 && marginY <= 0.45);

  /// Creates a watermark from [text], auto-rasterized internally to a PNG
  /// before compression.
  const WatermarkConfig.text(
    String this.text, {
    this.textStyle,
    this.backgroundColor,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    this.borderRadius = 8.0,
    this.textDirection = TextDirection.ltr,
    this.pixelRatio = 3.0,
    this.positionMode = WatermarkPositionMode.fixed,
    this.alignment = WatermarkAlignment.bottomRight,
    this.widthFraction = 0.25,
    this.opacity = 1.0,
    this.marginX = 0.03,
    this.marginY = 0.03,
    this.showDuration,
    this.intervalDuration,
    this.initialDelay = Duration.zero,
    this.fadeDuration = Duration.zero,
    this.seed,
  })  : sourceType = WatermarkSourceType.text,
        imagePath = null,
        widget = null,
        context = null,
        maxSize = null,
        canvasSize = null,
        onDraw = null,
        imageLoadTimeout = Duration.zero,
        assert(pixelRatio > 0.0),
        assert(borderRadius >= 0.0),
        assert(widthFraction > 0.0 && widthFraction <= 1.0),
        assert(opacity >= 0.0 && opacity <= 1.0),
        assert(marginX >= 0.0 && marginX <= 0.45),
        assert(marginY >= 0.0 && marginY <= 0.45);

  /// Creates a watermark by rendering an arbitrary Flutter [widget] tree
  /// offscreen to a PNG before compression.
  ///
  /// Pass [context] when the widget relies on inherited `Theme`, `MediaQuery`,
  /// or `DefaultAssetBundle` (such as `Image.asset`).
  const WatermarkConfig.widget({
    required Widget this.widget,
    this.context,
    this.maxSize = const Size(800, 400),
    this.pixelRatio = 3.0,
    this.imageLoadTimeout = const Duration(milliseconds: 500),
    this.positionMode = WatermarkPositionMode.fixed,
    this.alignment = WatermarkAlignment.bottomRight,
    this.widthFraction = 0.25,
    this.opacity = 1.0,
    this.marginX = 0.03,
    this.marginY = 0.03,
    this.showDuration,
    this.intervalDuration,
    this.initialDelay = Duration.zero,
    this.fadeDuration = Duration.zero,
    this.seed,
  })  : sourceType = WatermarkSourceType.widget,
        imagePath = null,
        text = null,
        textStyle = null,
        backgroundColor = null,
        padding = EdgeInsets.zero,
        borderRadius = 0.0,
        textDirection = TextDirection.ltr,
        canvasSize = null,
        onDraw = null,
        assert(pixelRatio > 0.0),
        assert(widthFraction > 0.0 && widthFraction <= 1.0),
        assert(opacity >= 0.0 && opacity <= 1.0),
        assert(marginX >= 0.0 && marginX <= 0.45),
        assert(marginY >= 0.0 && marginY <= 0.45);

  /// Creates a watermark by drawing onto a [Canvas] of logical [size] via
  /// [onDraw].
  const WatermarkConfig.builder({
    required Size size,
    required WatermarkDrawCallback this.onDraw,
    this.pixelRatio = 3.0,
    this.positionMode = WatermarkPositionMode.fixed,
    this.alignment = WatermarkAlignment.bottomRight,
    this.widthFraction = 0.25,
    this.opacity = 1.0,
    this.marginX = 0.03,
    this.marginY = 0.03,
    this.showDuration,
    this.intervalDuration,
    this.initialDelay = Duration.zero,
    this.fadeDuration = Duration.zero,
    this.seed,
  })  : sourceType = WatermarkSourceType.builder,
        imagePath = null,
        text = null,
        textStyle = null,
        backgroundColor = null,
        padding = EdgeInsets.zero,
        borderRadius = 0.0,
        textDirection = TextDirection.ltr,
        widget = null,
        context = null,
        maxSize = null,
        canvasSize = size,
        imageLoadTimeout = Duration.zero,
        assert(pixelRatio > 0.0),
        assert(widthFraction > 0.0 && widthFraction <= 1.0),
        assert(opacity >= 0.0 && opacity <= 1.0),
        assert(marginX >= 0.0 && marginX <= 0.45),
        assert(marginY >= 0.0 && marginY <= 0.45);

  /// How this watermark's graphic is supplied.
  final WatermarkSourceType sourceType;

  /// Local image path when [sourceType] is [WatermarkSourceType.image].
  final String? imagePath;

  /// Text string when [sourceType] is [WatermarkSourceType.text].
  final String? text;

  /// Optional text style for [WatermarkConfig.text]. Defaults to white 18 px
  /// semi-bold text with a subtle drop shadow.
  final TextStyle? textStyle;

  /// Optional pill/badge background colour behind [WatermarkConfig.text].
  final Color? backgroundColor;

  /// Padding around the text when [backgroundColor] is set (or around the
  /// rasterized text bounds).
  final EdgeInsets padding;

  /// Corner radius for the optional background pill in [WatermarkConfig.text].
  final double borderRadius;

  /// Text direction for [WatermarkConfig.text].
  final TextDirection textDirection;

  /// Widget tree when [sourceType] is [WatermarkSourceType.widget].
  final Widget? widget;

  /// Optional [BuildContext] used by [WatermarkConfig.widget] to inherit theme,
  /// media query, and asset bundle.
  final BuildContext? context;

  /// Maximum logical layout bounds for [WatermarkConfig.widget].
  final Size? maxSize;

  /// Logical canvas size when [sourceType] is [WatermarkSourceType.builder].
  final Size? canvasSize;

  /// Canvas paint callback when [sourceType] is [WatermarkSourceType.builder].
  final WatermarkDrawCallback? onDraw;

  /// Rasterization scale factor for `.text`, `.widget`, and `.builder`.
  final double pixelRatio;

  /// Max time to wait for async images (e.g. `Image.asset`) inside
  /// [WatermarkConfig.widget] before capturing.
  final Duration imageLoadTimeout;

  /// How the watermark is positioned across the frame.
  final WatermarkPositionMode positionMode;

  /// Anchor alignment when [positionMode] is [WatermarkPositionMode.fixed].
  final WatermarkAlignment alignment;

  /// Target watermark width as a fraction of the output video's display width
  /// (`0.0..1.0`). Aspect ratio is preserved automatically.
  final double widthFraction;

  /// Maximum watermark opacity (`0.0..1.0`).
  final double opacity;

  /// Horizontal safe margin from video edges as a fraction of display width
  /// (`0.0..0.45`).
  final double marginX;

  /// Vertical safe margin from video edges as a fraction of display height
  /// (`0.0..0.45`).
  final double marginY;

  /// How long the watermark remains visible per appearance. `null` keeps it
  /// visible continuously (jumping every [intervalDuration] when random).
  final Duration? showDuration;

  /// Hidden gap between appearances when [showDuration] is set, or the jump
  /// cadence when [showDuration] is `null`.
  final Duration? intervalDuration;

  /// Delay from the start of the output video before the first appearance.
  /// Defaults to [Duration.zero] so short clips still receive a watermark.
  final Duration initialDelay;

  /// Fade-in and fade-out duration on each appearance (`Duration.zero` = hard
  /// cut).
  final Duration fadeDuration;

  /// Optional RNG seed for reproducible random placement (also keeps two-pass
  /// encoding consistent). When `null`, a seed is generated automatically.
  final int? seed;

  /// Serializes this configuration for the platform channel using
  /// [resolvedImagePath] (already rasterized to disk) and [resolvedSeed].
  Map<String, dynamic> toMap(
    String resolvedImagePath, {
    required int resolvedSeed,
  }) =>
      <String, dynamic>{
        'imagePath': resolvedImagePath,
        'positionMode': positionMode.name,
        'alignment': alignment.name,
        'widthFraction': widthFraction.clamp(0.01, 1.0),
        'opacity': opacity.clamp(0.0, 1.0),
        'marginX': marginX.clamp(0.0, 0.45),
        'marginY': marginY.clamp(0.0, 0.45),
        'showDurationMs': showDuration != null && showDuration! > Duration.zero
            ? showDuration!.inMilliseconds
            : null,
        'intervalDurationMs':
            intervalDuration != null && intervalDuration! > Duration.zero
                ? intervalDuration!.inMilliseconds
                : null,
        'initialDelayMs':
            initialDelay > Duration.zero ? initialDelay.inMilliseconds : 0,
        'fadeDurationMs':
            fadeDuration > Duration.zero ? fadeDuration.inMilliseconds : 0,
        'seed': resolvedSeed,
      };
}
