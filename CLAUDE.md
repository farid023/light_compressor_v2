# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`light_compressor_v2` is a **Flutter plugin** that compresses videos — one at a
time or in batches — using **each platform's native codecs**: Android
`MediaCodec` / `MediaMuxer`, Apple `AVFoundation`. It also exposes media-info,
thumbnail extraction (single + batch), a pre-flight size estimate, cancellation,
progress streams, optional background execution, H.264 / H.265 (HEVC) selection
with automatic fallback, fine output control — target file size, frame-rate
downsampling, AAC audio re-encode, optional two-pass encoding — and lightweight
native editing (trim, quarter-turn rotate, and colour adjust).

Published to pub.dev (version in [`pubspec.yaml`](pubspec.yaml)). The
**consumer-facing** API and every option are documented in [`README.md`](README.md);
this file is the **contributor** view — how the layers fit together and what must
not break.

> **There is no ffmpeg/ffprobe anywhere in this project, and none may ever be
> added** — not in the library, the example app, or in tests / manual
> verification. Everything is native codecs. This is a hard constraint.

## Repository layout

| Path | What lives there |
|------|------------------|
| [`lib/`](lib/) | The pure-Dart public API and the platform-channel client. |
| [`android/`](android/) | Android plugin (Kotlin): a thin Flutter bridge + a vendored `MediaCodec`/`MediaMuxer` transcode engine. |
| [`ios/`](ios/) | iOS plugin (Swift): Flutter bridge + an `AVFoundation` engine, as a SwiftPM package + podspec. |
| [`macos/`](macos/) | macOS plugin (Swift): near-mirror of iOS; engine is byte-identical, the plugin file differs. |
| [`example/`](example/) | Demo app **and** the integration tests that exercise the real native pipeline. |
| [`test/`](test/) | Dart-only unit tests (no device needed). |
| [`.github/workflows/ci.yml`](.github/workflows/ci.yml) | CI: format + analyze + unit tests on every push/PR. |

The four platform layers talk to each other **only** through the platform-channel
contract below. Keeping that contract in lock-step across Dart + all three
natives is the single most important invariant in the repo.

---

## The platform-channel contract (the spine)

One `MethodChannel` + two `EventChannel`s, declared with identical names in Dart
([`lib/src/light_compressor.dart`](lib/src/light_compressor.dart)) and every native
plugin:

- **MethodChannel `light_compressor`** — methods: `startCompression`,
  `startBatchCompression`, `cancelCompression`, `clearCache`, `getMediaInfo`,
  `getVideoThumbnail`, `getVideoThumbnails`, `getCompressionEstimate`,
  `isCompressing`.
- **EventChannel `compression/stream`** — single-video progress: a map
  `{ percent, bytesProcessed, etaMs, elapsedMs }`. `etaMs` is `-1`
  until estimable. Dart's `CompressionProgress.fromEvent` also still accepts a
  **bare `double`** (the pre-1.8.0 wire), so a Dart upgrade never hard-breaks
  against an older native; `onProgressUpdated` extracts `percent`.
- **EventChannel `compression/batch-stream`** — batch events: maps tagged
  `type: "progress"` (`index`, `percent`, `overallPercent`, plus the same
  `bytesProcessed` / `etaMs` / `elapsedMs`) or `type: "result"`
  (an `index` plus a result map).

**Result maps** (what the natives send back; parsed by `_resultFromMap` in
[`lib/src/light_compressor.dart`](lib/src/light_compressor.dart)):

- success → `{ onSuccess: <path>, originalSize, compressedSize, duration, usedFormat: "h264"|"h265", targetSizeMet, passesUsed, isHdr, index }`
  (`isHdr` is `true` only when HDR was kept; Android always sends `false`)
- failure → `{ onFailure: <message>, failureType: "permission"|"unsupported"|"notFound"|"unknown", index }`
- cancelled → `{ onCancelled: true }`

**Wire encoding differs per method — easy to get wrong:**

- `startCompression` returns a **JSON string** (Android `gson.toJson`, Apple
  `Encodable.toJson`) that Dart `jsonDecode`s.
- `startBatchCompression` returns a **`List` of maps directly** (no JSON string).
- `getMediaInfo` returns a map (incl. a bool `isHdr`: HLG/PQ transfer or Dolby
  Vision); `getVideoThumbnail` returns a path string (its args carry a bool
  `exact`; each `getVideoThumbnails` request map carries its own). Both
  report errors as a `PlatformException` (`result.error(code, …)`) with codes
  `VIDEO_NOT_FOUND` / `PERMISSION_DENIED` / `UNSUPPORTED_VIDEO` /
  `MEDIA_INFO_FAILED` / `THUMBNAIL_FAILED`.
- `getVideoThumbnails` returns a **`List` of path strings** (one per requested
  frame); `getCompressionEstimate` returns a **map** (parsed by
  `CompressionEstimate.fromMap`); `isCompressing` returns a bare **`bool`**.
  The introspection methods report errors as a `PlatformException` (same codes).

The `failureType` string values are matched **verbatim** on every side —
Kotlin `CompressionErrorType.toWireValue()`, Swift `MediaError.type.rawValue`,
Dart `_failureTypeFromWire` / `_exceptionFor`. **Change one, change all four.**

## Cross-cutting invariants (don't regress these)

- **Reply once.** A platform `Result` / `FlutterResult` may be answered exactly
  once, but a cancelled run can fire more than one terminal callback. The
  single-compress path guards with `replyOnce` (an `AtomicBoolean` on Android, a
  `didReply` flag on Apple); batch de-dups per index (`results[index] == null`).
  Never add a path that can reply twice — it crashes the engine.
- **…and every video replies at least once.** On Android each video's terminal
  callback goes through a `TerminalReport`, and `reportIfUnreported` covers the
  job's completion: a coroutine cancelled before it is dispatched never runs its
  body (try/catch included), which once left a batch slot empty and hung
  `compressVideos` after a cancel.
- **A stuck codec fails, it never hangs.** Android's `StallWatchdog` fails the
  video loop (and the AAC re-encode, which then falls back to passthrough) after
  30 s without a codec buffer; Apple runs a timer per pass that fails it after 30 s
  without a read (the final `finishWriting` is not watched). The Apple timer must
  **never** touch an `AVAssetReader` from its own thread — cancelling a reader
  during an in-flight `copyNextSampleBuffer` crashes — so the loops wind down on
  their own queues (`abandonIfStalled`).
- **Native objects are released on every path (Android).** A `MediaExtractor`,
  `MediaMetadataRetriever`, `MediaCodec`, EGL context or `SurfaceTexture` left
  to the GC keeps its descriptors, codec instance or buffers until a finalizer
  runs — and a hardware codec instance is scarce. Each one is released in a
  `finally` that covers the early failure returns, exceptions and cancels too;
  one owned by two paths (`start()` releases the pass's extractor once it is
  drained, `compressVideo`'s `finally` on every other exit) goes through
  `ReleaseOnce`, so the second call is a no-op. A constructor or factory that
  fails partway (`InputSurface`, `OutputSurface`, `prepareEncoder` /
  `prepareDecoder`) releases what it made before rethrowing, since no caller
  ever gets the object.
- **Output size never distorts the picture.** Android rounds each side to the
  encoder's own alignment (`alignOutputSize`, at least even) and falls back to
  multiples of 16 only when the encoder rejects that size; Apple's presets use one
  scale for both sides and round to even. (Rounding to 16 turned 1080 into 1088.)
- **…and fits the encoder at the output's frame rate (Android).** When the encoder
  can't run the aligned size at the encoded rate (`encodedFrameRate`: the source's,
  or a lower `videoFps`) per `VideoCapabilities.areSizeAndRateSupported` — 4K60 on
  a 4K30 encoder — `fitOutputSize` steps it down in 5% steps, one scale for both
  sides, re-aligned, to half the target at most; if even half fails the aligned
  target is kept (the encoder may still cope). The estimate uses the same
  `encoderOutputSize` (with the requested codec and the same encoded rate — it
  takes a `videoFps` too), so its size matches when given the compression's
  `videoFps`; nothing else in it depends on the rate. Apple has no per-rate limits
  to query; VideoToolbox picks the level (its estimate accepts `videoFps` but
  doesn't use it).
- **The declared codec level is the lowest that fits** the output's size, frame
  rate and bitrate (`CodecLevels.kt`, H.264 Table A-1 / HEVC Table A.8), taken from
  the encoder that actually runs (`CompressorUtils.defaultEncoderCapabilities`) —
  never the highest any encoder advertises — for the final (stepped-down) size and
  the encoded rate (a lower `videoFps`, not the source's). Some encoders still pick
  their own (the Mi 8's HEVC encoder always writes 5.0).
- **Free space fails fast, but only when clearly short.** Before pass 1 each video
  compares the free space where its output goes with an estimate of what it
  writes: bitrate × duration × 1.02 (the estimate's math) for video + audio, plus
  the temporaries that coexist with it — Android's AAC spill (with `audioBitrate`)
  and, for shared storage, the MediaStore copy when it lands on the same volume
  (`StorageConfiguration.copyDirectory`, `onSameVolume`). It fails only below 90%
  of that need (`FreeSpace.kt` / `FreeSpace` in `LightCompressor.swift`), as an
  `unknown` `OnFailure` whose text ("Not enough free storage space: needs about X
  MB, Y MB available.") avoids the words `_exceptionFor` throws on; an unreadable
  free space never fails. It returns before encoding through the normal terminal
  path, so reply-once and one-reply-per-slot hold. Two-pass skips pass 2 (keeps
  pass 1) when its temp can't fit, rather than failing up front. Apple's Matroska
  copy is checked on its own (its frames' bytes) and fails as `MatroskaError.noSpace`
  — `unknown` for compression, the calling method's own code for the introspection
  methods. Don't add a `failureType` for it: a new enum value breaks exhaustive
  switches in apps.
- **Failure text can change how Dart reports it.** `_exceptionFor` classifies an
  `unknown` failure by words in its message (`codec`, `format`, `track`,
  `permission`, `not found`, …) and *throws* instead of returning `OnFailure`. Keep
  new native failure text free of those words unless it should throw
  (`describeFailure`, the stall messages and Apple's AAC-settings message are
  worded for that).
- **Batch order + resilience.** Results return in the same order as the input
  `paths`, and one video failing must never abort the others (its slot becomes an
  `OnFailure`). Verified by the *batch resilience* group in
  [`example/integration_test/plugin_integration_test.dart`](example/integration_test/plugin_integration_test.dart).
- **Batch concurrency is capped, never zero.** A batch transcodes at most
  `maxConcurrent` videos at once (`>= 1`); unset keeps each platform's historic
  default (Android `Semaphore(2)`; Apple started them all). Whatever the cap,
  **every** input index must still reach exactly one terminal reply — so the cap
  throttles *starts*, it must never *skip* a video (Apple keeps starting queued
  videos even after a cancel, so each one still reports). Don't let throttling
  break the "same order / every slot replies" guarantee above.
- **No video track is `UNSUPPORTED_VIDEO` everywhere.** A file without a video
  track the platform reads (audio only, or a codec its extractor skips, like
  the RealVideo .mkv) fails as unsupported from every entry point on every
  platform: `getMediaInfo` / the thumbnails / `getCompressionEstimate` with the
  `UNSUPPORTED_VIDEO` code (Android: the retriever reports no video dimensions;
  Apple: `MediaError.unreadable`, or `.unsupported` from the Matroska copy), and
  compression with `failureType: unsupported`. Android's `Compressor` checks
  the track **before** the min-bitrate check, which would otherwise judge the
  audio's bitrate and return an unclassified `OnFailure`.
- **Thumbnails are keyframes unless `exact`.** The default stays fast: Android
  `OPTION_CLOSEST_SYNC` (and `FrameGrabber`'s first frame after the seek),
  Apple a ±1 s tolerance. `exact` asks for the frame nearest to the time:
  `OPTION_CLOSEST`, `FrameGrabber` decoding forward to it (`FramePicker`), and
  a zero tolerance on Apple (the frame shown at that time).
- **HEVC fallback is silent.** `videoFormat: h265` falls back to H.264 when the
  device has no hardware HEVC encoder; the caller learns the truth only from
  `OnSuccess.usedFormat`. Never *fail* just because HEVC is unavailable.
- **Native-reported sizes win.** Output may land in scoped/shared storage that
  Dart's `File` cannot stat, so Dart prefers the native `originalSize` /
  `compressedSize` and only falls back to reading the file when they are absent.
- **Target size is a ceiling with a floor.** `targetSizeMb` makes the natives
  solve for a bitrate, but never below a flat 2 Mbps (`MIN_BITRATE`, the same at
  every output resolution — or the source's bitrate, when that is lower) and
  never above the source's bitrate; when that floor forces a larger output,
  `OnSuccess.targetSizeMet` is `false`. The real size is always in
  `compressedSize`. Precedence: explicit `videoBitrateInMbps` > `targetSizeMb` >
  quality preset.
- **Two-pass never enlarges.** `twoPass` runs a corrective second pass only when
  pass 1 *overshoots* the target by >10% (and the target was reachable); an
  undershoot is kept as-is, and a failed/cancelled pass 2 discards its temp and
  keeps pass 1 — so a two-pass run can never be worse than single-pass.
  `OnSuccess.passesUsed` (1 or 2) reports what actually happened.
- **Faststart never fails a compression.** `faststart` puts `moov` before `mdat`.
  Apple sets `shouldOptimizeForNetworkUse` on the writer of **every** pass (either
  can become the output). Android's `MediaMuxer` can't, so `Mp4Faststart`
  rewrites the finished file once — after the two-pass loop, before
  `VideoCompressor` copies it to shared storage — as `ftyp` + `moov` + the rest,
  shifting every `stco` / `co64` entry by `moov`'s size (media streamed through
  a buffer, a temp `<name>.faststart.mp4` renamed over the output). Any problem
  (malformed / truncated file, no space, a shifted 32-bit `stco` entry past 4 GiB
  — it is **not** converted to `co64`) leaves the output exactly as encoded and
  the run still succeeds; `compressedSize` is re-read afterwards.
- **Editing is trim + metadata-rotate, never re-render-to-rotate.** `VideoEdit`
  trims to a time range — the output PTS are **rebased to 0** and the reported
  `duration` is the trimmed length (the size solver + progress denominator use it
  too) — and rotates by a composed quarter-turn. Rotation is **container
  metadata**: Apple composes onto `preferredTransform`; Android applies it as a
  `setOrientationHint` *after* its source-rotation normalization (a 90/270 turn
  swaps the *displayed* dims, never the stored ones — folding it into the
  dim-swap would distort instead of rotate). Colour adjust
  (`brightness`/`contrast`/`saturation`, CIColorControls semantics) **is** baked
  into the pixels — Android via the `TextureRenderer` GL shader, Apple via a
  `CIColorControls` video composition — so cross-platform pixel parity is not
  guaranteed; the no-colour path stays a cheap no-op (identity uniforms / the
  plain track output).
- **HDR in, SDR out — unless kept.** By default (`HdrMode.toSdr`) output is
  8-bit, so an HDR source (HLG/PQ, incl. an iPhone's Dolby Vision 8.4) must come
  out tone-mapped and tagged BT.709 — never 8-bit with the source's HLG/PQ tags. Apple reads such a source straight
  into BT.709 (reader output + writer + colour composition); Android asks the
  decoder to tone-map (`KEY_COLOR_TRANSFER_REQUEST`, API 33+, honoured where
  supported) and always writes SDR tags. SDR sources keep the untouched path.
  A Dolby Vision track decodes through its HEVC/AVC base layer when the device
  has no Dolby Vision decoder (`CompressorUtils.remapDolbyVisionForDecoding`) —
  otherwise Android fails outright on every iPhone HDR clip.
  `HdrMode.keep` (Apple only) instead reads 10-bit
  (`420YpCbCr10BiPlanar`, no colour conversion) and writes HEVC Main10 with the
  source's colour tags, plus a PQ source's HDR10 static metadata; the codec is
  forced to HEVC. Dolby Vision is **never copied** (a `dvvC` without per-frame
  RPUs would be the same bug as 8-bit with HLG tags) — VideoToolbox regenerates
  DV 8.4 for an HLG output itself. It falls back to SDR when the encoder can't do
  Main10 (`canEncodeHDR`, VideoToolbox's profile list), with colour adjustments,
  and on Android; `OnSuccess.isHdr` reports the outcome.
- **Matroska goes in through an .mp4 copy (Apple).** AVFoundation can't open
  Matroska, so `MatroskaSource.playableURL` (`MatroskaRemuxer.swift`) copies a
  Matroska file's H.264/HEVC video and AAC audio, without re-encoding, into an
  .mp4 under the temp dir's `light_compressor_mkv/`, and every entry point
  (`mediaInfo`, `thumbnail(s)`, `estimate`, `startVideo`) opens that instead. It
  detects Matroska by the EBML magic, not the extension; reuses one copy per
  file (a second caller waits for the first one's copy) until `clearCache` or a
  day unused; and fails as `unsupported` for any other codec. Sizes are still
  reported from the source path. Matroska keeps presentation times only, so the
  decode times are rebuilt from the whole track (sorted times shifted by the
  reorder delay); the copy starts at the first video frame, because an earlier
  start leaves an empty edit that AVFoundation decodes as a black frame. Android's
  `MediaExtractor` reads Matroska itself.
- **Audio in the .mp4 is AAC.** With no `AudioConfig`, AAC source audio is copied
  through; Apple re-encodes any other format (e.g. `.mov` PCM) instead of
  copying it into the .mp4. Android's `MediaExtractor` cannot read QuickTime
  `lpcm` at all (`application/octet-stream`), so that track is dropped there.
  When Apple re-encodes audio with more than two channels it downmixes to
  stereo: its AAC encoder takes six channels only in the AAC channel order and
  only at some bitrates (at 128 kbps it passes `canApply`, then fails on the
  first sample). Android's AAC encoder keeps all six, and passthrough keeps
  every channel everywhere. AAC settings that fail
  `canApply` end the pass with a failure — `AVAssetWriterInput` would throw.

---

## Dart layer — [`lib/`](lib/)

[`lib/light_compressor_v2.dart`](lib/light_compressor_v2.dart) is a barrel
re-exporting everything under `src/`. This layer is the **only** place that
encodes/decodes the channel contract.

- **[`src/light_compressor.dart`](lib/src/light_compressor.dart)** — the heart.
  The `LightCompressor` **singleton** (`factory LightCompressor() => _instance`)
  owning the one `MethodChannel` and two `EventChannel`s. Holds: the API methods
  (`compressVideo`, `compressVideos`, `getMediaInfo`, `getVideoThumbnail`,
  `getVideoThumbnails`, `getCompressionEstimate`, `isCompressing`, `clearCache`,
  `cancelCompression`); the lazy broadcast streams
  `onProgressUpdated` (`Stream<double>`), `onProgressDetail`
  (`Stream<CompressionProgress>`, both mapped from one shared `compression/stream`
  broadcast) and `onBatchUpdate` (`Stream<BatchEvent>`);
  `_resultFromMap` (the decoder shared by the batch return value and
  `BatchItemCompleted` events); the wire decoders `_videoFormatFromWire` /
  `_failureTypeFromWire`; the failure→exception mappers `_exceptionFor` (compress)
  and `_mapPlatformException` (the introspection methods); and the `VideoQuality` enum.
- **[`src/compression_result.dart`](lib/src/compression_result.dart)** — the
  `Result` type and its `OnSuccess` / `OnFailure` / `OnCancelled` subtypes (the
  `OnSuccess` carries `usedFormat`, `targetSizeMet`, `passesUsed` and `isHdr`), plus
  the `CompressionFailureType` enum.
- **[`src/compression_progress.dart`](lib/src/compression_progress.dart)** — the
  `CompressionProgress` model (`percent` + `bytesProcessed` / `etaMs` /
  `elapsedMs`) behind `onProgressDetail`; its `fromEvent` accepts both the map
  wire and a bare-`double` percent (back-compat).
- **[`src/batch_event.dart`](lib/src/batch_event.dart)** — `BatchEvent` with
  `BatchProgress` and `BatchItemCompleted`.
- **[`src/media_info.dart`](lib/src/media_info.dart)** — `MediaInfo` + `fromMap`;
  exposes encoded `width`/`height` and rotation-aware `displayWidth`/`displayHeight`.
- **[`src/compression_estimate.dart`](lib/src/compression_estimate.dart)** —
  `CompressionEstimate` + `fromMap`: the pre-flight prediction returned by
  `getCompressionEstimate` (`estimatedSizeBytes`, `targetBitrate`, output
  dimensions, `estimatedRatio`), computed natively from metadata with no transcode.
- **[`src/thumbnail_request.dart`](lib/src/thumbnail_request.dart)** —
  `ThumbnailRequest` (`positionInMs`, `quality`) + `toMap()`, the per-frame input
  to the batch `getVideoThumbnails`.
- **[`src/exceptions.dart`](lib/src/exceptions.dart)** — `LightCompressorException`
  base + `PermissionDeniedException`, `UnsupportedVideoException`,
  `VideoNotFoundException`, `MediaInfoException`, `ThumbnailException`.
- **Option models** — [`src/video.dart`](lib/src/video.dart) (output name +
  `videoBitrateInMbps` / `targetSizeMb` / `videoFps` / `twoPass` / `faststart`),
  [`src/audio_config.dart`](lib/src/audio_config.dart) (`AudioConfig` —
  `bitrate` / `sampleRate`), [`src/video_edit.dart`](lib/src/video_edit.dart)
  (`VideoEdit` — `trimStartMs` / `trimEndMs` / `rotationDegrees` +
  `brightness` / `contrast` / `saturation` (clamped in `toMap()`); the top-level
  `edit:` param on both entry points),
  [`src/video_format.dart`](lib/src/video_format.dart)
  (`VideoFormat { h264, h265 }`), [`src/hdr_mode.dart`](lib/src/hdr_mode.dart)
  (`HdrMode { toSdr, keep }`),
  [`src/android_config.dart`](lib/src/android_config.dart) (`AndroidConfig` +
  `SaveAt`), [`src/ios_config.dart`](lib/src/ios_config.dart) (`IOSConfig`),
  [`src/background_config.dart`](lib/src/background_config.dart) (`BackgroundConfig`
  with `toMap()` — the shape the natives parse).

**Behaviour to preserve:**

- **Argument-map keys are the contract.** The keys passed to `invokeMethod`
  (`videoName`, `isMinBitrateCheckEnabled`, `saveAt`, `videoFormat`, `hdrMode`
  (`"toSdr"`/`"keep"`), `background`,
  the output-control keys `targetSizeBytes` / `videoFps` / `audioBitrate` /
  `audioSampleRate` / `twoPass` / `faststart` (`videoFps` is also read by
  `getCompressionEstimate`), the nested `edit` map
  (`trimStartMs` / `trimEndMs` / `rotationDegrees`), the batch-only
  `maxConcurrent`, the opt-in `debugLogging`, and the thumbnail keys
  `positionInMs` / `quality` / `exact` (top-level for `getVideoThumbnail`, per
  map in `requests` for `getVideoThumbnails`), …) must match the keys the
  natives read via
  `call.argument(...)` / `args[...]`. Renaming a key here means renaming it in all
  three natives.
- **Two failure-delivery modes, kept distinct:** `compressVideo` /
  `compressVideos` *throw* a typed exception only for a **classified** failure
  (via `_exceptionFor`) and otherwise *return* `OnFailure` (batch slots never
  throw); the introspection methods (`getMediaInfo`, `getVideoThumbnail`,
  `getVideoThumbnails`, `getCompressionEstimate`) *always throw* on error
  (mapping a native `PlatformException` code).
- **Defensive numeric parsing** — channel numbers arrive as `int` or `double`
  unpredictably; always coerce with `(x as num?)?.toDouble()` / `.toInt()`.
- `compressVideos` short-circuits an empty `paths` list to `[]` and asserts
  `paths.length == videoNames.length` before touching the channel.

---

## Android layer — [`android/`](android/)

Two distinct parts: a thin Flutter **bridge** and a vendored **transcode engine**.

**Bridge** — [`LightCompressorPlugin.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/LightCompressorPlugin.kt)
implements `MethodCallHandler` + `EventChannel.StreamHandler` + `ActivityAware`.
It parses the argument map, requests storage permission in an API-level-aware way
(`READ_MEDIA_VIDEO` on API 33+, `READ/WRITE_EXTERNAL_STORAGE` on legacy), drives
`VideoCompressor.start`, and marshals the `CompressionListener` callbacks into
result maps (via `replyOnce` for single / per-index `record` for batch). It also
implements `getMediaInfo` / `getVideoThumbnail` / `getVideoThumbnails` with
`MediaMetadataRetriever` on a worker thread, `getCompressionEstimate` (the
size/bitrate prediction, computed here from metadata), `isCompressing`
(delegating to `VideoCompressor.isCompressing()`), and `clearCache` (deletes
`.mp4`/`.jpg` from the app cache dir).

**Engine** — [`lightcompressorlibrary/`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/),
a vendored fork of the LightCompressor library:

- [`VideoCompressor.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/VideoCompressor.kt)
  — entry `object` (a `MainScope` coroutine scope). `start()` validates, then
  `doVideoCompression()` launches one `Dispatchers.IO` coroutine per URI, **bounded
  by a `Semaphore` sized from `Configuration.maxConcurrent` (coerced `>= 1`), or
  `MAX_CONCURRENT_COMPRESSIONS = 2` when unset** — running a whole batch in
  parallel oversubscribes the hardware codecs and surfaces as "Surface frame wait
  timed out". `cancel()` flips `isRunning = false` and cancels all jobs.
  `classifyThrowable` maps `SecurityException`→`PERMISSION`,
  `FileNotFoundException`→`NOT_FOUND`, else `UNKNOWN`. Also defines the
  `VideoQuality` and `VideoFormat` enums. `getMediaPath` reads a file URI (what
  the plugin passes) in place; only a content URI is copied into the cache, and
  only that copy is deleted afterwards — never a caller's source, even one that
  lives in the cache (file_picker's picks do).
- [`compressor/Compressor.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/compressor/Compressor.kt)
  — the actual decode→GL→encode→`MediaMuxer` pipeline; the `@Volatile isRunning`
  flag lives here. Also home to the target-size bitrate solver
  (`MIN_BITRATE` floor), frame-dropping for `videoFps`, the AAC audio re-encode
  (`transcodeAudioToBuffer` + muxer track ordering), and the two-pass corrective
  loop (`TWO_PASS_TOLERANCE`, a fresh `MediaExtractor` per pass, temp-file replace).
  Native editing: trim — `seekTo(trimStartUs)`, drop-before / EOS-after the range in
  the decode loop, PTS rebased to 0 (video + both audio paths) — rotate, as a
  `setOrientationHint` applied *after* the source-rotation normalization — and
  colour, baked by the `TextureRenderer` fragment shader (identity uniforms when
  no colour, so it stays free).
  **Large-file note:** `transcodeAudioToBuffer` spills the re-encoded AAC to a
  temp file (in the cache dir, deleted when compression finishes; re-read for
  each two-pass run) and `writeBufferedAudio` streams it into the muxer, so the
  AAC re-encode path's memory stays flat regardless of audio *duration* — it
  can't write straight to the muxer because `MediaMuxer` needs the audio format
  before `start()`. The remaining large-file limit: `MediaMuxer`'s MP4 writer
  uses 32-bit box offsets, so outputs near **4 GB** can fail/truncate (documented
  in the README's "Large files & memory"). (The size/bitrate/PTS math is
  `Long`/`Double`; only Apple's `getMediaInfo` had a 32-bit `fileSize`
  truncation, since fixed via `int64Value`.)
- [`config/Configuration.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/config/Configuration.kt)
  — the `Configuration` settings data class **and** the `StorageConfiguration`
  strategies that decide where output lands: `SharedStorageConfiguration`
  (MediaStore), `AppSpecificStorageConfiguration` (app `filesDir`),
  `CacheStorageConfiguration`, plus the `SaveLocation` enum.
  [`config/VideoResizer.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/config/VideoResizer.kt)
  is the output-resolution math (`auto` / `scale` / `limitSize` / `matchSize`).
- [`video/InputSurface.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/video/InputSurface.kt),
  [`OutputSurface.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/video/OutputSurface.kt),
  [`TextureRenderer.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/video/TextureRenderer.kt)
  — the EGL/OpenGL surfaces (EGL14 context + `SurfaceTexture` + GLES2 shaders)
  that pipe decoder output into encoder input.
  [`video/Result.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/video/Result.kt)
  is the internal transcode result.
  [`video/FrameGrabber.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/video/FrameGrabber.kt)
  is the thumbnail fallback when `MediaMetadataRetriever` cannot decode a frame
  (Dolby Vision / 10-bit): the compressor's own decode → SurfaceTexture → GL
  path, drawn into an RGBA `ImageReader`.
  [`video/FramePicker.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/video/FramePicker.kt)
  decides which decoded frame it draws: the first (the sync frame), or for an
  `exact` thumbnail the one nearest to the requested time.
- [`utils/`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/utils/)
  — `CompressorUtils.kt` (bitrate / codec-capability / track helpers: `getBitrate`,
  `findTrack`, `isHevcHardwareEncoderAvailable`, `setOutputFileParameters`,
  `defaultEncoderCapabilities`, `encoderOutputSize`, …),
  `FileUtils.kt` (the `saveVideoInExternal` MediaStore writer used by shared
  storage), `NumbersUtils.kt` (dimension rounding, `alignOutputSize`),
  `CodecLevels.kt` (lowest fitting H.264 / HEVC level), `StallWatchdog.kt`
  (no-progress guard for the codec loops), `FailureMessages.kt`
  (`describeFailure`), `Mp4Faststart.kt` (the pure-JVM `moov`-to-front rewrite
  behind `faststart`, called from `Compressor.compressVideo` on the final
  output; see the invariant above), `FreeSpace.kt` (the free-space
  need/decision/message and the volume grouping, plus the `StatFs` read).
  `NumbersUtils.kt` also has `encodedFrameRate` and `fitOutputSize` (the
  frame-rate step-down). `ReleaseOnce.kt` releases a native object at most
  once (see the invariant above). `TerminalReport.kt` (next to
  `VideoCompressor.kt`) is the exactly-once terminal-callback guard.
- **Unit tests** — [`android/src/test/kotlin/`](android/src/test/kotlin/) (JUnit,
  test-only dependency): the pure logic above — levels, output size, the stall
  watchdog, failure text, the thumbnail frame picker, the terminal report
  (including a job cancelled before it is dispatched), the faststart rewrite
  (synthetic MP4 layouts: `stco` / `co64`, `largesize` boxes, already-faststart
  and malformed input), the frame-rate step-down, the free-space decision and
  the release-once guard.
  Run through the example app's Gradle (see Common commands).
- [`CompressionInterface.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/lightcompressorlibrary/CompressionInterface.kt)
  — the threading-annotated `CompressionListener` and the `CompressionErrorType`
  enum with `toWireValue()` (the source of the `failureType` strings).

**Background execution** —
[`CompressionForegroundService.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/CompressionForegroundService.kt)
(ongoing notification with live progress + a Cancel action) and
[`CompressionCancelReceiver.kt`](android/src/main/kotlin/com/gurfdev/light_compressor_v2/CompressionCancelReceiver.kt),
both declared in
[`AndroidManifest.xml`](android/src/main/AndroidManifest.xml) along with the
foreground-service / notification permissions. **Never `stopService` before
`startForeground`:** Android kills the app
(`ForegroundServiceDidNotStartInTimeException`) when a service started with
`startForegroundService` is stopped before it promotes itself — which a
compression that fails at once used to do. `stop()` only records such an early
stop; the service promotes itself and then calls `stopSelf(startId)`.

**Build** — Kotlin DSL ([`build.gradle.kts`](android/build.gradle.kts)), **minSdk 24**.
Built through the example app, not standalone. The floor stays 24 **by toolchain**:
recent Flutter's Gradle dependency checker *errors* an app `minSdk < 23` and
*warns* `< 24`, with no opt-out — so lowering the plugin below 24 cannot help any
consumer on a current Flutter. The `Build.VERSION.SDK_INT` runtime gates all have
correct ≤22 fallbacks (so the engine *runs* on 21+), but it is **not lint-clean
below 29**: `lint` at minSdk 21 reports harmless `InlinedApi` constants
(`KEY_LEVEL`, `KEY_COLOR_*`, MediaStore `RELATIVE_PATH` / `IS_PENDING` /
`VOLUME_EXTERNAL_PRIMARY`) **and** one real `NewApi` error —
`MediaStore.Downloads.EXTERNAL_CONTENT_URI` (API 29) in
`FileUtils.saveVideoInExternal`, runtime-safe only because its caller gates
`SDK_INT >= Q` (a guard lint can't see). Do not lower the floor without
re-checking the Flutter threshold **and** running the plugin's `lint` (it would
first need `@RequiresApi` annotations on the MediaStore writer).

**SDK/Flutter floor (`pubspec.yaml`)** — the package declares `sdk: ^3.5.0` /
`flutter: ">=3.24.0"`. The Dart code alone only needs 3.0 (`sealed class` in
[`batch_event.dart`](lib/src/batch_event.dart)); the binding floor is the **native
build** — `compileSdk 34` above needs **AGP 8.1.1+** (stock from ~Flutter 3.16),
and 3.24 is the SwiftPM baseline. Don't drop below 3.24 without re-checking both: a
lower value (e.g. 3.10) lets the Dart resolve but fails a stock Android build.

---

## Apple layers — [`ios/`](ios/) and [`macos/`](macos/)

Each is a SwiftPM package (`…/Package.swift`) **plus** a CocoaPods podspec
(`…/light_compressor_v2.podspec`); Flutter ≥ 3.24 prefers SwiftPM and falls back
to CocoaPods. Sources sit under `…/Sources/light_compressor_v2/`:

- **Bridge** — iOS
  [`SwiftLightCompressorPlugin.swift`](ios/light_compressor_v2/Sources/light_compressor_v2/SwiftLightCompressorPlugin.swift)
  / macOS
  [`LightCompressorPlugin.swift`](macos/light_compressor_v2/Sources/light_compressor_v2/LightCompressorPlugin.swift)
  — registers the three channels, dispatches the methods, applies `replyOnce` /
  per-index `record`, saves to the Photos library when `saveInGallery`, and
  implements `getMediaInfo` / `getVideoThumbnail` / `getVideoThumbnails` /
  `getCompressionEstimate` / `isCompressing` / `clearCache`. A nested
  `BatchStreamHandler` backs the batch EventChannel.
- **Engine** — `LightCompressor.swift` — the `AVFoundation` transcoder:
  `AVAssetReader` → `AVAssetWriter` (created with `fileType: .mp4` so the
  container matches the `.mp4` name), quality→bitrate math, HEVC selection with
  silent H.264 fallback, progress + completion callbacks, the typed `MediaError`,
  the static `mediaInfo` / `thumbnail` / `clearCache` helpers, the
  `estimate(...)` behind `getCompressionEstimate`, and the `FreeSpace` helpers
  (the free-space need/decision/message, shared with the Matroska copy). The
  `cancel` flag rides on the returned `Compression` handle. It also has the
  target-size solver, frame-dropping for `videoFps`, the AAC audio re-encode, and
  the two-pass corrective loop — the transcode body is factored into a re-callable
  `encodePass(...)` (each pass streams 0..<100, so the terminal signal is the
  result, never a mid-stream 100) driven from the pass-1 completion. Native
  editing: trim — each reader's `timeRange` + a
  `startSession(atSourceTime:)` at the range start (output rebased to 0; reported
  duration = trimmed) — rotate, by composing the quarter-turn onto
  `videoWriterInput.transform` — and colour, by reading through an
  `AVAssetReaderVideoCompositionOutput` driven by a `CIColorControls` filter
  (only when a colour knob is set; otherwise the cheap track output).
  `faststart` is `shouldOptimizeForNetworkUse` on each pass's `AVAssetWriter`.
  **Batch throttling:** `compressVideo(videos:)` no longer starts every
  video at once — the per-video work moved into a nested `startVideo(...)` driven
  by an async pump on a private serial scheduler that keeps at most
  `maxConcurrent` (`?? count`, so unset = start-all) in flight, each finishing
  video freeing its slot via a single `onDone` funnel; the method still returns
  the `Compression` handle immediately.
- **`MatroskaRemuxer.swift`** — Matroska input: an EBML reader (SimpleBlock /
  BlockGroup, Xiph / EBML / fixed lacing, unknown-size Segment and Clusters,
  header stripping, the Colour element incl. HDR10 metadata), the index of the
  chosen tracks, and the passthrough `AVAssetWriter` that writes the .mp4 copy;
  `MatroskaSource` is the cached front door. See the Matroska invariant above.
- **`extensions/Encodable.swift`** — the `toJson` used to encode the
  single-compress reply.

> **Sync rule (important).** The **engine** (`LightCompressor.swift`,
> `MatroskaRemuxer.swift`) and `extensions/Encodable.swift` are
> **byte-identical** between `ios/` and `macos/`
> — edit the iOS copy, then copy it verbatim to macOS. The **plugin files are
> NOT identical** and must be edited per-platform: macOS imports `FlutterMacOS`
> (vs `Flutter`), is named `LightCompressorPlugin` (vs `SwiftLightCompressorPlugin`),
> is written in an older inlined style, and adds a macOS-only `BackgroundExecution`
> class. **Never blind-copy the plugin file across platforms.**

**Optional channel arguments (Apple):** read them as `args[key] as? T`, never
`as? T?` inside an `if let` chain. A Dart `null` arrives as `NSNull`, and since
the OS 27 runtimes `NSNull as? Int?` no longer yields `.some(nil)` — the binding
fails. That once made the macOS `startCompression` reject every call with
`INVALID_ARGS` with no change in our code.

**Background behaviour differs by design:** iOS has **no** background support
(the OS suspends transcoding); macOS suppresses **App Nap** via
`BackgroundExecution` (`ProcessInfo.beginActivity(.idleSystemSleepDisabled)`) when
a `BackgroundConfig` is passed — its notification fields are ignored.

**Minimum versions:** iOS 11, macOS 10.15. Photo-library save needs
`NSPhotoLibraryUsageDescription` in the host app's Info.plist.

---

## Example app & integration tests — [`example/`](example/)

The demo app is also the only place the native pipeline runs end-to-end.

- **App** — [`lib/main.dart`](example/lib/main.dart),
  [`lib/single_compress_view.dart`](example/lib/single_compress_view.dart),
  [`lib/batch_compress_view.dart`](example/lib/batch_compress_view.dart),
  [`lib/video_player.dart`](example/lib/video_player.dart),
  [`lib/utils/file_utils.dart`](example/lib/utils/file_utils.dart). Uses
  `file_picker` to choose sources and `video_player` to preview output. Its
  Material widgets come from `package:material_ui` (Flutter 3.50 deprecated
  `package:flutter/material.dart`) — an **example-only** dependency that needs
  Flutter ≥ 3.47; the plugin's `lib/` uses no Material and keeps its 3.24 floor.
- **Integration tests** (run on a real device/emulator/simulator):
  - [`integration_test/plugin_integration_test.dart`](example/integration_test/plugin_integration_test.dart)
    — the main suite: metadata, thumbnails, options, progress streams,
    cancellation, lifecycle, and the *batch resilience* group (one bad path must
    not sink the others; input order preserved).
  - [`integration_test/hevc_compression_test.dart`](example/integration_test/hevc_compression_test.dart)
    — H.264 / H.265 selection and the automatic fallback (`usedFormat`).
  - [`integration_test/preflight_test.dart`](example/integration_test/preflight_test.dart)
    — `getCompressionEstimate`, batch `getVideoThumbnails`, and `isCompressing`
    (the introspection methods).
  - [`integration_test/target_size_test.dart`](example/integration_test/target_size_test.dart),
    [`fps_test.dart`](example/integration_test/fps_test.dart),
    [`audio_test.dart`](example/integration_test/audio_test.dart), and
    [`two_pass_test.dart`](example/integration_test/two_pass_test.dart) — the
    output-control options (target size, frame-rate downsample, AAC audio re-encode
    — plus a PCM-audio `.mov` source, checked by the audio track's size —
    two-pass). The corrective second pass only runs when pass 1 overshoots, so a
    highly compressible clip stays single-pass (`passesUsed == 1`). The audio
    test also covers 5.1 sources (stereo when re-encoded on Apple, six channels
    on Android and when copied — read from the `esds` box by
    `readMp4AacChannels`) and an AAC
    sample rate the encoder rejects.
  - [`integration_test/faststart_test.dart`](example/integration_test/faststart_test.dart)
    — `faststart`: `moov` precedes `mdat` in the output (top-level boxes read by
    `readMp4TopLevelBoxes` / `expectFaststart`), `compressedSize` matches the
    final file and the video still decodes — single, with audio, after a
    two-pass run, and for every video of a batch. The short clips' Android
    output already has `moov` up front (it fits the box `MediaMuxer` reserves
    after `ftyp`), so `sample_long.mp4` covers the real rewrite: without the
    option its output must have `moov` after `mdat` (asserted, so a too-short
    fixture fails instead of passing vacuously); with it, the output is
    faststart, keeps the source's duration and decodes near its end.
  - [`integration_test/edit_test.dart`](example/integration_test/edit_test.dart)
    — the native editing: trim yields an output of ~the requested length (and
    shorter than the source), a 90° rotate swaps the displayed dims vs an
    unrotated baseline (source-agnostic), and `saturation: 0` desaturates the
    output toward grayscale (decoded via `dart:ui`).
  - [`integration_test/input_variety_test.dart`](example/integration_test/input_variety_test.dart)
    — input-variety coverage: no-audio, rotated, and HEVC *input* clips (each
    derived from the sample via the plugin's own pipeline), and an audio-only
    file (`sample_audio_only.mp4`): media info, thumbnails, the estimate,
    compression (with the min-bitrate check on and off) and a batch slot all
    report it as unsupported.
  - [`integration_test/thumbnail_exact_test.dart`](example/integration_test/thumbnail_exact_test.dart)
    — `exact` thumbnails: positions inside the first GOP, from the keyframe
    times in the clip's `stss` / `stts` / `ctts` / `elst` (`readMp4VideoTiming`),
    compared as decoded JPEGs — exact frames there differ from the keyframe and
    from each other, the default near the keyframe and an exact frame at it stay
    on it, `getVideoThumbnails` honours each request's flag; also past the end,
    and the HDR clip (Android's `FrameGrabber` path).
  - [`integration_test/hdr_test.dart`](example/integration_test/hdr_test.dart)
    — iPhone-style HDR sources (10-bit HEVC, HLG with Dolby Vision 8.4, and PQ):
    `MediaInfo.isHdr`, compression to SDR by default (output `isHdr == false`),
    `HdrMode.keep` (Main10 with the source's HLG/PQ tags, read from `colr` /
    `hvcC` / `dvvC` via `readMp4VideoFacts`; SDR on Android, with colour
    adjustments, and for SDR sources), and a thumbnail.
  - [`integration_test/mkv_test.dart`](example/integration_test/mkv_test.dart)
    — Matroska input: media info, thumbnails (also two calls at once on the same
    file), the estimate, compression of H.264 and HDR HEVC clips (incl. keeping
    HLG and PQ with HDR10 metadata, and a clip without audio), a batch mixing
    .mkv and .mp4, and an unsupported codec (`UnsupportedVideoException` from
    media info, a thumbnail, the estimate and compression on every platform).
  - [`integration_test/output_format_test.dart`](example/integration_test/output_format_test.dart)
    — the output's shape: a 1080p source kept at its resolution stays 1920×1080,
    a scaled preset keeps the aspect ratio, and the declared codec level (read from
    `avcC` / `hvcC`) fits 1080p.
  - [`integration_test/preflight_checks_test.dart`](example/integration_test/preflight_checks_test.dart)
    — the checks before writing: an output that clearly can't fit fails at once as
    an `OnFailure` (alone and in a batch; iOS/macOS only — Android caps the bitrate
    it would take to need more space than a device has), and the estimate's output
    size equals the real output's (H.264/H.265, auto resize and original size,
    and at a lower `videoFps`).
  - [`integration_test/background_test.dart`](example/integration_test/background_test.dart)
    — `BackgroundConfig`: a background compression that fails at once (and
    one right after a successful run) must not crash the app — on Android
    an early foreground-service stop used to.
  - [`integration_test/benchmark_test.dart`](example/integration_test/benchmark_test.dart)
    — **not a correctness test:** runs the matrix (quality presets × H.264/H.265)
    and prints a Markdown table of size-reduction + wall-clock time. Also benchmarks
    large local clips read by device path (`adb push` to the app's external files
    dir) with incremental per-row output — used to capture real benchmark numbers.
  - [`integration_test/support.dart`](example/integration_test/support.dart) —
    shared helpers (e.g. `expectReadableVideo`).
  - `integration_test/assets/sample.mp4` — a short sample clip the tests feed in
    (loaded via `prepareSampleSource()` in `support.dart`). The tests **skip
    cleanly when it is absent or still the committed placeholder** (anything under
    ~5 KB is treated as the placeholder). The clip is excluded from the published
    package — see `.pubignore`. `sample.mp4` is video-only; the other fixtures
    carry what it lacks — `sample_audio.mp4` (AAC), `sample_audio_only.mp4`
    (one second of that AAC with no video track), `sample_pcm.mov` (PCM audio),
    `sample_hdr.mp4` (HLG + Dolby Vision 8.4), `sample_hdr_pq.mp4` (PQ /
    HDR10), `sample_surround.mov` (5.1 PCM), `sample_surround.mp4` (5.1 AAC),
    `sample_long.mp4` (60 s of drawn 320×240 H.264, ~180 KB, 1800 frames —
    enough that `MediaMuxer` writes its `moov` last; `tools/make_long_clip.swift`
    explains the numbers) and
    the Matroska clips `sample_h264.mkv`, `sample_hevc_hdr.mkv`,
    `sample_hevc_pq.mkv` and `sample_unsupported.mkv` (each with different
    Matroska features; `tools/make_mkv.swift` lists the commands). All but
    `sample_surround.mov` (made with AVFoundation) are generated natively on
    macOS by the AVFoundation scripts in `integration_test/tools/` (no ffmpeg or
    mkvmerge).

---

## Common commands

```bash
# Dart unit tests (no device needed).
flutter test
flutter test test/models_test.dart                   # one file
flutter test --plain-name "keeps input order"         # one test by name

# Android (Kotlin) unit tests — pure engine logic, JVM only (CI runs these too).
cd example/android && ./gradlew :light_compressor_v2:testDebugUnitTest
# results: example/build/light_compressor_v2/test-results/testDebugUnitTest/

# Static analysis + formatting (CI gates; both must be clean).
flutter analyze
dart format .                                         # apply
dart format --output=none --set-exit-if-changed .     # check only (as CI runs it)

# Integration tests — REAL native pipeline; require a device/emulator/simulator.
flutter devices
cd example
flutter test integration_test/plugin_integration_test.dart -d <deviceId>
flutter test integration_test/hevc_compression_test.dart   -d <deviceId>

# Run the demo app (also how the native code gets compiled).
cd example && flutter run

# Pre-publish dry run (uses .pubignore, not .gitignore, for the archive).
flutter pub publish --dry-run
```

Native code is built **through the example app** — there is no standalone plugin
build step.

## Conventions & release notes

- **Native codecs only** — never ffmpeg/ffprobe, anywhere, ever (see top).
- **Apple sync rule** — engine, `MatroskaRemuxer.swift` + `Encodable.swift` are copy-identical iOS↔macOS;
  plugin files are per-platform (see the Apple section). Enforced by
  [`test/apple_engine_sync_test.dart`](test/apple_engine_sync_test.dart) (runs
  under `flutter test`, so CI fails on drift) — after editing the iOS engine,
  copy it to macOS or this test goes red.
- **Strict lint.** [`analysis_options.yaml`](analysis_options.yaml) enables a
  large explicit rule set (e.g. `always_specify_types`, `prefer_single_quotes`,
  `sort_constructors_first`, `directives_ordering`) — *not* stock `flutter_lints`.
  `flutter analyze` must be clean.
- **Dev / CI toolchain: Flutter 3.50.1**, pinned in
  [`ci.yml`](.github/workflows/ci.yml) (both jobs) so a new stable can't turn CI
  red on its own — moving to a newer Flutter is a deliberate change. This binds
  the repo, not consumers (the package floor above is unchanged). Under it the
  example's Android build follows Flutter 3.50's Gradle checker: the example uses
  Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20, and the build *fails* below Gradle
  9.3.1, AGP 9.1.1 or Kotlin 2.4.10. Flutter 3.50 also rewrites a few files on
  its own — the `analyzer: exclude:` entries in both `analysis_options.yaml`
  files (`flutter pub get`) and the example's deployment targets (iOS 15.0,
  macOS 12.0, what its engine frameworks are built for). Keep them: reverted,
  the tool re-applies them on the next run.
- **Source and code comments are in English** (user-facing communication is in
  Russian).
- **Releasing:** bump the version in [`pubspec.yaml`](pubspec.yaml), add a
  [`CHANGELOG.md`](CHANGELOG.md) entry, and **update the install snippet version
  in [`README.md`](README.md)** (the `light_compressor_v2: ^x.y.z` line — easy to
  forget); [`.pubignore`](.pubignore) (which pub uses *instead of* `.gitignore`)
  controls what ships — it must keep excluding `test/`, `coverage/` and
  `example/test/` (an uncommitted `.pubignore` edit was once lost, so an archive
  shipped `test/`; verify with `flutter pub publish --dry-run`). `git push` and
  `flutter pub publish` are done by the maintainer — the agent environment has no
  git credentials.
- **Commit messages** carry no `Co-Authored-By` / agent-attribution trailer.
