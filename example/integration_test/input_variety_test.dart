// End-to-end tests that feed the native pipeline UNUSUAL INPUTS, each derived
// from sample.mp4 via our own compressor (no ffmpeg): a no-audio clip, a clip
// that already carries rotation metadata, and an HEVC-encoded clip. Every
// variant is then compressed again to prove the engine handles that input
// shape (the existing suites only ever feed it the plain sample).
//
// It also feeds every entry point a file with no video track at all (an
// audio-only .mp4 fixture, made by tools/make_audio_only.swift), which each
// must report as an UnsupportedVideoException on every platform.
//
// VFR (variable-frame-rate) input is intentionally NOT covered: there is no
// ffmpeg-free way to synthesize a VFR asset, and ffmpeg is forbidden here.
//
// Requires a real clip at example/integration_test/assets/sample.mp4 (the
// committed file is a tiny placeholder — these tests SKIP until it is replaced).
//
//   cd example && flutter test integration_test/input_variety_test.dart -d <deviceId>

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final LightCompressor compressor = LightCompressor();
  String? source;
  String? audioOnlySource;

  setUpAll(() async {
    source = await prepareSampleSource();
    audioOnlySource = await prepareAudioOnlySource();
  });

  // Compresses [path] and asserts success, returning the OnSuccess.
  Future<OnSuccess> compress(
    String path,
    String name, {
    VideoFormat videoFormat = VideoFormat.h264,
    bool disableAudio = false,
    VideoEdit? edit,
  }) async {
    final Result r = await compressor.compressVideo(
      path: path,
      videoQuality: VideoQuality.medium,
      isMinBitrateCheckEnabled: false,
      videoFormat: videoFormat,
      disableAudio: disableAudio,
      video: Video(videoName: name),
      android: AndroidConfig(isSharedStorage: false),
      ios: IOSConfig(saveInGallery: false),
      edit: edit,
    );
    expect(r, isA<OnSuccess>(), reason: 'compressing "$name" should succeed');
    return r as OnSuccess;
  }

  group('input variety (real device)', () {
    testWidgets('compresses a no-audio input without breaking', (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);

      // Derive a silent clip from the sample, then feed it back in: the audio
      // path must handle a source that simply has no audio track.
      final OnSuccess silent = await compress(
        source!,
        'lc_it_noaudio_src',
        disableAudio: true,
      );
      await expectReadableVideo(compressor, silent.destinationPath);

      final OnSuccess out = await compress(
        silent.destinationPath,
        'lc_it_noaudio_out',
      );
      await expectReadableVideo(compressor, out.destinationPath);
    });

    testWidgets('compresses a rotated input and preserves its orientation', (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);

      // Derive a clip that carries 90° rotation metadata.
      final OnSuccess rotated = await compress(
        source!,
        'lc_it_rot_src',
        edit: const VideoEdit(rotationDegrees: 90),
      );
      final MediaInfo rotatedInfo =
          await compressor.getMediaInfo(rotated.destinationPath);

      // Re-compress the rotated input with no edit — the source-rotation
      // handling must yield a valid output with the same displayed orientation.
      final OnSuccess out = await compress(
        rotated.destinationPath,
        'lc_it_rot_out',
      );
      await expectReadableVideo(compressor, out.destinationPath);
      final MediaInfo outInfo =
          await compressor.getMediaInfo(out.destinationPath);

      // Re-compression rescales the resolution, so the exact dims change; what
      // must survive is the ORIENTATION — a rotated-to-portrait clip stays
      // portrait. If the rotation metadata were dropped it would read back
      // landscape (the source's stored orientation).
      final bool inPortrait =
          (rotatedInfo.displayWidth ?? 0) < (rotatedInfo.displayHeight ?? 0);
      final bool outPortrait =
          (outInfo.displayWidth ?? 0) < (outInfo.displayHeight ?? 0);
      expect(
        outPortrait,
        inPortrait,
        reason: 'orientation should survive re-compression: output '
            '${outInfo.displayWidth}x${outInfo.displayHeight} vs input '
            '${rotatedInfo.displayWidth}x${rotatedInfo.displayHeight}',
      );
    });

    testWidgets('decodes an HEVC input (when the device can encode HEVC)', (
      WidgetTester tester,
    ) async {
      if (source == null) return markTestSkipped(kNoClipSkipReason);

      // Derive an HEVC clip. If the device has no HEVC encoder it silently
      // falls back to H.264 — then we can't make an HEVC input, so skip.
      final OnSuccess hevc = await compress(
        source!,
        'lc_it_hevc_src',
        videoFormat: VideoFormat.h265,
      );
      if (hevc.usedFormat != VideoFormat.h265) {
        return markTestSkipped(
          'device has no HEVC encoder (fell back to H.264) — '
          'cannot synthesize an HEVC input',
        );
      }
      await expectReadableVideo(compressor, hevc.destinationPath);

      // Re-compress the HEVC input to H.264 — exercises the HEVC decoder.
      final OnSuccess out = await compress(
        hevc.destinationPath,
        'lc_it_hevc_out',
      );
      await expectReadableVideo(compressor, out.destinationPath);
    });
  });

  group('a file without a video track (real device)', () {
    testWidgets('media info, thumbnails and the estimate are unsupported', (
      WidgetTester tester,
    ) async {
      if (audioOnlySource == null) {
        return markTestSkipped(kNoAudioOnlyClipSkipReason);
      }

      await expectLater(
        compressor.getMediaInfo(audioOnlySource!),
        throwsA(isA<UnsupportedVideoException>()),
      );
      await expectLater(
        compressor.getVideoThumbnail(audioOnlySource!),
        throwsA(isA<UnsupportedVideoException>()),
      );
      await expectLater(
        compressor.getVideoThumbnail(audioOnlySource!, exact: true),
        throwsA(isA<UnsupportedVideoException>()),
      );
      await expectLater(
        compressor.getVideoThumbnails(
          audioOnlySource!,
          const <ThumbnailRequest>[ThumbnailRequest(positionInMs: 0)],
        ),
        throwsA(isA<UnsupportedVideoException>()),
      );
      await expectLater(
        compressor.getCompressionEstimate(
          audioOnlySource!,
          videoQuality: VideoQuality.medium,
        ),
        throwsA(isA<UnsupportedVideoException>()),
      );
    });

    testWidgets('compressing it is unsupported', (WidgetTester tester) async {
      if (audioOnlySource == null) {
        return markTestSkipped(kNoAudioOnlyClipSkipReason);
      }

      // With the min-bitrate check on (the default) too: the missing track
      // is reported, not the audio's low bitrate.
      for (final bool minBitrateCheck in <bool>[true, false]) {
        await expectLater(
          compressor.compressVideo(
            path: audioOnlySource!,
            videoQuality: VideoQuality.medium,
            isMinBitrateCheckEnabled: minBitrateCheck,
            video: Video(videoName: 'lc_it_audio_only_$minBitrateCheck'),
            android: AndroidConfig(isSharedStorage: false),
            ios: IOSConfig(saveInGallery: false),
          ),
          throwsA(isA<UnsupportedVideoException>()),
          reason: 'isMinBitrateCheckEnabled: $minBitrateCheck',
        );
      }
    });

    testWidgets('its batch slot fails as unsupported', (
      WidgetTester tester,
    ) async {
      if (audioOnlySource == null) {
        return markTestSkipped(kNoAudioOnlyClipSkipReason);
      }

      final List<Result> results = await compressor.compressVideos(
        paths: <String>[audioOnlySource!],
        videoNames: <String>['lc_it_audio_only_batch'],
        videoQuality: VideoQuality.medium,
        android: AndroidConfig(isSharedStorage: false),
        ios: IOSConfig(saveInGallery: false),
      );
      expect(results, hasLength(1));
      expect(results.single, isA<OnFailure>());
      expect((results.single as OnFailure).failureType,
          CompressionFailureType.unsupported);
    });
  });
}
