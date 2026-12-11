// End-to-end tests for exact-frame thumbnails on the REAL native pipeline. By
// default a thumbnail is the nearest keyframe (fast, but up to a GOP away from
// the requested time); `exact: true` decodes forward from the previous keyframe
// to the requested frame.
//
// The tests read the clip's frame and keyframe times from its sample tables
// (readMp4VideoTiming in support.dart), pick positions inside its first GOP,
// and compare the decoded JPEGs: exact frames there must differ from the
// keyframe and from each other, while an exact frame at the keyframe — and the
// default near it — stay on the keyframe.
//
// sample.mp4 has a ~3 s first GOP and a picture that changes throughout.
// sample_hdr.mp4 (Dolby Vision) also covers Android's own decoder, used when
// the platform's frame retriever can't decode the track.
//
//   cd example && flutter test integration_test/thumbnail_exact_test.dart -d <deviceId>

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';

import 'support.dart';

/// Mean per-channel difference (0–255) below which two thumbnails show the
/// same frame (only JPEG noise apart).
const double _kSameFrame = 3;

/// Mean per-channel difference above which two thumbnails show different
/// frames. The frames compared here differ by 13 or more on the fixtures.
const double _kDifferentFrames = 8;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final LightCompressor compressor = LightCompressor();
  String? source;
  String? hdrSource;

  setUpAll(() async {
    source = await prepareSampleSource();
    hdrSource = await prepareHdrSampleSource();
  });

  Future<String> thumb(String path, int positionInMs, {bool exact = false}) =>
      compressor.getVideoThumbnail(
        path,
        positionInMs: positionInMs,
        quality: 90,
        exact: exact,
      );

  group('exact thumbnails (real device)', () {
    testWidgets('an exact frame at a keyframe matches the default', (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);
      final _Gop? gop = _firstGop(source!);
      if (gop == null) return markTestSkipped(_kNoGopSkipReason);

      final String byDefault = await thumb(source!, gop.keyframeMs);
      final String exact = await thumb(source!, gop.keyframeMs, exact: true);
      expect(await _meanAbsDiff(byDefault, exact), lessThan(_kSameFrame));
    });

    testWidgets(
        'exact frames inside one GOP differ from the keyframe and each other', (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);
      final _Gop? gop = _firstGop(source!);
      if (gop == null) return markTestSkipped(_kNoGopSkipReason);

      await _expectExactFramesDiffer(compressor, source!, gop);
    });

    testWidgets('the default stays on the keyframe near it', (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);
      final _Gop? gop = _firstGop(source!);
      if (gop == null) return markTestSkipped(_kNoGopSkipReason);

      final String keyframe = await thumb(source!, gop.keyframeMs);
      final String byDefault = await thumb(source!, gop.nearMs);
      final String exact = await thumb(source!, gop.nearMs, exact: true);
      expect(await _meanAbsDiff(keyframe, byDefault), lessThan(_kSameFrame),
          reason: 'the default at ${gop.nearMs} ms is the keyframe');
      expect(
          await _meanAbsDiff(byDefault, exact), greaterThan(_kDifferentFrames),
          reason: 'exact at ${gop.nearMs} ms is not the keyframe');
    });

    testWidgets("getVideoThumbnails honours each request's exact flag", (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);
      final _Gop? gop = _firstGop(source!);
      if (gop == null) return markTestSkipped(_kNoGopSkipReason);

      final List<String> batch = await compressor.getVideoThumbnails(
        source!,
        <ThumbnailRequest>[
          ThumbnailRequest(positionInMs: gop.nearMs, quality: 90, exact: true),
          ThumbnailRequest(positionInMs: gop.nearMs, quality: 90),
          ThumbnailRequest(positionInMs: gop.midMs, quality: 90, exact: true),
        ],
      );
      expect(batch, hasLength(3));

      final String keyframe = await thumb(source!, gop.keyframeMs);
      final String nearExact = await thumb(source!, gop.nearMs, exact: true);
      final String midExact = await thumb(source!, gop.midMs, exact: true);
      expect(await _meanAbsDiff(batch[0], nearExact), lessThan(_kSameFrame));
      expect(await _meanAbsDiff(batch[1], keyframe), lessThan(_kSameFrame));
      expect(await _meanAbsDiff(batch[2], midExact), lessThan(_kSameFrame));
      expect(await _meanAbsDiff(batch[0], batch[1]),
          greaterThan(_kDifferentFrames),
          reason: 'the same position, exact and not, in one call');
    });

    testWidgets('an exact frame past the end is still a frame', (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);

      final int durationMs =
          (await compressor.getMediaInfo(source!)).duration!.inMilliseconds;
      final String path = await thumb(source!, durationMs + 5000, exact: true);
      final ({int width, int height, Uint8List pixels}) image =
          await _decode(path);
      expect(image.width, greaterThan(0));
      expect(image.height, greaterThan(0));
    });

    testWidgets('exact frames of an HDR clip differ inside one GOP', (
      WidgetTester tester,
    ) async {
      if (hdrSource == null) return markTestSkipped(kNoHdrClipSkipReason);
      final _Gop? gop = _firstGop(hdrSource!);
      if (gop == null) return markTestSkipped(_kNoGopSkipReason);

      await _expectExactFramesDiffer(compressor, hdrSource!, gop);
    });
  });
}

const String _kNoGopSkipReason =
    'the clip has no GOP long enough to pick frames inside it';

/// Positions (ms) inside the first GOP of a clip: its keyframe, a frame near
/// the keyframe, and a frame in the middle of the GOP. Each position sits a
/// quarter of a frame after its frame, so the frame shown at that time (what
/// Apple returns) and the frame nearest to it (what Android returns) are the
/// same frame.
class _Gop {
  const _Gop(this.keyframeMs, this.nearMs, this.midMs);

  final int keyframeMs;
  final int nearMs;
  final int midMs;
}

/// The [_Gop] of the MP4 at [path], or null when its first GOP has fewer than
/// eight frames after the keyframe.
_Gop? _firstGop(String path) {
  final Mp4VideoTiming? timing = readMp4VideoTiming(path);
  if (timing == null || timing.syncTimesUs.isEmpty) return null;
  final int frameUs = timing.frameDurationUs;
  final int keyUs = timing.syncTimesUs.first;
  final int endUs = timing.syncTimesUs.length > 1
      ? timing.syncTimesUs[1]
      : timing.frameTimesUs.last + frameUs;
  final List<int> inside =
      timing.frameTimesUs.where((int t) => t > keyUs && t < endUs).toList();
  if (frameUs <= 0 || inside.length < 8) return null;

  int closest(int targetUs) => inside.reduce(
      (int a, int b) => (a - targetUs).abs() <= (b - targetUs).abs() ? a : b);
  int ms(int frameTimeUs) => ((frameTimeUs + frameUs ~/ 4) / 1000).round();

  // The near frame is at most 500 ms in: within Apple's 1 s tolerance of the
  // keyframe and nearer to it than to the next, so the default there is still
  // the keyframe on every platform.
  final int nearUs = closest(keyUs + math.min((endUs - keyUs) ~/ 4, 500000));
  final int midUs = closest((keyUs + endUs) ~/ 2);
  return _Gop(ms(keyUs), ms(nearUs), ms(midUs));
}

/// Asserts that exact thumbnails at the keyframe, near it and mid-GOP show
/// three different frames.
Future<void> _expectExactFramesDiffer(
  LightCompressor compressor,
  String path,
  _Gop gop,
) async {
  Future<String> exact(int positionInMs) => compressor.getVideoThumbnail(
        path,
        positionInMs: positionInMs,
        quality: 90,
        exact: true,
      );
  final String keyframe = await exact(gop.keyframeMs);
  final String near = await exact(gop.nearMs);
  final String mid = await exact(gop.midMs);
  expect(await _meanAbsDiff(keyframe, near), greaterThan(_kDifferentFrames),
      reason: '${gop.nearMs} ms vs the keyframe at ${gop.keyframeMs} ms');
  expect(await _meanAbsDiff(keyframe, mid), greaterThan(_kDifferentFrames),
      reason: '${gop.midMs} ms vs the keyframe at ${gop.keyframeMs} ms');
  expect(await _meanAbsDiff(near, mid), greaterThan(_kDifferentFrames),
      reason: '${gop.nearMs} ms vs ${gop.midMs} ms');
}

/// The JPEG at [path], decoded to RGBA.
Future<({int width, int height, Uint8List pixels})> _decode(String path) async {
  final ui.Codec codec =
      await ui.instantiateImageCodec(File(path).readAsBytesSync());
  final ui.Image image = (await codec.getNextFrame()).image;
  final ByteData data =
      (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final ({int width, int height, Uint8List pixels}) decoded = (
    width: image.width,
    height: image.height,
    pixels: data.buffer.asUint8List(),
  );
  image.dispose();
  codec.dispose();
  return decoded;
}

/// Mean absolute difference per colour channel (0–255) between the JPEGs at
/// [a] and [b], over a grid of every 8th pixel.
Future<double> _meanAbsDiff(String a, String b) async {
  final ({int width, int height, Uint8List pixels}) x = await _decode(a);
  final ({int width, int height, Uint8List pixels}) y = await _decode(b);
  expect('${y.width}x${y.height}', '${x.width}x${x.height}',
      reason: 'thumbnails of one clip have one size');
  double sum = 0;
  int samples = 0;
  for (int row = 0; row < x.height; row += 8) {
    for (int col = 0; col < x.width; col += 8) {
      final int i = (row * x.width + col) * 4;
      sum += ((x.pixels[i] - y.pixels[i]).abs() +
              (x.pixels[i + 1] - y.pixels[i + 1]).abs() +
              (x.pixels[i + 2] - y.pixels[i + 2]).abs()) /
          3;
      samples++;
    }
  }
  return samples > 0 ? sum / samples : 0;
}
