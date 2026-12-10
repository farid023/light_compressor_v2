import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:light_compressor_v2/src/watermark_config.dart';

/// Holds the resolved PNG file path for a [WatermarkConfig] plus whether it is
/// a temporary file created in Dart that must be deleted after compression.
class ResolvedWatermark {
  /// Creates a [ResolvedWatermark].
  const ResolvedWatermark({
    required this.imagePath,
    required this.isTemporary,
    required this.seed,
  });

  /// File path readable by the native engines.
  final String imagePath;

  /// `true` when [imagePath] was generated in Dart and should be deleted once
  /// native compression finishes.
  final bool isTemporary;

  /// Deterministic seed passed to the native side.
  final int seed;

  /// Deletes [imagePath] if [isTemporary] is `true`.
  Future<void> dispose() async {
    if (!isTemporary) {
      return;
    }
    try {
      final File file = File(imagePath);
      if (file.existsSync()) {
        await file.delete();
      }
    } on FileSystemException {
      // Best-effort cleanup of temp watermark PNG.
    }
  }
}

/// Rasterizes [WatermarkConfig] variants (`.text`, `.widget`, `.builder`) into
/// temporary PNG files so the native codecs can composite them without needing
/// Dart callbacks per frame.
class WatermarkRasterizer {
  WatermarkRasterizer._();

  static int _counter = 0;

  /// Prefix used on temporary watermark PNGs so `clearCache()` can also sweep
  /// any orphaned files.
  static const String tempPrefix = 'lc_wm_';

  /// Best-effort deletion of any leftover temporary watermark PNGs in the
  /// system temp directory.
  static Future<void> clearOrphanedTempFiles() async {
    try {
      await for (final FileSystemEntity entity in Directory.systemTemp.list()) {
        if (entity is File) {
          final String name = entity.uri.pathSegments.isNotEmpty
              ? entity.uri.pathSegments.last
              : '';
          if (name.startsWith(tempPrefix) && name.endsWith('.png')) {
            try {
              await entity.delete();
            } on FileSystemException {
              // Ignore files currently in use.
            }
          }
        }
      }
    } on FileSystemException {
      // Best-effort cleanup.
    }
  }

  /// Resolves [config] to a local PNG path and deterministic RNG seed.
  static Future<ResolvedWatermark> resolve(WatermarkConfig config) async {
    final int seed = config.seed ?? Random().nextInt(0x3fffffff);
    switch (config.sourceType) {
      case WatermarkSourceType.image:
        return ResolvedWatermark(
          imagePath: config.imagePath!,
          isTemporary: false,
          seed: seed,
        );
      case WatermarkSourceType.text:
        final String path = await _rasterizeText(config);
        return ResolvedWatermark(
          imagePath: path,
          isTemporary: true,
          seed: seed,
        );
      case WatermarkSourceType.builder:
        final String path = await _rasterizeBuilder(config);
        return ResolvedWatermark(
          imagePath: path,
          isTemporary: true,
          seed: seed,
        );
      case WatermarkSourceType.widget:
        final String path = await _rasterizeWidget(config);
        return ResolvedWatermark(
          imagePath: path,
          isTemporary: true,
          seed: seed,
        );
    }
  }

  static Future<String> _rasterizeText(WatermarkConfig config) async {
    final TextStyle style = config.textStyle ??
        const TextStyle(
          color: Color(0xFFFFFFFF),
          fontSize: 18,
          fontWeight: FontWeight.w600,
          shadows: <Shadow>[
            Shadow(
              color: Color(0xAA000000),
              offset: Offset(1, 1),
              blurRadius: 3,
            ),
          ],
        );

    final TextPainter painter = TextPainter(
      text: TextSpan(text: config.text ?? '', style: style),
      textDirection: config.textDirection,
    )..layout();

    final EdgeInsets pad = config.padding;
    final double logicalWidth =
        (painter.width + pad.horizontal).clamp(1.0, 4096.0);
    final double logicalHeight =
        (painter.height + pad.vertical).clamp(1.0, 4096.0);

    final ui.PictureRecorder recorder = ui.PictureRecorder();
    final Canvas canvas = Canvas(recorder)
      ..scale(config.pixelRatio, config.pixelRatio);

    if (config.backgroundColor != null) {
      final RRect rrect = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, 0, logicalWidth, logicalHeight),
        Radius.circular(config.borderRadius),
      );
      final Paint bgPaint = Paint()..color = config.backgroundColor!;
      canvas.drawRRect(rrect, bgPaint);
    }

    painter.paint(canvas, Offset(pad.left, pad.top));

    final int pxW = max(1, (logicalWidth * config.pixelRatio).ceil());
    final int pxH = max(1, (logicalHeight * config.pixelRatio).ceil());
    final ui.Image image = await recorder.endRecording().toImage(pxW, pxH);
    try {
      return await _writeImagePng(image);
    } finally {
      image.dispose();
    }
  }

  static Future<String> _rasterizeBuilder(WatermarkConfig config) async {
    final Size logicalSize = config.canvasSize!;
    final double ratio = config.pixelRatio;
    final ui.PictureRecorder recorder = ui.PictureRecorder();
    final Canvas canvas = Canvas(recorder)..scale(ratio, ratio);

    config.onDraw!(canvas, logicalSize);

    final int pxW = max(1, (logicalSize.width * ratio).ceil());
    final int pxH = max(1, (logicalSize.height * ratio).ceil());
    final ui.Image image = await recorder.endRecording().toImage(pxW, pxH);
    try {
      return await _writeImagePng(image);
    } finally {
      image.dispose();
    }
  }

  static Future<String> _rasterizeWidget(WatermarkConfig config) async {
    final Size maxSize = config.maxSize ?? const Size(800, 400);
    final double ratio = config.pixelRatio;
    final BuildContext? callerContext = config.context;

    Widget wrapped = config.widget!;
    if (callerContext != null) {
      wrapped = DefaultAssetBundle(
        bundle: DefaultAssetBundle.of(callerContext),
        child: wrapped,
      );
      final MediaQueryData? mq = MediaQuery.maybeOf(callerContext);
      if (mq != null) {
        wrapped = MediaQuery(data: mq, child: wrapped);
      }
    }

    final TextDirection direction = callerContext != null
        ? (Directionality.maybeOf(callerContext) ?? TextDirection.ltr)
        : TextDirection.ltr;

    final RenderRepaintBoundary repaintBoundary = RenderRepaintBoundary();
    final _OffscreenRootObject rootBox = _OffscreenRootObject(
      maxSize: maxSize,
      child: repaintBoundary,
    );

    final PipelineOwner pipelineOwner = PipelineOwner();
    final BuildOwner buildOwner = BuildOwner(focusManager: FocusManager());

    final OffsetLayer rootLayer = OffsetLayer()..attach(rootBox);
    pipelineOwner.rootNode = rootBox;
    rootBox
      ..scheduleInitialLayout()
      ..scheduleInitialPaint(rootLayer);

    final Widget tree = Directionality(
      textDirection: direction,
      child: DefaultTextStyle(
        style: const TextStyle(
          color: Color(0xFFFFFFFF),
          fontSize: 16,
          decoration: TextDecoration.none,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: maxSize.width,
            maxHeight: maxSize.height,
          ),
          child: wrapped,
        ),
      ),
    );

    final RenderObjectToWidgetElement<RenderBox> rootElement =
        RenderObjectToWidgetAdapter<RenderBox>(
      container: repaintBoundary,
      child: tree,
    ).attachToRenderTree(buildOwner);

    try {
      void flush() {
        buildOwner
          ..buildScope(rootElement)
          ..finalizeTree();
        pipelineOwner
          ..flushLayout()
          ..flushCompositingBits()
          ..flushPaint();
      }

      flush();

      // If the widget tree includes async images (such as Image.asset), wait
      // briefly for them to decode so the captured PNG is not blank.
      if (config.imageLoadTimeout > Duration.zero &&
          _hasPendingRenderImages(repaintBoundary)) {
        final Stopwatch watch = Stopwatch()..start();
        while (watch.elapsed < config.imageLoadTimeout &&
            _hasPendingRenderImages(repaintBoundary)) {
          await Future<void>.delayed(const Duration(milliseconds: 16));
          if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
            flush();
          }
        }
        flush();
      }

      final ui.Image image = await repaintBoundary.toImage(pixelRatio: ratio);
      try {
        return await _writeImagePng(image);
      } finally {
        image.dispose();
      }
    } finally {
      RenderObjectToWidgetAdapter<RenderBox>(
        container: repaintBoundary,
      ).attachToRenderTree(buildOwner, rootElement);
      buildOwner.finalizeTree();
      pipelineOwner.rootNode = null;
      rootLayer.detach();
    }
  }

  static bool _hasPendingRenderImages(RenderObject node) {
    if (node is RenderImage && node.image == null) {
      return true;
    }
    bool pending = false;
    node.visitChildren((RenderObject child) {
      if (!pending && _hasPendingRenderImages(child)) {
        pending = true;
      }
    });
    return pending;
  }

  static Future<String> _writeImagePng(ui.Image image) async {
    final ByteData? data =
        await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) {
      throw StateError('Failed to encode watermark image to PNG.');
    }
    _counter += 1;
    final String name =
        '$tempPrefix${DateTime.now().microsecondsSinceEpoch}_$_counter.png';
    final File file = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}$name',
    );
    await file.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
      flush: true,
    );
    return file.path;
  }
}

/// Lightweight root [RenderObject] for offscreen widget rasterization without
/// attaching to the app's visible [RenderView].
class _OffscreenRootObject extends RenderObject
    with RenderObjectWithChildMixin<RenderBox> {
  _OffscreenRootObject({
    required this.maxSize,
    required RenderBox child,
  }) {
    this.child = child;
  }

  final Size maxSize;

  @override
  bool get isRepaintBoundary => true;

  @override
  Rect get paintBounds => child?.paintBounds ?? Rect.zero;

  @override
  Rect get semanticBounds => child?.semanticBounds ?? Rect.zero;

  @override
  void debugAssertDoesMeetConstraints() {}

  @override
  void performResize() {}

  @override
  void performLayout() {
    child?.layout(
      BoxConstraints(maxWidth: maxSize.width, maxHeight: maxSize.height),
      parentUsesSize: true,
    );
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child != null) {
      context.paintChild(child!, offset);
    }
  }
}
