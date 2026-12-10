import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';
import 'package:light_compressor_v2/src/watermark_rasterizer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('WatermarkConfig', () {
    test('defaults and toMap serialization', () {
      const config = WatermarkConfig.image('/tmp/logo.png');
      final map = config.toMap('/tmp/logo.png', resolvedSeed: 42);
      expect(map['imagePath'], '/tmp/logo.png');
      expect(map['positionMode'], 'fixed');
      expect(map['alignment'], 'bottomRight');
      expect(map['widthFraction'], 0.25);
      expect(map['opacity'], 1.0);
      expect(map['marginX'], 0.03);
      expect(map['marginY'], 0.03);
      expect(map['showDurationMs'], isNull);
      expect(map['intervalDurationMs'], isNull);
      expect(map['initialDelayMs'], 0);
      expect(map['fadeDurationMs'], 0);
      expect(map['seed'], 42);
    });

    test('serializes randomEverywhere + interval/duration options', () {
      const config = WatermarkConfig.text(
        '@user',
        positionMode: WatermarkPositionMode.randomEverywhere,
        opacity: 0.75,
        widthFraction: 0.2,
        marginX: 0.05,
        marginY: 0.04,
        showDuration: Duration(seconds: 2),
        intervalDuration: Duration(seconds: 10),
        initialDelay: Duration(seconds: 1),
        fadeDuration: Duration(milliseconds: 200),
      );
      final map = config.toMap('/tmp/wm.png', resolvedSeed: 99);
      expect(map['positionMode'], 'randomEverywhere');
      expect(map['opacity'], 0.75);
      expect(map['widthFraction'], 0.2);
      expect(map['marginX'], 0.05);
      expect(map['marginY'], 0.04);
      expect(map['showDurationMs'], 2000);
      expect(map['intervalDurationMs'], 10000);
      expect(map['initialDelayMs'], 1000);
      expect(map['fadeDurationMs'], 200);
      expect(map['seed'], 99);
    });

    test('rejects invalid ranges via assertions', () {
      expect(
        () => WatermarkConfig.image('/a.png', opacity: 1.5),
        throwsAssertionError,
      );
      expect(
        () => WatermarkConfig.image('/a.png', widthFraction: 0.0),
        throwsAssertionError,
      );
      expect(
        () => WatermarkConfig.image('/a.png', marginX: 0.5),
        throwsAssertionError,
      );
    });
  });

  group('WatermarkRasterizer', () {
    test('image keeps user path and does not delete it on dispose', () async {
      final tempFile = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'lc_test_user_logo.png',
      );
      await tempFile.writeAsBytes(<int>[1, 2, 3, 4]);
      try {
        final resolved = await WatermarkRasterizer.resolve(
          WatermarkConfig.image(tempFile.path),
        );
        expect(resolved.imagePath, tempFile.path);
        expect(resolved.isTemporary, isFalse);
        await resolved.dispose();
        expect(tempFile.existsSync(), isTrue);
      } finally {
        if (tempFile.existsSync()) {
          await tempFile.delete();
        }
      }
    });

    test('text rasterizes to a valid PNG and cleans up on dispose', () async {
      final resolved = await WatermarkRasterizer.resolve(
        const WatermarkConfig.text(
          '@username',
          backgroundColor: Color(0x88000000),
        ),
      );
      expect(resolved.isTemporary, isTrue);
      final file = File(resolved.imagePath);
      expect(file.existsSync(), isTrue);

      final bytes = await file.readAsBytes();
      // PNG magic bytes: 89 50 4E 47
      expect(bytes.sublist(0, 4), <int>[0x89, 0x50, 0x4E, 0x47]);

      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, greaterThan(10));
      expect(frame.image.height, greaterThan(10));
      frame.image.dispose();

      await resolved.dispose();
      expect(file.existsSync(), isFalse);
    });

    test('builder draws onto Canvas at scaled pixelRatio', () async {
      final resolved = await WatermarkRasterizer.resolve(
        WatermarkConfig.builder(
          size: const Size(120, 40),
          pixelRatio: 2.0,
          onDraw: (Canvas canvas, Size size) {
            final paint = Paint()..color = const Color(0xFFFF0000);
            canvas.drawRect(Offset.zero & size, paint);
          },
        ),
      );
      final file = File(resolved.imagePath);
      expect(file.existsSync(), isTrue);
      final bytes = await file.readAsBytes();
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, 240);
      expect(frame.image.height, 80);

      final raw =
          await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final px = raw!.buffer.asUint8List();
      expect(px[0], 255); // R
      expect(px[1], 0); // G
      expect(px[2], 0); // B
      expect(px[3], 255); // A
      frame.image.dispose();

      await resolved.dispose();
      expect(file.existsSync(), isFalse);
    });

    testWidgets('widget renders offscreen Flutter widget tree to PNG', (
      WidgetTester tester,
    ) async {
      await tester.runAsync(() async {
        final resolved = await WatermarkRasterizer.resolve(
          WatermarkConfig.widget(
            pixelRatio: 2.0,
            widget: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.verified, color: Colors.white, size: 20),
                  SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        '@username',
                        style: TextStyle(color: Colors.white, fontSize: 13),
                      ),
                      Text(
                        'ID: 42',
                        style: TextStyle(color: Colors.white70, fontSize: 10),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );

        final file = File(resolved.imagePath);
        expect(file.existsSync(), isTrue);
        final bytes = await file.readAsBytes();
        final codec = await ui.instantiateImageCodec(bytes);
        final frame = await codec.getNextFrame();
        expect(frame.image.width, greaterThan(40));
        expect(frame.image.height, greaterThan(20));

        final ByteData? raw =
            await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
        final Uint8List px = raw!.buffer.asUint8List();
        var hasOpaquePixel = false;
        for (var i = 3; i < px.length; i += 4) {
          if (px[i] > 0) {
            hasOpaquePixel = true;
            break;
          }
        }
        expect(hasOpaquePixel, isTrue);
        frame.image.dispose();

        await resolved.dispose();
        expect(file.existsSync(), isFalse);
      });
    });
  });

  group('LightCompressor watermark channel wiring', () {
    const channel = MethodChannel('light_compressor');
    final log = <MethodCall>[];
    late LightCompressor compressor;

    setUp(() {
      compressor = LightCompressor();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (MethodCall call) async {
        log.add(call);
        if (call.method == 'startBatchCompression') {
          return <Map<String, dynamic>>[
            <String, dynamic>{'onSuccess': '/out0.mp4'},
            <String, dynamic>{'onSuccess': '/out1.mp4'},
          ];
        }
        if (call.method == 'startCompression') {
          return jsonEncode(<String, dynamic>{'onSuccess': '/out.mp4'});
        }
        return null;
      });
    });

    tearDown(() {
      log.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('compressVideo sends watermark map and cleans up temp PNG', () async {
      await compressor.compressVideo(
        path: '/in.mp4',
        videoQuality: VideoQuality.medium,
        android: AndroidConfig(),
        ios: IOSConfig(),
        video: Video(videoName: 'out'),
        watermark: const WatermarkConfig.text(
          '@alice',
          positionMode: WatermarkPositionMode.randomCorner,
          showDuration: Duration(seconds: 2),
          intervalDuration: Duration(seconds: 10),
          seed: 777,
        ),
      );

      final args = log.single.arguments as Map<dynamic, dynamic>;
      final wm = args['watermark'] as Map<dynamic, dynamic>;
      final tempPath = wm['imagePath'] as String;
      expect(wm['positionMode'], 'randomCorner');
      expect(wm['showDurationMs'], 2000);
      expect(wm['intervalDurationMs'], 10000);
      expect(wm['seed'], 777);
      // Temp PNG must be cleaned up after the native call returns.
      expect(File(tempPath).existsSync(), isFalse);
    });

    test('compressVideos shares one rasterized PNG across batch and cleans up',
        () async {
      await compressor.compressVideos(
        paths: <String>['/a.mp4', '/b.mp4'],
        videoNames: <String>['a_out', 'b_out'],
        videoQuality: VideoQuality.medium,
        android: AndroidConfig(),
        ios: IOSConfig(),
        watermark: WatermarkConfig.builder(
          size: const Size(80, 30),
          onDraw: (Canvas c, Size s) {},
          seed: 123,
        ),
      );

      final args = log.single.arguments as Map<dynamic, dynamic>;
      final wm = args['watermark'] as Map<dynamic, dynamic>;
      expect(wm['seed'], 123);
      expect(File(wm['imagePath'] as String).existsSync(), isFalse);
    });
  });
}
