// The checks a compression makes before it writes anything, on the REAL
// native pipeline:
//
//   * an output that clearly can't fit in the free space fails at once, as an
//     OnFailure (not a thrown exception), instead of running until the writer
//     fails near the end — alone and in a batch, one terminal result per slot;
//   * getCompressionEstimate predicts the output size the compressor really
//     produces (Android steps a size down when the encoder can't run it at the
//     output's frame rate, and the estimate must follow) — also when a lower
//     videoFps is passed to both.
//
// Requires a real input clip at example/integration_test/assets/sample.mp4 (the
// committed file is a tiny placeholder — these tests SKIP until it is replaced).
//
//   cd example && flutter test integration_test/preflight_checks_test.dart -d <deviceId>

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';

import 'support.dart';

// 10^9 Mbps: petabytes for any clip, more than any volume holds.
const double _impossibleMbps = 1e9;

const String _noSpaceMessage = 'Not enough free storage space';

// Android caps an explicit bitrate at 2^31 - 1 bps, which a short clip turns
// into a few GB at most — less than a test device usually has free.
const String _androidSkipReason =
    'Android caps the bitrate at ~2.1 Gbps, so no sample clip needs more space '
    'than a test device has; the decision is covered by the Kotlin unit tests.';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final LightCompressor compressor = LightCompressor();
  String? source;

  setUpAll(() async {
    source = await prepareSampleSource();
  });

  group('free space (real device)', () {
    testWidgets(
      'an output that clearly cannot fit fails at once as an OnFailure',
      (WidgetTester tester) async {
        if (source == null) return markTestSkipped(kNoClipSkipReason);
        if (Platform.isAndroid) return markTestSkipped(_androidSkipReason);

        final Stopwatch watch = Stopwatch()..start();
        final Result result = await compressor.compressVideo(
          path: source!,
          videoQuality: VideoQuality.medium,
          isMinBitrateCheckEnabled: false,
          video: Video(
            videoName: 'lc_it_no_space',
            videoBitrateInMbps: _impossibleMbps,
          ),
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
        );
        watch.stop();

        expect(result, isA<OnFailure>(), reason: '$result');
        final OnFailure failure = result as OnFailure;
        expect(failure.message, startsWith(_noSpaceMessage));
        expect(failure.failureType, CompressionFailureType.unknown);
        // Fails before encoding, not after a full pass.
        expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    testWidgets(
      'a batch that cannot fit fails every slot once, in order',
      (WidgetTester tester) async {
        if (source == null) return markTestSkipped(kNoClipSkipReason);
        if (Platform.isAndroid) return markTestSkipped(_androidSkipReason);

        final List<BatchItemCompleted> completions = <BatchItemCompleted>[];
        final sub = compressor.onBatchUpdate.listen((BatchEvent e) {
          if (e is BatchItemCompleted) completions.add(e);
        });
        final List<Result> results = await compressor.compressVideos(
          paths: <String>[source!, source!],
          videoNames: <String>['lc_it_no_space_0', 'lc_it_no_space_1'],
          videoQuality: VideoQuality.medium,
          videoBitrateInMbps: _impossibleMbps,
          isMinBitrateCheckEnabled: false,
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
        );
        await sub.cancel();

        expect(results, hasLength(2));
        for (final Result r in results) {
          expect(r, isA<OnFailure>(), reason: '$r');
          expect((r as OnFailure).message, startsWith(_noSpaceMessage));
        }
        final List<int> indices =
            completions.map((BatchItemCompleted e) => e.index).toList();
        expect(indices.toSet().length, indices.length,
            reason: 'a slot replied twice: $indices');
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  });

  group('estimate matches the output size (real device)', () {
    for (final VideoFormat format in VideoFormat.values) {
      for (final bool keep in <bool>[false, true]) {
        final String label = '${format.name}, '
            '${keep ? 'original resolution' : 'auto resize'}';
        testWidgets('predicts the encoded size ($label)', (
          WidgetTester tester,
        ) async {
          if (source == null) return markTestSkipped(kNoClipSkipReason);

          final CompressionEstimate estimate =
              await compressor.getCompressionEstimate(
            source!,
            videoQuality: VideoQuality.medium,
            videoFormat: format,
            keepOriginalResolution: keep,
          );
          final Result result = await compressor.compressVideo(
            path: source!,
            videoQuality: VideoQuality.medium,
            isMinBitrateCheckEnabled: false,
            video: Video(
              videoName: 'lc_it_estimate_size_${format.name}_$keep',
              keepOriginalResolution: keep,
            ),
            android: AndroidConfig(isSharedStorage: false),
            ios: IOSConfig(saveInGallery: false),
            videoFormat: format,
          );
          expect(result, isA<OnSuccess>(), reason: '$result');
          final MediaInfo out = await compressor
              .getMediaInfo((result as OnSuccess).destinationPath);
          expect('${out.width}x${out.height}',
              '${estimate.outputWidth}x${estimate.outputHeight}');
        });
      }
    }

    // The encoded rate decides whether Android steps the size down, so the
    // estimate takes the compression's videoFps. Original resolution is the
    // size an encoder is likeliest to run only at a lower rate.
    for (final VideoFormat format in VideoFormat.values) {
      testWidgets(
          'predicts the encoded size at a lower videoFps (${format.name})', (
        WidgetTester tester,
      ) async {
        if (source == null) return markTestSkipped(kNoClipSkipReason);
        const int fps = 15;

        final CompressionEstimate estimate =
            await compressor.getCompressionEstimate(
          source!,
          videoQuality: VideoQuality.medium,
          videoFormat: format,
          keepOriginalResolution: true,
          videoFps: fps,
        );
        final Result result = await compressor.compressVideo(
          path: source!,
          videoQuality: VideoQuality.medium,
          isMinBitrateCheckEnabled: false,
          video: Video(
            videoName: 'lc_it_estimate_size_fps_${format.name}',
            keepOriginalResolution: true,
            videoFps: fps,
          ),
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
          videoFormat: format,
        );
        expect(result, isA<OnSuccess>(), reason: '$result');
        final MediaInfo out = await compressor
            .getMediaInfo((result as OnSuccess).destinationPath);
        expect('${out.width}x${out.height}',
            '${estimate.outputWidth}x${estimate.outputHeight}');
      });
    }
  });
}
