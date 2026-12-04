// End-to-end tests for Matroska (.mkv) input on the REAL native pipeline.
// AVFoundation can't open Matroska at all, so iOS/macOS copy its H.264/HEVC
// video and AAC audio into an .mp4 first, without re-encoding; Android's
// MediaExtractor reads Matroska itself.
//
// The clips come from the MP4 samples (tools/make_mkv.swift), each with
// different Matroska features — see kMkvH264SampleAssetKey in support.dart.
//
//   cd example && flutter test integration_test/mkv_test.dart -d <deviceId>

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:light_compressor_v2/light_compressor_v2.dart';

import 'support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final LightCompressor compressor = LightCompressor();
  final bool keepsHdr = Platform.isIOS || Platform.isMacOS;
  String? h264Source;
  String? hevcSource;
  String? pqSource;
  String? unsupportedSource;
  String? mp4Source;

  setUpAll(() async {
    h264Source = await prepareMkvSource(kMkvH264SampleAssetKey);
    hevcSource = await prepareMkvSource(kMkvHevcHdrSampleAssetKey);
    pqSource = await prepareMkvSource(kMkvHevcPqSampleAssetKey);
    unsupportedSource = await prepareMkvSource(kMkvUnsupportedSampleAssetKey);
    mp4Source = await prepareSampleSource();
  });

  Future<Result> compressRaw(
    String path,
    String name, {
    VideoFormat format = VideoFormat.h264,
    HdrMode hdrMode = HdrMode.toSdr,
  }) =>
      compressor.compressVideo(
        path: path,
        videoQuality: VideoQuality.medium,
        isMinBitrateCheckEnabled: false,
        video: Video(videoName: name),
        android: AndroidConfig(isSharedStorage: false),
        ios: IOSConfig(saveInGallery: false),
        videoFormat: format,
        hdrMode: hdrMode,
      );

  Future<OnSuccess> compress(
    String path,
    String name, {
    VideoFormat format = VideoFormat.h264,
    HdrMode hdrMode = HdrMode.toSdr,
  }) async {
    final Result result =
        await compressRaw(path, name, format: format, hdrMode: hdrMode);
    expect(result, isA<OnSuccess>(), reason: '$name should succeed: $result');
    return result as OnSuccess;
  }

  testWidgets('media info of an H.264 MKV', (WidgetTester tester) async {
    if (h264Source == null) return markTestSkipped(kNoMkvClipSkipReason);

    final MediaInfo info = await compressor.getMediaInfo(h264Source!);
    expect(info.width, 1920);
    expect(info.height, 1072);
    // 58 frames at 30 fps. The clip's audio starts 67 ms before its video;
    // iOS/macOS start the copy at the first video frame, since an earlier start
    // decodes as a black frame. Android reads the file's own Duration (2 s).
    expect(info.duration!.inMilliseconds,
        Platform.isAndroid ? closeTo(1967, 100) : closeTo(1933, 20));
    expect(info.fileSize, File(h264Source!).lengthSync(),
        reason: 'the size of the .mkv itself, not of an internal copy');

    final CompressionEstimate estimate = await compressor
        .getCompressionEstimate(h264Source!, videoQuality: VideoQuality.medium);
    expect(estimate.originalSizeBytes, File(h264Source!).lengthSync());
    expect(estimate.estimatedSizeBytes, greaterThan(0));
  });

  testWidgets('media info of an HDR HEVC MKV', (WidgetTester tester) async {
    if (hevcSource == null) return markTestSkipped(kNoMkvClipSkipReason);

    final MediaInfo info = await compressor.getMediaInfo(hevcSource!);
    expect(info.width, 1280);
    expect(info.height, 720);
    expect(info.duration!.inMilliseconds, closeTo(2000, 150));
    expect(info.isHdr, isTrue, reason: 'HLG, from the Colour element');
  });

  testWidgets('thumbnails from an MKV', (WidgetTester tester) async {
    if (h264Source == null || hevcSource == null) {
      return markTestSkipped(kNoMkvClipSkipReason);
    }

    final String thumb = await compressor.getVideoThumbnail(
      h264Source!,
      positionInMs: 1000,
    );
    expect(File(thumb).lengthSync(), greaterThan(0));
    final List<String> thumbs = await compressor.getVideoThumbnails(
      hevcSource!,
      const <ThumbnailRequest>[
        ThumbnailRequest(positionInMs: 0),
        ThumbnailRequest(positionInMs: 1500),
      ],
    );
    expect(thumbs, hasLength(2));
  });

  testWidgets('media info and a thumbnail of the same MKV at once', (
    WidgetTester tester,
  ) async {
    if (h264Source == null) return markTestSkipped(kNoMkvClipSkipReason);

    // Both calls need the same internal copy on iOS/macOS; whichever comes
    // second must wait for it rather than read a half-written file.
    await compressor.clearCache();
    final List<Object> results = await Future.wait(<Future<Object>>[
      compressor.getMediaInfo(h264Source!),
      compressor.getVideoThumbnail(h264Source!, positionInMs: 500),
    ]);
    expect((results[0] as MediaInfo).width, 1920);
    expect(File(results[1] as String).lengthSync(), greaterThan(0));
  });

  testWidgets('compresses an H.264 MKV with its AAC audio', (
    WidgetTester tester,
  ) async {
    if (h264Source == null) return markTestSkipped(kNoMkvClipSkipReason);

    final OnSuccess ok = await compress(h264Source!, 'lc_it_mkv_h264');
    await expectReadableVideo(compressor, ok.destinationPath);
    expect(ok.originalSize, File(h264Source!).lengthSync());
    final MediaInfo out = await compressor.getMediaInfo(ok.destinationPath);
    expect(out.duration!.inMilliseconds, closeTo(1933, 150));
    expect(readMp4AacChannels(ok.destinationPath), 2);
  });

  testWidgets('compresses an HDR HEVC MKV', (WidgetTester tester) async {
    if (hevcSource == null) return markTestSkipped(kNoMkvClipSkipReason);

    final OnSuccess ok =
        await compress(hevcSource!, 'lc_it_mkv_hevc', format: VideoFormat.h265);
    await expectReadableVideo(compressor, ok.destinationPath);
    final MediaInfo out = await compressor.getMediaInfo(ok.destinationPath);
    expect(out.duration!.inMilliseconds, closeTo(2000, 150));
    expect(out.isHdr, isFalse, reason: 'tone-mapped to SDR by default');
    expect(readMp4AacChannels(ok.destinationPath), 2);
  });

  testWidgets('keeps the HDR of an HEVC MKV', (WidgetTester tester) async {
    if (hevcSource == null) return markTestSkipped(kNoMkvClipSkipReason);

    final OnSuccess ok = await compress(
      hevcSource!,
      'lc_it_mkv_hevc_keep',
      format: VideoFormat.h265,
      hdrMode: HdrMode.keep,
    );
    // Android doesn't keep HDR yet.
    expect(ok.isHdr, keepsHdr);
  });

  testWidgets('keeps the HDR10 of a PQ MKV without audio', (
    WidgetTester tester,
  ) async {
    if (pqSource == null) return markTestSkipped(kNoMkvClipSkipReason);

    expect((await compressor.getMediaInfo(pqSource!)).isHdr, isTrue);
    final OnSuccess ok = await compress(
      pqSource!,
      'lc_it_mkv_pq_keep',
      format: VideoFormat.h265,
      hdrMode: HdrMode.keep,
    );
    await expectReadableVideo(compressor, ok.destinationPath);
    expect(readMp4AacChannels(ok.destinationPath), isNull,
        reason: 'the clip has no audio');
    if (!keepsHdr) return;
    expect(ok.isHdr, isTrue);
    expect(readMp4VideoFacts(ok.destinationPath).transfer, 16,
        reason: 'PQ, from the Colour element');
  });

  testWidgets('a batch with an MKV and an MP4 keeps its order', (
    WidgetTester tester,
  ) async {
    if (h264Source == null || mp4Source == null) {
      return markTestSkipped(kNoMkvClipSkipReason);
    }

    final List<Result> results = await compressor.compressVideos(
      paths: <String>[h264Source!, mp4Source!],
      videoNames: <String>['lc_it_mkv_batch_0', 'lc_it_mkv_batch_1'],
      videoQuality: VideoQuality.medium,
      isMinBitrateCheckEnabled: false,
      android: AndroidConfig(isSharedStorage: false),
      ios: IOSConfig(saveInGallery: false),
    );
    expect(results, hasLength(2));
    expect(results, everyElement(isA<OnSuccess>()));
    expect(
        (results[0] as OnSuccess).originalSize, File(h264Source!).lengthSync());
  });

  testWidgets('an MKV with a video codec nothing decodes is unsupported', (
    WidgetTester tester,
  ) async {
    if (unsupportedSource == null) {
      return markTestSkipped(kNoMkvClipSkipReason);
    }

    // iOS/macOS can't copy the track into an .mp4; Android's MediaExtractor
    // leaves it out. Either way the file has no readable video track.
    await expectLater(
      compressor.getMediaInfo(unsupportedSource!),
      throwsA(isA<UnsupportedVideoException>()),
    );
    await expectLater(
      compressor.getVideoThumbnail(unsupportedSource!),
      throwsA(isA<UnsupportedVideoException>()),
    );
    await expectLater(
      compressor.getCompressionEstimate(unsupportedSource!,
          videoQuality: VideoQuality.medium),
      throwsA(isA<UnsupportedVideoException>()),
    );
    await expectLater(
      compressRaw(unsupportedSource!, 'lc_it_mkv_unsupported'),
      throwsA(isA<UnsupportedVideoException>()),
    );
  });
}
