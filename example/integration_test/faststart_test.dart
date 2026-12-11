// End-to-end tests for the faststart option on the REAL native pipeline: with
// `faststart: true` the output's moov box must come before its media (mdat),
// so the video can start playing while it is still downloading.
//
// Apple: AVAssetWriter writes the faststart layout itself
// (shouldOptimizeForNetworkUse). Android: MediaMuxer writes moov last unless
// it fits a small reserved box up front, so the plugin moves it in front of the
// media once the output is finished.
//
// Requires a real input clip at example/integration_test/assets/sample.mp4 (the
// committed file is a tiny placeholder — these tests SKIP until it is replaced).
// The short samples' Android output already has moov up front (it fits the
// reserved box), so the rewrite itself is exercised by sample_long.mp4: 1800
// frames, too many sample-table entries for that box.
//
//   cd example && flutter test integration_test/faststart_test.dart -d <deviceId>

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final LightCompressor compressor = LightCompressor();
  String? source;
  String? audioSource;
  String? longSource;

  setUpAll(() async {
    source = await prepareSampleSource();
    audioSource = await prepareAudioSampleSource();
    longSource = await prepareLongSampleSource();
  });

  /// The checks every faststart output must pass.
  Future<void> expectFaststartOutput(OnSuccess ok) async {
    expectFaststart(ok.destinationPath);
    // The reported size is the final (rewritten) file's.
    expect(ok.compressedSize, File(ok.destinationPath).lengthSync());
    await expectReadableVideo(compressor, ok.destinationPath);
  }

  group('faststart (real device)', () {
    testWidgets(
      'puts moov before mdat and the output stays playable',
      (WidgetTester tester) async {
        if (source == null) return markTestSkipped(kNoClipSkipReason);

        // Without the option the layout is the platform's own: moov last on
        // Apple; on Android it depends on whether moov fit MediaMuxer's
        // reserved space. Logged only, to show what the option changes.
        final Result plain = await compressor.compressVideo(
          path: source!,
          videoQuality: VideoQuality.medium,
          isMinBitrateCheckEnabled: false,
          video: Video(videoName: 'lc_it_faststart_off'),
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
        );
        expect(plain, isA<OnSuccess>());
        debugPrint('faststart off: '
            '${readMp4TopLevelBoxes((plain as OnSuccess).destinationPath)}');

        final Result result = await compressor.compressVideo(
          path: source!,
          videoQuality: VideoQuality.medium,
          isMinBitrateCheckEnabled: false,
          video: Video(videoName: 'lc_it_faststart_on', faststart: true),
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
        );

        expect(result, isA<OnSuccess>());
        final OnSuccess ok = result as OnSuccess;
        debugPrint('faststart on: ${readMp4TopLevelBoxes(ok.destinationPath)}');
        await expectFaststartOutput(ok);
      },
    );

    testWidgets(
      'moves moov in front of mdat when the muxer wrote it last',
      (WidgetTester tester) async {
        if (longSource == null) return markTestSkipped(kNoLongClipSkipReason);

        final Duration? sourceDuration =
            (await compressor.getMediaInfo(longSource!)).duration;
        expect(sourceDuration, isNotNull);
        final double sourceSeconds = sourceDuration!.inMilliseconds / 1000;

        // Original resolution (320x240, no odd scaled size) and a fixed low
        // bitrate (the clip's own is ~25 kbps) keep both runs short.
        Future<OnSuccess> compressLong(String name, bool faststart) async {
          final Result result = await compressor.compressVideo(
            path: longSource!,
            videoQuality: VideoQuality.medium,
            isMinBitrateCheckEnabled: false,
            video: Video(
              videoName: name,
              keepOriginalResolution: true,
              videoBitrateInMbps: 0.2,
              faststart: faststart,
            ),
            android: AndroidConfig(isSharedStorage: false),
            ios: IOSConfig(saveInGallery: false),
          );
          expect(result, isA<OnSuccess>());
          return result as OnSuccess;
        }

        // Precondition: without the option moov comes after mdat. Apple's
        // writer always puts it last; on Android it means moov outgrew the
        // box MediaMuxer reserves after ftyp, so the rewrite below has work
        // to do.
        final OnSuccess plain =
            await compressLong('lc_it_faststart_long_off', false);
        final List<String> plainBoxes =
            readMp4TopLevelBoxes(plain.destinationPath);
        debugPrint('long clip, faststart off: $plainBoxes, '
            '${readMp4VideoTiming(plain.destinationPath)?.frameTimesUs.length} '
            'frames');
        expect(plainBoxes, containsAll(<String>['moov', 'mdat']));
        expect(
          plainBoxes.indexOf('moov'),
          greaterThan(plainBoxes.indexOf('mdat')),
          reason:
              'fixture too short: the muxer fit moov up front ($plainBoxes), '
              'so the faststart rewrite is not exercised',
        );

        final OnSuccess ok =
            await compressLong('lc_it_faststart_long_on', true);
        debugPrint('long clip, faststart on: '
            '${readMp4TopLevelBoxes(ok.destinationPath)}');
        await expectFaststartOutput(ok);

        // The whole clip is still there: the reported duration and the one
        // read back from the moved moov match the source's.
        expect(ok.duration, closeTo(sourceSeconds, 0.5));
        final Duration? outDuration =
            (await compressor.getMediaInfo(ok.destinationPath)).duration;
        expect(outDuration, isNotNull);
        expect(outDuration!.inMilliseconds / 1000, closeTo(sourceSeconds, 0.5));

        // A frame near the end decodes too: the chunk offsets were shifted
        // all the way through, not only for the first chunks.
        final String lateFrame = await compressor.getVideoThumbnail(
          ok.destinationPath,
          positionInMs: ((sourceSeconds - 2) * 1000).round(),
        );
        expect(File(lateFrame).lengthSync(), greaterThan(0));
      },
      timeout: const Timeout(Duration(seconds: 240)),
    );

    testWidgets(
      'keeps an audio track playable after moving moov',
      (WidgetTester tester) async {
        if (audioSource == null) return markTestSkipped(kNoAudioClipSkipReason);

        final Result result = await compressor.compressVideo(
          path: audioSource!,
          videoQuality: VideoQuality.medium,
          isMinBitrateCheckEnabled: false,
          video: Video(videoName: 'lc_it_faststart_audio', faststart: true),
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
        );

        expect(result, isA<OnSuccess>());
        final OnSuccess ok = result as OnSuccess;
        await expectFaststartOutput(ok);
        // The audio track is still there (copied through as AAC).
        expect(readMp4AacChannels(ok.destinationPath), isNotNull);
      },
    );

    testWidgets(
      'applies to the final output of a two-pass run',
      (WidgetTester tester) async {
        if (source == null) return markTestSkipped(kNoClipSkipReason);

        // An aggressive target (~40% of the original) is the case most likely
        // to overshoot in pass 1 and so run pass 2 (see two_pass_test.dart).
        final int originalBytes = File(source!).lengthSync();
        final int targetMb =
            (originalBytes * 0.4 / 1000000).ceil().clamp(1, 4096);

        final Result result = await compressor.compressVideo(
          path: source!,
          videoQuality: VideoQuality.medium,
          isMinBitrateCheckEnabled: false,
          video: Video(
            videoName: 'lc_it_faststart_2pass',
            targetSizeMb: targetMb,
            twoPass: true,
            faststart: true,
          ),
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
        );

        expect(result, isA<OnSuccess>());
        final OnSuccess ok = result as OnSuccess;
        expect(ok.passesUsed, anyOf(1, 2));
        debugPrint('two-pass faststart: passes=${ok.passesUsed}');
        await expectFaststartOutput(ok);
      },
    );

    testWidgets(
      'writes every output of a batch faststart, in input order',
      (WidgetTester tester) async {
        if (source == null) return markTestSkipped(kNoClipSkipReason);

        final List<String> paths = <String>[source!, audioSource ?? source!];
        final List<Result> results = await compressor.compressVideos(
          paths: paths,
          videoNames: <String>['lc_it_faststart_b0', 'lc_it_faststart_b1'],
          videoQuality: VideoQuality.medium,
          isMinBitrateCheckEnabled: false,
          android: AndroidConfig(isSharedStorage: false),
          ios: IOSConfig(saveInGallery: false),
          faststart: true,
        );

        expect(results, hasLength(paths.length));
        for (int i = 0; i < results.length; i++) {
          expect(results[i], isA<OnSuccess>(), reason: 'video $i');
          final OnSuccess ok = results[i] as OnSuccess;
          expect(ok.destinationPath, contains('lc_it_faststart_b$i'));
          await expectFaststartOutput(ok);
        }
      },
      timeout: const Timeout(Duration(seconds: 180)),
    );
  });
}
