package com.gurfdev.light_compressor_v2.lightcompressorlibrary.compressor

import android.content.Context
import android.media.*
import android.net.Uri
import android.os.Build
import android.util.Log
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.CompressionErrorType
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.CompressionProgressListener
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.ProgressInfo
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.VideoFormat
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.config.Configuration
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.encoderOutputSize
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.findTrack
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.frameRateOf
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.isHdr
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.isHevcHardwareEncoderAvailable
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.getBitrate
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.prepareVideoHeight
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.prepareVideoWidth
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.printException
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.remapDolbyVisionForDecoding
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.CompressorUtils.setOutputFileParameters
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.Mp4Faststart
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.ReleaseOnce
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.StallWatchdog
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.availableBytes
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.describeFailure
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.encodedFrameRate
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.estimatedBytes
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.isClearlyShortOfSpace
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.notEnoughSpaceMessage
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.onSameVolume
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils.requiredFreeBytes
import com.gurfdev.light_compressor_v2.lightcompressorlibrary.video.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import kotlin.math.roundToInt

object Compressor {

    // 2Mbps
    private const val MIN_BITRATE = 2000000

    // A two-pass run triggers a corrective second pass only when the
    // first pass overshoots the target by more than this fraction.
    private const val TWO_PASS_TOLERANCE = 0.10

    // H.264 Advanced Video Coding
    private const val MIME_TYPE = "video/avc"
    // H.265 High Efficiency Video Coding
    private const val HEVC_MIME = "video/hevc"
    private const val MEDIACODEC_TIMEOUT_DEFAULT = 100L

    // A codec that delivers nothing for this long is treated as stuck, so the
    // call fails instead of never completing.
    private const val STALL_TIMEOUT_MS = 30_000L

    // Tag for opt-in debug logging (gated on Configuration.debugLogging).
    private const val DEBUG_TAG = "LightCompressor"

    /** A path reduced to its base name, for privacy-safe debug logging. */
    private fun redact(path: String?): String =
        path?.substringAfterLast('/') ?: "?"

    private const val NO_VIDEO_TRACK = "No video track found in the source file."

    private const val INVALID_BITRATE =
        "The provided bitrate is smaller than what is needed for compression " +
                "try to set isMinBitRateEnabled to false"

    @Volatile
    var isRunning = true

    /**
     * Compresses [srcUri] into [destination]. [copyDirectory] is where the
     * finished file is copied afterwards while it still exists (shared
     * storage), or null; the free-space check counts that copy.
     */
    suspend fun compressVideo(
        index: Int,
        context: Context,
        srcUri: Uri,
        destination: String,
        configuration: Configuration,
        listener: CompressionProgressListener,
        copyDirectory: File? = null,
    ): Result = withContext(Dispatchers.Default) {

        val file = File(srcUri.path ?: "")
        if (!file.exists() || file.length() == 0L) {
            return@withContext Result(
                index,
                success = false,
                failureMessage = "File does not exist or is empty (size 0). It may not have been fully copied by file_picker.",
                errorType = CompressionErrorType.NOT_FOUND
            )
        }

        // The native objects and descriptors below are released by the finally
        // at the end, on every exit path: each early failure return, an
        // exception, a cancel and success. start() releases the pass-1
        // extractor early on its own path; ReleaseOnce makes the finally's
        // second call a no-op.
        val extractor = MediaExtractor()
        val releaseExtractor = ReleaseOnce { extractor.release() }
        // Retrieve the source's metadata to be used as input to generate new values for compression
        val mediaMetadataRetriever = MediaMetadataRetriever()
        val releaseRetriever = ReleaseOnce { mediaMetadataRetriever.release() }

        var fisRetriever: FileInputStream? = null
        var fisExtractor: FileInputStream? = null
        // Deleted by the finally too: the re-encoded-audio spill file.
        var audioSpillFile: File? = null
        // The body below is not indented under this try; its finally closes
        // compressVideo.
        try {

        try {
            fisRetriever = FileInputStream(file)
            mediaMetadataRetriever.setDataSource(fisRetriever.fd)
        } catch (exception: Exception) {
            printException(exception)
            // The fd-based source failed; drop it and fall back to a Uri source.
            try { fisRetriever?.close() } catch (ignored: Exception) {}
            fisRetriever = null
            try {
                mediaMetadataRetriever.setDataSource(context, srcUri)
            } catch (inner: Exception) {
                printException(inner)
                return@withContext Result(
                    index,
                    success = false,
                    failureMessage = "Retriever failed: ${describeFailure(inner)}",
                    errorType = CompressionErrorType.UNSUPPORTED
                )
            }
        }
        // IMPORTANT: do NOT close fisRetriever here. MediaMetadataRetriever reads
        // the fd lazily during extractMetadata(); closing it now makes every
        // metadata lookup return null (observed on Qualcomm/MIUI devices), which
        // breaks duration/bitrate detection. It is closed in the finally below.

        try {
            fisExtractor = FileInputStream(file)
            extractor.setDataSource(fisExtractor.fd)
        } catch (exception: Exception) {
            printException(exception)
            try { fisExtractor?.close() } catch (ignored: Exception) {}
            fisExtractor = null
            try {
                extractor.setDataSource(context, srcUri, null)
            } catch (inner: Exception) {
                printException(inner)
                return@withContext Result(
                    index,
                    success = false,
                    failureMessage = "Extractor failed: ${describeFailure(inner)}",
                    errorType = CompressionErrorType.UNSUPPORTED
                )
            }
        }
        // IMPORTANT: keep fisExtractor open for the whole compression; the
        // extractor reads samples from this fd until it is released.

        // A file without a video track the extractor reads (audio only, or a
        // video codec it doesn't know) is unsupported. Checked first, so the
        // min-bitrate check below doesn't judge the audio's bitrate instead.
        if (findTrack(extractor, isVideo = true) < 0) {
            return@withContext Result(
                index,
                success = false,
                failureMessage = NO_VIDEO_TRACK,
                errorType = CompressionErrorType.UNSUPPORTED,
            )
        }

        val height: Double = prepareVideoHeight(mediaMetadataRetriever)

        val width: Double = prepareVideoWidth(mediaMetadataRetriever)

        val rotationData =
            mediaMetadataRetriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION) ?: "0"

        val bitrateData =
            mediaMetadataRetriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_BITRATE) ?: "0"

        val durationData =
            mediaMetadataRetriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)


        val hasVideo = mediaMetadataRetriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO)

        // Duration from retriever is in milliseconds, convert to microseconds
        var duration = (durationData?.toLongOrNull() ?: 0L) * 1000L

        if (duration <= 0L) {
            // Try to extract duration from MediaExtractor if Retriever failed.
            val videoIndex = findTrack(extractor, true)
            if (videoIndex >= 0) {
                val format = extractor.getTrackFormat(videoIndex)
                if (format.containsKey(MediaFormat.KEY_DURATION)) {
                    duration = format.getLong(MediaFormat.KEY_DURATION)
                }
            }
        }

        // Fallback: use MediaPlayer to get duration
        if (duration <= 0L) {
            try {
                val mp = android.media.MediaPlayer()
                try {
                    val fis = FileInputStream(file)
                    try {
                        mp.setDataSource(fis.fd)
                        mp.prepare()
                        val durationMs = mp.duration // in milliseconds
                        if (durationMs > 0) {
                            duration = durationMs.toLong() * 1000L // to microseconds
                        }
                    } finally {
                        try { fis.close() } catch (ignored: Exception) {}
                    }
                } finally {
                    mp.release()
                }
            } catch (e: Exception) {
                Log.w("Compressor", "MediaPlayer duration fallback failed: ${e.message}")
            }
        }

        var actualBitrate = bitrateData?.toDoubleOrNull()?.toInt() ?: 0

        // Fall back to the extractor's per-track bitrate when the retriever has none.
        if (actualBitrate <= 0) {
            val videoIndex = findTrack(extractor, true)
            if (videoIndex >= 0) {
                val format = extractor.getTrackFormat(videoIndex)
                if (format.containsKey(MediaFormat.KEY_BIT_RATE)) {
                    actualBitrate = format.getInteger(MediaFormat.KEY_BIT_RATE)
                }
            }
        }

        // If bitrate is missing or unreliable, compute from file size and duration
        if (actualBitrate <= 0 && duration > 0L) {
            val durationSec = duration / 1000000.0
            if (durationSec > 0) {
                actualBitrate = ((file.length() * 8.0) / durationSec).toInt()
                Log.i("Compressor", "Computed bitrate from file size: $actualBitrate bps (file=${file.length()} bytes, duration=${durationSec}s)")
            }
        }
        if (actualBitrate <= 0) {
            // Neither the metadata nor a duration-based computation produced a
            // bitrate. Estimate from the source resolution instead of falling
            // back to MIN_BITRATE, which would crush HD video to a tiny output.
            actualBitrate = estimateBitrateFromResolution(width, height)
        }

        if (duration <= 0L) {
            // Last resort: estimate duration based on file size and actualBitrate.
            // Note: this is only used for the progress denominator; the value
            // reported back to Dart is replaced with the exact duration measured
            // during transcoding (see start()).
            val durationSeconds = file.length() / (actualBitrate / 8.0)
            duration = (durationSeconds * 1000000.0).toLong()
            if (duration <= 0L) duration = 1L
        }

        var rotation = rotationData?.toDoubleOrNull()?.toInt() ?: 0
        val bitrate = actualBitrate

        // Native editing: resolve the kept time range in microseconds.
        // The output timeline is rebased to 0, so the *output* duration — used by
        // the size solver, the progress denominator and the reported duration — is
        // the trimmed length. loopTrimEndUs == Long.MAX_VALUE means "to the end".
        val trimStartUs =
            ((configuration.trimStartMs ?: 0L) * 1000L).coerceIn(0L, duration)
        val trimEndUs =
            if (configuration.trimEndMs != null)
                (configuration.trimEndMs!! * 1000L).coerceIn(trimStartUs + 1L, duration)
            else duration
        val loopTrimEndUs =
            if (configuration.trimEndMs != null) trimEndUs else Long.MAX_VALUE
        val outDurationUs = (trimEndUs - trimStartUs).coerceAtLeast(1L)

        // Native editing: color knobs baked by the GL shader. Identity
        // defaults (brightness 0, contrast 1, saturation 1) mean "no change".
        val colorBrightness = configuration.brightness?.toFloat() ?: 0f
        val colorContrast = configuration.contrast?.toFloat() ?: 1f
        val colorSaturation = configuration.saturation?.toFloat() ?: 1f

        // Check for a min video bitrate before compression
        // Note: this is an experimental value
        if (configuration.isMinBitrateCheckEnabled && bitrate > 0 && bitrate <= MIN_BITRATE)
            return@withContext Result(index, success = false, failureMessage = INVALID_BITRATE)

        // Decide the output codec. H.265 is used only when the caller asked for
        // it AND the device exposes a hardware HEVC encoder; otherwise we fall
        // back to H.264 so compatibility is never silently broken. Decided
        // before the size, which is rounded to what that encoder takes.
        val outputMime =
            if (configuration.videoFormat == VideoFormat.H265 && isHevcHardwareEncoderAvailable())
                HEVC_MIME
            else
                MIME_TYPE

        // The rate the encoder runs at: the source's, or a lower videoFps.
        val sourceVideoTrack = findTrack(extractor, isVideo = true)
        val sourceFps =
            if (sourceVideoTrack >= 0) frameRateOf(extractor.getTrackFormat(sourceVideoTrack)) else 0
        val outputFps = encodedFrameRate(sourceFps, configuration.videoFps)

        //Handle new width and height values. The encoder gets the frame
        //upright (sides swapped for a quarter-turn source), so the size is
        //aligned in that orientation and kept in the stored one until the swap
        //below. A size the encoder can't run at outputFps is stepped down
        //until it can.
        val resizer = configuration.resizer
        val target = resizer?.resize(width, height) ?: Pair(width, height)
        val quarterTurn = rotation == 90 || rotation == 270
        val upright = encoderOutputSize(
            outputMime,
            if (quarterTurn) target.second else target.first,
            if (quarterTurn) target.first else target.second,
            outputFps,
        )
        var newWidth = if (quarterTurn) upright.second else upright.first
        var newHeight = if (quarterTurn) upright.first else upright.second

        // Handle new bitrate value. Precedence: an explicit videoBitrateInMbps
        // wins; else a requested target output size is solved for; else the
        // quality preset is used.
        var targetSizeMet = true
        val newBitrate: Int = when {
            configuration.videoBitrateInMbps != null ->
                (configuration.videoBitrateInMbps!!.toDouble() * 1_000_000).roundToInt()

            configuration.targetSizeBytes != null -> {
                val durationSec = outDurationUs / 1000000.0
                // Reserve bits for the (passed-through) audio track and ~3%
                // container overhead, then solve for the video bitrate.
                val audioBps =
                    if (configuration.disableAudio) 0 else findAudioBitrate(extractor)
                val totalBudgetBits = configuration.targetSizeBytes!! * 8.0
                val audioBits = audioBps.toDouble() * durationSec
                val videoBudgetBits = totalBudgetBits * 0.97 - audioBits
                val solvedBps =
                    if (durationSec > 0) videoBudgetBits / durationSec else 0.0
                // Quality floor: a flat MIN_BITRATE (2 Mbps, whatever the
                // output resolution), but never above the source (a sub-floor
                // source can't be compressed further). A target below this
                // lands at the floor and reports targetSizeMet = false.
                val floor = minOf(MIN_BITRATE, actualBitrate).toDouble()
                targetSizeMet = solvedBps >= floor
                solvedBps.coerceIn(floor, actualBitrate.toDouble()).toInt()
            }

            else -> getBitrate(actualBitrate, configuration.quality)
        }

        // Free space: fail now rather than when the muxer runs out of room
        // near the end. The output is the video at newBitrate plus the audio
        // (re-encoded at audioBitrate, or copied at the source's rate); a
        // re-encode also spills the audio to the cache while the video
        // encodes, and shared storage copies the finished file once more.
        val audioTrackIndex =
            if (configuration.disableAudio) -1 else findTrack(extractor, isVideo = false)
        val audioOutputBps: Long = when {
            audioTrackIndex < 0 -> 0L
            configuration.audioBitrate != null -> configuration.audioBitrate!!.toLong()
            else -> findAudioBitrate(extractor).toLong()
        }
        val outputDir = File(destination).absoluteFile.parentFile ?: context.cacheDir
        val audioSpillBytes =
            if (audioTrackIndex >= 0 && configuration.audioBitrate != null &&
                onSameVolume(outputDir, context.cacheDir)
            ) estimatedBytes(configuration.audioBitrate!!.toLong(), outDurationUs) else 0L
        val neededBytes = requiredFreeBytes(
            estimatedBytes(newBitrate.toLong() + audioOutputBps, outDurationUs),
            audioSpillBytes,
            copiedOnSameVolume = copyDirectory != null && onSameVolume(outputDir, copyDirectory),
        )
        val freeBytes = availableBytes(outputDir)
        if (configuration.debugLogging) {
            Log.d(DEBUG_TAG, "space #$index needed=$neededBytes available=${freeBytes ?: "?"}")
        }
        if (isClearlyShortOfSpace(freeBytes, neededBytes)) {
            return@withContext Result(
                index,
                success = false,
                failureMessage = notEnoughSpaceMessage(neededBytes, freeBytes ?: 0L),
                errorType = CompressionErrorType.UNKNOWN,
            )
        }

        //Handle rotation values and swapping height and width if needed
        rotation = when (rotation) {
            90, 270 -> {
                val tempHeight = newHeight
                newHeight = newWidth
                newWidth = tempHeight
                0
            }

            180 -> 0
            else -> rotation
        }

        // Native editing: apply the requested quarter-turn as a
        // container orientation hint on top of the (now-upright) output. The GL
        // pipeline draws frames upright regardless of this value, so this is a
        // metadata-only rotation — stored frames are unchanged and players rotate
        // on playback. start() writes it via mediaMuxer.setOrientationHint().
        configuration.rotationDegrees?.let { rotation = (rotation + it) % 360 }

        // Re-encode the audio to AAC up front when a bitrate is
        // requested, capturing the encoder's output format + buffered samples so
        // the muxer track is described correctly. Null keeps the cheap
        // passthrough copy.
        val audioTranscode: AudioTranscodeResult? =
            if (!configuration.disableAudio && configuration.audioBitrate != null)
                transcodeAudioToBuffer(
                    context, srcUri, file, configuration.audioBitrate!!,
                    trimStartUs, loopTrimEndUs,
                )
            else null
        audioSpillFile = audioTranscode?.bufferFile

        // Two-pass. Enabled only when requested AND a target size was
        // set AND it is reachable (a floor-bound pass 1 can't be improved by a
        // lower bitrate). Pass 1 encodes at the solved bitrate; if it overshoots,
        // pass 2 re-encodes at a corrected (lower) bitrate. Capped at two passes.
        // Each pass's progress runs 0..99 (see start()); the terminal 100 is
        // emitted once, after this function returns.
        val twoPassEnabled =
            configuration.twoPass && configuration.targetSizeBytes != null && targetSizeMet
        val targetBytes = configuration.targetSizeBytes ?: 0L
        val floor = minOf(MIN_BITRATE, actualBitrate).toDouble()

        if (configuration.debugLogging) {
            Log.d(
                DEBUG_TAG,
                "plan #$index out=${redact(destination)} dims=${newWidth}x$newHeight " +
                    "bitrate=$newBitrate codec=${if (outputMime == HEVC_MIME) "h265" else "h264"} " +
                    "fps=$outputFps " +
                    "target=${configuration.targetSizeBytes ?: "-"} targetMet=$targetSizeMet " +
                    "twoPass=$twoPassEnabled rotation=$rotation " +
                    "color=[$colorBrightness,$colorContrast,$colorSaturation]",
            )
        }

        var passesUsed = 1
        // Pass 1 reuses the extractor set up above; start() releases it once it
        // is drained, and the finally below on every other path.
        var result = start(
            index, newWidth, newHeight, destination, newBitrate,
            configuration.disableAudio, extractor, releaseExtractor, listener,
            outDurationUs, rotation,
            outputMime, targetSizeMet, configuration.videoFps, outputFps, audioTranscode,
            trimStartUs, loopTrimEndUs,
            colorBrightness, colorContrast, colorSaturation,
        )

        if (twoPassEnabled && result.success && isRunning &&
            result.size > targetBytes * (1.0 + TWO_PASS_TOLERANCE)
        ) {
            val adjusted = (newBitrate.toDouble() * targetBytes / result.size)
                .coerceIn(floor, actualBitrate.toDouble()).toInt()
            // Skip pass 2 when it can't lower the bitrate (already at the floor),
            // or when there is clearly no room for its temp file next to pass 1
            // — pass 1 is a valid result, so that isn't a failure.
            val roomForPass2 = !isClearlyShortOfSpace(
                availableBytes(outputDir),
                estimatedBytes(adjusted.toLong() + audioOutputBps, outDurationUs),
            )
            if (adjusted < newBitrate && roomForPass2) {
                // Pass 2 writes to a temp; the valid pass-1 output is kept until
                // pass 2 succeeds, then atomically replaced. A fresh extractor is
                // required — start() drains and releases the one it is given.
                val tempDest = "$destination.p2.mp4"
                val pass2Extractor = MediaExtractor()
                val releasePass2Extractor = ReleaseOnce { pass2Extractor.release() }
                var pass2Fis: FileInputStream? = null
                try {
                    try {
                        pass2Fis = FileInputStream(file)
                        pass2Extractor.setDataSource(pass2Fis.fd)
                    } catch (e: Exception) {
                        printException(e)
                        try { pass2Fis?.close() } catch (ignored: Exception) {}
                        pass2Fis = null
                        pass2Extractor.setDataSource(context, srcUri, null)
                    }
                    val pass2 = start(
                        index, newWidth, newHeight, tempDest, adjusted,
                        configuration.disableAudio, pass2Extractor,
                        releasePass2Extractor, listener,
                        outDurationUs, rotation, outputMime, targetSizeMet,
                        configuration.videoFps, outputFps, audioTranscode,
                        trimStartUs, loopTrimEndUs,
                        colorBrightness, colorContrast, colorSaturation,
                    )
                    passesUsed = 2
                    if (pass2.success) {
                        try {
                            File(destination).delete()
                            File(tempDest).renameTo(File(destination))
                        } catch (e: Exception) { printException(e) }
                        result = pass2.copy(
                            path = destination,
                            size = File(destination).length(),
                        )
                    } else if (pass2.cancelled) {
                        // Cancelled mid pass-2 — report the cancellation rather
                        // than the (now stale) pass-1 success.
                        try { File(tempDest).delete() } catch (ignored: Exception) {}
                        result = pass2
                    } else {
                        // Pass 2 failed — discard it, keep the valid pass 1.
                        try { File(tempDest).delete() } catch (ignored: Exception) {}
                    }
                } catch (e: Exception) {
                    // Pass 2 couldn't even start (e.g. the source can't be
                    // reopened) — the same as a failed pass 2: keep pass 1.
                    printException(e)
                    try { File(tempDest).delete() } catch (ignored: Exception) {}
                } finally {
                    // A no-op when start() already released it.
                    releasePass2Extractor()
                    try { pass2Fis?.close() } catch (ignored: Exception) {}
                }
            }
        }

        // Faststart: once, on the final output (after any second pass), and
        // before VideoCompressor hands it to shared storage. MediaMuxer writes
        // moov last unless it fits the small space it reserves up front, so it
        // is moved in front of the media here. Best effort: when it can't be
        // done the output stays as written and the compression still succeeds.
        // The size is re-read for the report.
        if (configuration.faststart && result.success) {
            val output = File(result.path ?: destination)
            val outcome = Mp4Faststart.moveMoovToFront(output)
            if (configuration.debugLogging) {
                Log.d(DEBUG_TAG, "faststart #$index $outcome")
            }
            result = result.copy(size = output.length())
        }

        if (configuration.debugLogging) {
            Log.d(
                DEBUG_TAG,
                if (result.success) {
                    "done #$index out=${redact(result.path)} size=${result.size} " +
                        "durationMs=${result.duration} passes=$passesUsed " +
                        "codec=${result.videoFormat}"
                } else if (result.cancelled) {
                    "cancelled #$index"
                } else {
                    "failed #$index type=${result.errorType} msg=${result.failureMessage}"
                },
            )
        }

        return@withContext result.copy(passesUsed = passesUsed)

        } finally {
            // Release the native objects (the extractor is a no-op when start()
            // already released it) and close the file descriptors that were
            // kept open for lazy reads during extraction/compression.
            releaseRetriever()
            releaseExtractor()
            try { fisRetriever?.close() } catch (ignored: Exception) {}
            try { fisExtractor?.close() } catch (ignored: Exception) {}
            // Delete the re-encoded-audio spill file (shared across two passes).
            try { audioSpillFile?.delete() } catch (ignored: Exception) {}
        }
    }

    /**
     * One encode pass from [extractor] into [destination]. [releaseExtractor]
     * releases the extractor once it is drained, before the muxer stops; on
     * the paths that return earlier the caller's own `finally` releases it
     * through the same guard.
     */
    @Suppress("DEPRECATION")
    private fun start(
        id: Int,
        newWidth: Int,
        newHeight: Int,
        destination: String,
        newBitrate: Int,
        disableAudio: Boolean,
        extractor: MediaExtractor,
        releaseExtractor: ReleaseOnce,
        compressionProgressListener: CompressionProgressListener,
        duration: Long,
        rotation: Int,
        outputMime: String,
        targetSizeMet: Boolean,
        videoFps: Int?,
        frameRate: Int,
        audioTranscode: AudioTranscodeResult?,
        trimStartUs: Long,
        trimEndUs: Long,
        brightness: Float,
        contrast: Float,
        saturation: Float,
    ): Result {

        if (newWidth != 0 && newHeight != 0) {

            val cacheFile = File(destination)

            // Tracks the largest frame presentation time seen while transcoding.
            // This is the ground-truth duration and is used in place of the
            // (possibly estimated) input duration when reporting back to Dart.
            var maxPresentationTimeUs = 0L

            // Progress observability. encodeStartMs anchors elapsed
            // time (and the ETA projection); outputBytes accumulates encoded
            // video sample bytes written to the muxer (audio is muxed on its own
            // path, so this is the live video-output size, an indicator).
            val encodeStartMs = System.currentTimeMillis()
            var outputBytes = 0L

            // Held outside the try so the outer finally can always release the
            // native muxer, including on the early-return error paths below.
            var mediaMuxerRef: MediaMuxer? = null

            try {
                // MediaCodec accesses encoder and decoder components and processes the new video
                //input to generate a compressed/smaller size video
                val bufferInfo = MediaCodec.BufferInfo()

                // Platform MP4 muxer — natively handles AVC and HEVC, so no
                // codec-specific container code (or a third-party mp4 parser) is
                // needed. MediaMuxer requires every track to be added before
                // start(), so it is started lazily once the encoder publishes its
                // real output format (which carries the codec-specific data).
                val mediaMuxer = MediaMuxer(
                    cacheFile.absolutePath,
                    MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4,
                )
                mediaMuxerRef = mediaMuxer
                if (rotation != 0) mediaMuxer.setOrientationHint(rotation)
                var muxerStarted = false

                // Start with video track
                val videoIndex = findTrack(extractor, isVideo = true)
                if (videoIndex < 0) {
                    return Result(
                        id,
                        success = false,
                        failureMessage = NO_VIDEO_TRACK,
                        errorType = CompressionErrorType.UNSUPPORTED,
                    )
                }

                extractor.selectTrack(videoIndex)
                // Trim (9a): start decoding at the sync sample at/before the trim
                // start; frames before trimStartUs are decoded but not rendered.
                extractor.seekTo(trimStartUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
                val inputFormat = extractor.getTrackFormat(videoIndex)

                // Frame-rate downsampling (8b): drop frames toward videoFps, but
                // only when it is below the source rate (never duplicate frames).
                // frameIntervalUs == 0 disables dropping; nextEmitUs tracks the
                // timestamp of the next frame to keep.
                val sourceFps = frameRateOf(inputFormat)
                val frameIntervalUs =
                    if (videoFps != null && videoFps > 0 && (sourceFps <= 0 || videoFps < sourceFps))
                        1_000_000L / videoFps else 0L
                var nextEmitUs = 0L

                // Audio is copied through untouched. Resolve it up front because
                // every track must be added to MediaMuxer before start().
                val audioExtractorIndex = findTrack(extractor, isVideo = false)
                val audioFormat: MediaFormat? =
                    if (!disableAudio && audioExtractorIndex >= 0)
                        extractor.getTrackFormat(audioExtractorIndex)
                    else null
                var audioMuxerTrackIndex = -1

                val outputFormat: MediaFormat =
                    MediaFormat.createVideoFormat(outputMime, newWidth, newHeight)
                //set output format
                // frameRate is the reduced rate when downsampling, so the
                // output format and its level describe what is encoded.
                setOutputFileParameters(
                    inputFormat,
                    outputFormat,
                    newBitrate,
                    frameRate,
                )

                var decoder: MediaCodec? = null
                var encoder: MediaCodec? = null
                var inputSurface: InputSurface? = null
                var outputSurface: OutputSurface? = null

                try {
                    encoder = prepareEncoder(outputFormat)

                    var inputDone = false
                    var outputDone = false
                    // Trim (9a): set once we signal EOS early at trimEndUs, so the
                    // decoder's own end-of-stream below never signals it twice.
                    var trimEosSignaled = false

                    var videoTrackIndex = -5

                    inputSurface = InputSurface(encoder.createInputSurface())
                    inputSurface.makeCurrent()
                    //Move to executing state
                    encoder.start()

                    outputSurface = OutputSurface(brightness, contrast, saturation)

                    decoder = prepareDecoder(inputFormat, outputSurface)

                    //Move to executing state
                    decoder.start()

                    val watchdog = StallWatchdog(STALL_TIMEOUT_MS)
                    while (!outputDone) {
                        if (!inputDone) {

                            val index = extractor.sampleTrackIndex

                            if (index == videoIndex) {
                                val inputBufferIndex =
                                    decoder.dequeueInputBuffer(MEDIACODEC_TIMEOUT_DEFAULT)
                                if (inputBufferIndex >= 0) {
                                    val inputBuffer = decoder.getInputBuffer(inputBufferIndex)
                                    val chunkSize = extractor.readSampleData(inputBuffer!!, 0)
                                    when {
                                        chunkSize < 0 -> {

                                            decoder.queueInputBuffer(
                                                inputBufferIndex,
                                                0,
                                                0,
                                                0L,
                                                MediaCodec.BUFFER_FLAG_END_OF_STREAM
                                            )
                                            inputDone = true
                                        }

                                        else -> {

                                            decoder.queueInputBuffer(
                                                inputBufferIndex,
                                                0,
                                                chunkSize,
                                                extractor.sampleTime,
                                                0
                                            )
                                            extractor.advance()

                                        }
                                    }
                                }

                            } else if (index == -1) { //end of file
                                val inputBufferIndex =
                                    decoder.dequeueInputBuffer(MEDIACODEC_TIMEOUT_DEFAULT)
                                if (inputBufferIndex >= 0) {
                                    decoder.queueInputBuffer(
                                        inputBufferIndex,
                                        0,
                                        0,
                                        0L,
                                        MediaCodec.BUFFER_FLAG_END_OF_STREAM
                                    )
                                    inputDone = true
                                }
                            }
                        }

                        var decoderOutputAvailable = true
                        var encoderOutputAvailable = true

                        loop@ while (decoderOutputAvailable || encoderOutputAvailable) {

                            if (!isRunning) {
                                // Signal cancellation through the result; the caller
                                // turns this into a single onCancelled callback. We must
                                // NOT also fire a terminal callback here, otherwise the
                                // video reports twice (onCancelled + onFailure).
                                return Result(
                                    id,
                                    success = false,
                                    failureMessage = "The compression has stopped!",
                                    cancelled = true
                                )
                            }
                            watchdog.check("video transcode")

                            //Encoder
                            val encoderStatus =
                                encoder.dequeueOutputBuffer(bufferInfo, MEDIACODEC_TIMEOUT_DEFAULT)

                            when {
                                encoderStatus == MediaCodec.INFO_TRY_AGAIN_LATER -> encoderOutputAvailable =
                                    false

                                encoderStatus == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                    watchdog.progressed()
                                    // Add every track and start the muxer exactly
                                    // once, when the encoder publishes its real
                                    // output format (which carries the csd needed
                                    // to write a correct avcC/hvcC).
                                    if (!muxerStarted) {
                                        videoTrackIndex =
                                            mediaMuxer.addTrack(encoder.outputFormat)
                                        // Re-encoded audio (8c) supplies its own
                                        // output format; otherwise use the source
                                        // format for the passthrough copy.
                                        val audioMuxFormat =
                                            audioTranscode?.format ?: audioFormat
                                        if (audioMuxFormat != null) {
                                            audioMuxerTrackIndex =
                                                mediaMuxer.addTrack(audioMuxFormat)
                                        }
                                        mediaMuxer.start()
                                        muxerStarted = true
                                    }
                                }

                                encoderStatus == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED -> {
                                    // ignore this status
                                }

                                encoderStatus < 0 -> throw RuntimeException("unexpected result from encoder.dequeueOutputBuffer: $encoderStatus")
                                else -> {
                                    watchdog.progressed()
                                    val encodedData = encoder.getOutputBuffer(encoderStatus)
                                        ?: throw RuntimeException("encoderOutputBuffer $encoderStatus was null")

                                    if (muxerStarted && bufferInfo.size > 0 &&
                                        (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0
                                    ) {
                                        encodedData.position(bufferInfo.offset)
                                        encodedData.limit(bufferInfo.offset + bufferInfo.size)
                                        mediaMuxer.writeSampleData(
                                            videoTrackIndex, encodedData, bufferInfo
                                        )
                                        outputBytes += bufferInfo.size.toLong()
                                    }

                                    outputDone =
                                        bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0
                                    encoder.releaseOutputBuffer(encoderStatus, false)
                                }
                            }
                            if (encoderStatus != MediaCodec.INFO_TRY_AGAIN_LATER) continue@loop

                            //Decoder
                            val decoderStatus =
                                decoder.dequeueOutputBuffer(bufferInfo, MEDIACODEC_TIMEOUT_DEFAULT)
                            when {
                                decoderStatus == MediaCodec.INFO_TRY_AGAIN_LATER -> decoderOutputAvailable =
                                    false

                                decoderStatus == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED -> {
                                    // ignore this status
                                }

                                decoderStatus == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                    // ignore this status
                                }

                                decoderStatus < 0 -> throw RuntimeException("unexpected result from decoder.dequeueOutputBuffer: $decoderStatus")
                                else -> {
                                    watchdog.progressed()
                                    val pts = bufferInfo.presentationTimeUs
                                    when {
                                        // Trim (9a): past the kept range — stop here.
                                        // Drop the frame and signal end-of-stream so
                                        // the encoder drains; the output ends at
                                        // trimEndUs.
                                        trimEndUs != Long.MAX_VALUE && pts >= trimEndUs -> {
                                            decoder.releaseOutputBuffer(decoderStatus, false)
                                            decoderOutputAvailable = false
                                            inputDone = true
                                            if (!trimEosSignaled) {
                                                encoder.signalEndOfInputStream()
                                                trimEosSignaled = true
                                            }
                                        }

                                        // Trim (9a): before the kept range — decode
                                        // without rendering (don't advance the fps
                                        // emit clock) so it never reaches the encoder.
                                        pts < trimStartUs ->
                                            decoder.releaseOutputBuffer(decoderStatus, false)

                                        else -> {
                                            // Rebase the output timeline to start at 0.
                                            val rebasedUs = pts - trimStartUs
                                            // Frame-rate downsampling (8b): keep this
                                            // frame only once its (rebased) timestamp
                                            // reaches the next emit point; otherwise
                                            // drop it (decode without rendering).
                                            val keep = frameIntervalUs <= 0L ||
                                                rebasedUs >= nextEmitUs
                                            val doRender = bufferInfo.size != 0 && keep
                                            if (doRender && frameIntervalUs > 0L) {
                                                nextEmitUs += frameIntervalUs
                                            }

                                            decoder.releaseOutputBuffer(decoderStatus, doRender)
                                            if (doRender) {
                                                var errorWait = false
                                                try {
                                                    outputSurface.awaitNewImage()
                                                } catch (e: Exception) {
                                                    errorWait = true
                                                    Log.e(
                                                        "Compressor",
                                                        "Compression failed at swapping buffer: ${describeFailure(e)}"
                                                    )
                                                }

                                                if (!errorWait) {
                                                    outputSurface.drawImage()

                                                    inputSurface.setPresentationTime(rebasedUs * 1000)

                                                    if (rebasedUs > maxPresentationTimeUs) {
                                                        maxPresentationTimeUs = rebasedUs
                                                    }

                                                    val progress = (rebasedUs.toFloat() / duration.toFloat() * 100).coerceAtMost(99f)
                                                    val elapsedMs =
                                                        System.currentTimeMillis() - encodeStartMs
                                                    val frac = progress / 100f
                                                    // ETA only once there is enough signal; -1 = "not yet".
                                                    val etaMs = if (frac > 0.01f) {
                                                        (elapsedMs / frac - elapsedMs).toLong()
                                                    } else {
                                                        -1L
                                                    }
                                                    compressionProgressListener.onProgressChanged(
                                                        id,
                                                        ProgressInfo(
                                                            progress,
                                                            outputBytes,
                                                            etaMs,
                                                            elapsedMs,
                                                        )
                                                    )

                                                    inputSurface.swapBuffers()
                                                }
                                            }
                                        }
                                    }
                                    if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                        decoderOutputAvailable = false
                                        if (!trimEosSignaled) {
                                            encoder.signalEndOfInputStream()
                                            trimEosSignaled = true
                                        }
                                    }
                                }
                            }
                        }
                    }

                } catch (exception: Exception) {
                    printException(exception)
                    return Result(id, success = false, failureMessage = describeFailure(exception))
                } finally {
                    // Guarded: a throw here would skip the codec and surface
                    // releases below.
                    try { extractor.unselectTrack(videoIndex) } catch (ignored: Exception) {}

                    try { decoder?.stop() } catch (ignored: Exception) {}
                    try { decoder?.release() } catch (ignored: Exception) {}

                    try { encoder?.stop() } catch (ignored: Exception) {}
                    try { encoder?.release() } catch (ignored: Exception) {}

                    try { inputSurface?.release() } catch (ignored: Exception) {}
                    try { outputSurface?.release() } catch (ignored: Exception) {}
                }

                if (muxerStarted && audioMuxerTrackIndex >= 0) {
                    if (audioTranscode != null) {
                        // Stream the pre-encoded AAC samples from the spill file.
                        writeBufferedAudio(
                            mediaMuxer,
                            audioMuxerTrackIndex,
                            audioTranscode.bufferFile,
                            bufferInfo,
                        )
                    } else if (audioFormat != null) {
                        copyAudioSamples(
                            mediaMuxer,
                            audioMuxerTrackIndex,
                            audioExtractorIndex,
                            extractor,
                            bufferInfo,
                            trimStartUs,
                            trimEndUs,
                        )
                    }
                }

                releaseExtractor()
                if (muxerStarted) {
                    try { mediaMuxer.stop() } catch (e: Exception) { printException(e) }
                } else {
                    // The encoder never published an output format, so no track
                    // was written — report failure instead of a 0-byte "success".
                    return Result(
                        id,
                        success = false,
                        failureMessage = "Compression produced no output (the source may be empty or unsupported).",
                        errorType = CompressionErrorType.UNSUPPORTED,
                    )
                }

            } catch (exception: Exception) {
                printException(exception)
                return Result(
                    id,
                    success = false,
                    failureMessage = describeFailure(exception)
                )
            } finally {
                // Always release the native muxer — including the early-return
                // error paths above. release() is safe whether or not start()/
                // stop() ran.
                try { mediaMuxerRef?.release() } catch (ignored: Exception) {}
            }

            // Prefer the exact duration measured during transcoding; fall back to
            // the (possibly estimated) input duration only if no frames were timed.
            val reportedDurationUs =
                if (maxPresentationTimeUs > 0L) maxPresentationTimeUs else duration
            return Result(
                id,
                success = true,
                failureMessage = null,
                size = cacheFile.length(),
                path = cacheFile.path,
                duration = reportedDurationUs.toDouble() / 1000000.0,
                videoFormat = if (outputMime == HEVC_MIME) "h265" else "h264",
                targetSizeMet = targetSizeMet,
            )
        }

        return Result(
            id,
            success = false,
            failureMessage = "Something went wrong, please try again"
        )
    }

    /**
     * The captured AAC output format plus a temp file holding every re-encoded
     * access unit as length-prefixed records (pts: Long, flags: Int, size: Int,
     * then the bytes). Samples are spilled to disk instead of held in RAM, so
     * memory stays flat regardless of audio duration; [bufferFile] is deleted
     * once compression finishes (compressVideo's finally).
     */
    private class AudioTranscodeResult(
        val format: MediaFormat,
        val bufferFile: File,
    )

    /**
     * Decodes the source audio to PCM and re-encodes it to AAC at
     * [targetBitrate], keeping the source sample rate (no resampler). Buffers the
     * encoded samples and captures the encoder's real output format so the caller
     * can add a correctly-described muxer track before MediaMuxer.start(). Uses
     * its own MediaExtractor so it does not disturb the video extractor. Returns
     * null when there is no audio track or transcoding fails (the caller then
     * falls back to the verbatim passthrough copy).
     *
     * The encoded audio is written to a temp file rather than held in RAM, so
     * memory stays flat regardless of audio duration (MediaMuxer needs the audio
     * track format before start(), so the samples can't go straight to the muxer).
     */
    private fun transcodeAudioToBuffer(
        context: Context,
        srcUri: Uri,
        file: File,
        targetBitrate: Int,
        trimStartUs: Long,
        trimEndUs: Long,
    ): AudioTranscodeResult? {
        val extractor = MediaExtractor()
        var fis: FileInputStream? = null
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var bufferFile: File? = null
        var bufferOut: DataOutputStream? = null
        var success = false
        try {
            try {
                fis = FileInputStream(file)
                extractor.setDataSource(fis.fd)
            } catch (e: Exception) {
                try { fis?.close() } catch (ignored: Exception) {}
                fis = null
                extractor.setDataSource(context, srcUri, null)
            }

            val audioIndex = findTrack(extractor, isVideo = false)
            if (audioIndex < 0) return null
            extractor.selectTrack(audioIndex)
            extractor.seekTo(trimStartUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val inputFormat = extractor.getTrackFormat(audioIndex)
            val mime = inputFormat.getString(MediaFormat.KEY_MIME) ?: return null
            val sampleRate =
                if (inputFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE))
                    inputFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE) else 44100
            val channelCount =
                if (inputFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT))
                    inputFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT) else 2

            decoder = MediaCodec.createDecoderByType(mime)
            decoder.configure(inputFormat, null, null, 0)
            decoder.start()

            val outFormat = MediaFormat.createAudioFormat(
                MediaFormat.MIMETYPE_AUDIO_AAC, sampleRate, channelCount,
            )
            outFormat.setInteger(
                MediaFormat.KEY_AAC_PROFILE,
                MediaCodecInfo.CodecProfileLevel.AACObjectLC,
            )
            outFormat.setInteger(MediaFormat.KEY_BIT_RATE, targetBitrate)
            outFormat.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 64 * 1024)
            encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
            encoder.configure(outFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoder.start()

            bufferFile = File.createTempFile("lc_audio_", ".tmp", context.cacheDir)
            bufferOut = DataOutputStream(BufferedOutputStream(FileOutputStream(bufferFile)))
            var encoderFormat: MediaFormat? = null
            val info = MediaCodec.BufferInfo()
            val timeoutUs = 10000L

            var extractorDone = false
            var decoderDone = false
            var encoderDone = false

            // A decoded PCM buffer is held here until the encoder can accept it,
            // so we never dequeue a decoder buffer we cannot immediately feed.
            var pendingIndex = -1
            var pendingOffset = 0
            var pendingSize = 0
            var pendingPts = 0L
            var pendingEos = false

            val watchdog = StallWatchdog(STALL_TIMEOUT_MS)
            while (!encoderDone) {
                watchdog.check("audio transcode")
                // 1) Feed the extractor into the decoder.
                if (!extractorDone) {
                    val inIndex = decoder.dequeueInputBuffer(timeoutUs)
                    if (inIndex >= 0) {
                        // Trim (9a): skip audio before the trim start.
                        while (extractor.sampleTrackIndex == audioIndex &&
                            extractor.sampleTime in 0L until trimStartUs
                        ) {
                            extractor.advance()
                        }
                        val sampleTime = extractor.sampleTime
                        val buf = decoder.getInputBuffer(inIndex)!!
                        val size = extractor.readSampleData(buf, 0)
                        if (size < 0 ||
                            (trimEndUs != Long.MAX_VALUE && sampleTime >= trimEndUs)
                        ) {
                            decoder.queueInputBuffer(
                                inIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            extractorDone = true
                        } else {
                            // Rebase onto the trimmed timeline.
                            decoder.queueInputBuffer(
                                inIndex, 0, size, sampleTime - trimStartUs, 0,
                            )
                            extractor.advance()
                        }
                    }
                }

                // 2) Pull a decoded PCM buffer (only when not already holding one).
                if (!decoderDone && pendingIndex < 0) {
                    val outIndex = decoder.dequeueOutputBuffer(info, timeoutUs)
                    if (outIndex >= 0) {
                        watchdog.progressed()
                        pendingIndex = outIndex
                        pendingOffset = info.offset
                        pendingSize = info.size
                        pendingPts = info.presentationTimeUs
                        pendingEos = (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                    }
                }

                // 3) Feed the held PCM into the encoder once it has an input slot.
                if (pendingIndex >= 0) {
                    val encIn = encoder.dequeueInputBuffer(timeoutUs)
                    if (encIn >= 0) {
                        val encBuf = encoder.getInputBuffer(encIn)!!
                        encBuf.clear()
                        if (pendingSize > 0) {
                            val pcm = decoder.getOutputBuffer(pendingIndex)!!
                            pcm.position(pendingOffset)
                            pcm.limit(pendingOffset + pendingSize)
                            encBuf.put(pcm)
                        }
                        encoder.queueInputBuffer(
                            encIn, 0, pendingSize, pendingPts,
                            if (pendingEos) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0,
                        )
                        decoder.releaseOutputBuffer(pendingIndex, false)
                        if (pendingEos) decoderDone = true
                        pendingIndex = -1
                    }
                }

                // 4) Drain the encoder, buffering samples + capturing the format.
                val encOut = encoder.dequeueOutputBuffer(info, timeoutUs)
                if (encOut == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    watchdog.progressed()
                    encoderFormat = encoder.outputFormat
                } else if (encOut >= 0) {
                    watchdog.progressed()
                    val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                    if (info.size > 0 && !isConfig) {
                        val out = encoder.getOutputBuffer(encOut)!!
                        out.position(info.offset)
                        out.limit(info.offset + info.size)
                        val data = ByteArray(info.size)
                        out.get(data)
                        // Spill each access unit to disk (length-prefixed)
                        // instead of accumulating in RAM, so the buffer no longer
                        // scales with audio duration.
                        bufferOut!!.writeLong(info.presentationTimeUs)
                        bufferOut!!.writeInt(info.flags)
                        bufferOut!!.writeInt(data.size)
                        bufferOut!!.write(data)
                    }
                    encoder.releaseOutputBuffer(encOut, false)
                    if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                        encoderDone = true
                    }
                }
            }

            try { bufferOut?.flush() } catch (ignored: Exception) {}
            val transcodeResult =
                encoderFormat?.let { AudioTranscodeResult(it, bufferFile!!) }
            success = transcodeResult != null
            return transcodeResult
        } catch (e: Exception) {
            printException(e)
            return null
        } finally {
            try { decoder?.stop() } catch (ignored: Exception) {}
            try { decoder?.release() } catch (ignored: Exception) {}
            try { encoder?.stop() } catch (ignored: Exception) {}
            try { encoder?.release() } catch (ignored: Exception) {}
            try { extractor.release() } catch (ignored: Exception) {}
            try { fis?.close() } catch (ignored: Exception) {}
            try { bufferOut?.close() } catch (ignored: Exception) {}
            // Drop the spill file unless it was handed off in the result.
            if (!success) try { bufferFile?.delete() } catch (ignored: Exception) {}
        }
    }

    /** Streams the AAC access units that [transcodeAudioToBuffer] spilled to
     *  [bufferFile] into the already-added muxer audio [trackIndex], one record
     *  at a time (so memory stays flat regardless of audio length). */
    private fun writeBufferedAudio(
        mediaMuxer: MediaMuxer,
        trackIndex: Int,
        bufferFile: File,
        bufferInfo: MediaCodec.BufferInfo,
    ) {
        DataInputStream(BufferedInputStream(FileInputStream(bufferFile))).use { input ->
            while (true) {
                val presentationTimeUs: Long
                try {
                    presentationTimeUs = input.readLong()
                } catch (e: EOFException) {
                    break // clean end of the spill file
                }
                val flags = input.readInt()
                val size = input.readInt()
                val data = ByteArray(size)
                input.readFully(data)
                bufferInfo.offset = 0
                bufferInfo.size = size
                bufferInfo.presentationTimeUs = presentationTimeUs
                bufferInfo.flags = flags
                mediaMuxer.writeSampleData(trackIndex, ByteBuffer.wrap(data), bufferInfo)
            }
        }
    }

    /**
     * Copies the source audio track verbatim into [mediaMuxer]. The track is
     * already added (MediaMuxer requires that before start()); here we just pump
     * the encoded audio samples through, unchanged.
     */
    private fun copyAudioSamples(
        mediaMuxer: MediaMuxer,
        muxerTrackIndex: Int,
        audioExtractorIndex: Int,
        extractor: MediaExtractor,
        bufferInfo: MediaCodec.BufferInfo,
        trimStartUs: Long,
        trimEndUs: Long,
    ) {
        extractor.selectTrack(audioExtractorIndex)
        val audioFormat = extractor.getTrackFormat(audioExtractorIndex)
        var maxBufferSize =
            if (audioFormat.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE))
                audioFormat.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
            else 0
        if (maxBufferSize <= 0) maxBufferSize = 64 * 1024

        var buffer: ByteBuffer = ByteBuffer.allocateDirect(maxBufferSize)
        if (Build.VERSION.SDK_INT >= 28) {
            val size = extractor.sampleSize
            if (size > maxBufferSize) {
                maxBufferSize = (size + 1024).toInt()
                buffer = ByteBuffer.allocateDirect(maxBufferSize)
            }
        }

        extractor.seekTo(trimStartUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
        var inputDone = false
        while (!inputDone) {
            when (extractor.sampleTrackIndex) {
                audioExtractorIndex -> {
                    val sampleTime = extractor.sampleTime
                    when {
                        // Trim (9a): past the kept range — stop.
                        trimEndUs != Long.MAX_VALUE && sampleTime >= trimEndUs ->
                            inputDone = true
                        // Trim (9a): before the kept range — skip without writing.
                        sampleTime in 0L until trimStartUs -> extractor.advance()
                        else -> {
                            val chunkSize = extractor.readSampleData(buffer, 0)
                            if (chunkSize >= 0) {
                                bufferInfo.offset = 0
                                bufferInfo.size = chunkSize
                                // Rebase onto the trimmed timeline.
                                bufferInfo.presentationTimeUs = sampleTime - trimStartUs
                                bufferInfo.flags =
                                    if ((extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0)
                                        MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                                buffer.position(0)
                                buffer.limit(chunkSize)
                                mediaMuxer.writeSampleData(muxerTrackIndex, buffer, bufferInfo)
                                extractor.advance()
                            } else {
                                inputDone = true
                            }
                        }
                    }
                }
                -1 -> inputDone = true
                else -> extractor.advance()
            }
        }
        extractor.unselectTrack(audioExtractorIndex)
    }

    /**
     * Rough source-bitrate estimate (bps) based on the source resolution, used
     * only when neither the file metadata nor a duration-based computation could
     * provide a real bitrate. Picks a sane H.264 ballpark so that the
     * quality-based fraction in [CompressorUtils.getBitrate] yields a reasonable
     * output instead of the absurdly small result MIN_BITRATE would produce.
     */
    /**
     * Source audio-track bitrate (bps) for the target-size solver's audio
     * reserve, or a 128 kbps AAC fallback when the track does not report one.
     */
    private fun findAudioBitrate(extractor: MediaExtractor): Int {
        val audioIndex = findTrack(extractor, isVideo = false)
        if (audioIndex >= 0) {
            val format = extractor.getTrackFormat(audioIndex)
            if (format.containsKey(MediaFormat.KEY_BIT_RATE)) {
                val br = format.getInteger(MediaFormat.KEY_BIT_RATE)
                if (br > 0) return br
            }
        }
        return 128_000
    }

    private fun estimateBitrateFromResolution(width: Double, height: Double): Int {
        val pixels = width * height
        return when {
            pixels >= 1920 * 1080 -> 12_000_000 // 1080p+
            pixels >= 1280 * 720 -> 6_000_000   // 720p
            pixels >= 854 * 480 -> 3_000_000    // 480p
            else -> MIN_BITRATE
        }
    }

    private fun prepareEncoder(outputFormat: MediaFormat): MediaCodec {
        var encoder: MediaCodec? = null
        var lastException: Exception? = null
        // The encoder must match the codec chosen for the output format (AVC/HEVC).
        val mime = outputFormat.getString(MediaFormat.KEY_MIME) ?: MIME_TYPE

        // Attempt 1: Default configuration (Hardware, Profile, CBR mode)
        try {
            encoder = MediaCodec.createEncoderByType(mime)
            encoder.configure(outputFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            return encoder
        } catch (e: Exception) {
            lastException = e
            Log.w("Compressor", "Failed to configure hardware encoder with default format: ${e.message}")
            try { encoder?.release() } catch (ignored: Exception) {}
        }

        // Attempt 2: Fallback to VBR (Variable Bitrate Mode) with profile
        val formatVBR = cloneFormat(outputFormat)
        formatVBR.setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
        try {
            encoder = MediaCodec.createEncoderByType(mime)
            encoder.configure(formatVBR, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            return encoder
        } catch (e: Exception) {
            lastException = e
            Log.w("Compressor", "Failed to configure hardware encoder with VBR mode: ${e.message}")
            try { encoder?.release() } catch (ignored: Exception) {}
        }

        // Attempt 3: Remove profile level (Baseline/Default fallback, VBR mode)
        val formatNoProfile = cloneFormat(formatVBR, listOf(MediaFormat.KEY_PROFILE, MediaFormat.KEY_LEVEL))
        try {
            encoder = MediaCodec.createEncoderByType(mime)
            encoder.configure(formatNoProfile, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            return encoder
        } catch (e: Exception) {
            lastException = e
            Log.w("Compressor", "Failed to configure hardware encoder without profile: ${e.message}")
            try { encoder?.release() } catch (ignored: Exception) {}
        }

        // Attempt 4: Fallback to Software Encoders (codec-specific names).
        val softwareEncoderNames = if (mime == HEVC_MIME) {
            listOf("c2.android.hevc.encoder", "OMX.google.hevc.encoder")
        } else {
            listOf("c2.android.avc.encoder", "OMX.google.h264.encoder")
        }
        for (name in softwareEncoderNames) {
            try {
                encoder = MediaCodec.createByCodecName(name)
                encoder.configure(formatNoProfile, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                Log.i("Compressor", "Successfully configured software encoder fallback: $name")
                return encoder
            } catch (e: Exception) {
                lastException = e
                Log.w("Compressor", "Failed to configure software encoder $name: ${e.message}")
                try { encoder?.release() } catch (ignored: Exception) {}
            }
        }

        throw lastException ?: RuntimeException("Failed to prepare and configure encoder")
    }

    private fun cloneFormat(format: MediaFormat, excludeKeys: List<String> = emptyList()): MediaFormat {
        val width = format.getInteger(MediaFormat.KEY_WIDTH)
        val height = format.getInteger(MediaFormat.KEY_HEIGHT)
        val mime = format.getString(MediaFormat.KEY_MIME)!!
        val newFormat = MediaFormat.createVideoFormat(mime, width, height)

        val keys = listOf(
            MediaFormat.KEY_BIT_RATE,
            MediaFormat.KEY_FRAME_RATE,
            MediaFormat.KEY_I_FRAME_INTERVAL,
            MediaFormat.KEY_COLOR_FORMAT,
            MediaFormat.KEY_COLOR_STANDARD,
            MediaFormat.KEY_COLOR_TRANSFER,
            MediaFormat.KEY_COLOR_RANGE,
            MediaFormat.KEY_BITRATE_MODE,
            MediaFormat.KEY_PROFILE,
            MediaFormat.KEY_LEVEL
        )
        for (key in keys) {
            if (!excludeKeys.contains(key) && format.containsKey(key)) {
                try {
                    newFormat.setInteger(key, format.getInteger(key))
                } catch (ignored: Exception) {}
            }
        }
        return newFormat
    }

    private fun prepareDecoder(
        inputFormat: MediaFormat,
        outputSurface: OutputSurface,
    ): MediaCodec {
        // This seems to cause an issue with certain phones
        // val decoderName =
        //    MediaCodecList(REGULAR_CODECS).findDecoderForFormat(inputFormat)
        // val decoder = MediaCodec.createByCodecName(decoderName)
        // Log.i("decoderName", decoder.name)

        // val decoder = if (hasQTI) {
        // MediaCodec.createByCodecName("c2.android.avc.decoder")
        //} else {

        // The encoder input is 8-bit, so ask the decoder to tone-map an HDR
        // source to SDR (API 33+, honoured where the decoder supports it).
        val toneMap = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            isHdr(inputFormat)
        if (toneMap) {
            inputFormat.setInteger(
                MediaFormat.KEY_COLOR_TRANSFER_REQUEST,
                MediaFormat.COLOR_TRANSFER_SDR_VIDEO,
            )
        }
        remapDolbyVisionForDecoding(inputFormat)

        val decoder = MediaCodec.createDecoderByType(inputFormat.getString(MediaFormat.KEY_MIME)!!)
        //}

        try {
            try {
                decoder.configure(inputFormat, outputSurface.getSurface(), null, 0)
            } catch (e: Exception) {
                if (!toneMap || Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) throw e
                // A decoder that rejects the tone-mapping request: decode as-is.
                decoder.reset()
                inputFormat.removeKey(MediaFormat.KEY_COLOR_TRANSFER_REQUEST)
                decoder.configure(inputFormat, outputSurface.getSurface(), null, 0)
            }
        } catch (e: Exception) {
            // Never returned, so start()'s finally can't release it — and a
            // codec left to the GC keeps holding one of the device's few
            // hardware codec instances meanwhile.
            try { decoder.release() } catch (ignored: Exception) {}
            throw e
        }

        return decoder
    }
}
