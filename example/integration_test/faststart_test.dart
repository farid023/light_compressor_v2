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

  setUpAll(() async {
    source = await prepareSampleSource();
    audioSource = await prepareAudioSampleSource();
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
