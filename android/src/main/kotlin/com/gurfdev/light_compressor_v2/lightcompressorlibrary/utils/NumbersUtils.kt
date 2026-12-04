package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import kotlin.math.roundToInt

fun uInt32ToLong(int32: Int): Long {
    return int32.toLong()
}

fun uInt32ToInt(uInt32: Long): Int {
    if (uInt32 > Int.MAX_VALUE || uInt32 < 0) {
        throw Exception("uInt32 value is too large")
    }
    return uInt32.toInt()
}

fun uInt64ToLong(uInt64: Long): Long {
    if (uInt64 < 0) throw Exception("uInt64 value is too large")
    return uInt64
}


fun uInt32ToInt(uInt32: Int): Int {
    if (uInt32 < 0) {
        throw Exception("uInt32 value is too large")
    }
    return uInt32
}

private fun roundEven(value: Int): Int = value + 1 and 1.inv()

fun roundDimension(value: Double): Int =
    roundEven(((value / 16).roundToInt() * 16))

/**
 * Rounds a target size to one the encoder takes, without distorting the
 * picture: each side goes to the nearest multiple of the encoder's own
 * alignment (at least 2, since 4:2:0 needs even sides). Only when the encoder
 * rejects that size does it fall back to multiples of 16, which every encoder
 * takes — at the cost of a slight stretch (1080 becomes 1088).
 */
fun alignOutputSize(
    width: Double,
    height: Double,
    widthAlignment: Int,
    heightAlignment: Int,
    isSupported: (Int, Int) -> Boolean,
): Pair<Int, Int> {
    val aligned = Pair(
        alignTo(width, widthAlignment.coerceAtLeast(2)),
        alignTo(height, heightAlignment.coerceAtLeast(2)),
    )
    if (isSupported(aligned.first, aligned.second)) return aligned
    return Pair(roundDimension(width), roundDimension(height))
}

private fun alignTo(value: Double, alignment: Int): Int =
    ((value / alignment).roundToInt() * alignment).coerceAtLeast(alignment)

/**
 * The frame rate the encoder runs at: [requestedFps] when it lowers the
 * source's [sourceFps] (frames are only ever dropped, never added), otherwise
 * the source's, or 30 when the source doesn't say.
 */
fun encodedFrameRate(sourceFps: Int, requestedFps: Int?): Int = when {
    requestedFps != null && requestedFps > 0 && (sourceFps <= 0 || requestedFps < sourceFps) ->
        requestedFps
    sourceFps > 0 -> sourceFps
    else -> 30
}

// A size the encoder can't run at the output's frame rate is stepped down by
// this many percent of the target at a time, to no less than MIN_SIZE_PERCENT.
private const val SIZE_STEP_PERCENT = 5
private const val MIN_SIZE_PERCENT = 50

/**
 * The output size for a [width] x [height] target that the encoder can encode
 * at [frameRate]. [align] rounds a size to one the encoder takes (see
 * [alignOutputSize]); [isSupported] says whether it runs a size at a rate
 * (`VideoCapabilities.areSizeAndRateSupported`).
 *
 * That is the aligned target when the encoder takes it at this rate (a 4K30
 * encoder and a 4K60 source, say, it doesn't). Otherwise the largest
 * step-down that it takes, down to half the target: one scale for both
 * sides, so the picture keeps its shape, then aligned again. When even half
 * doesn't fit, the aligned target, as before — the encoder may still cope.
 */
fun fitOutputSize(
    width: Double,
    height: Double,
    frameRate: Int,
    align: (Double, Double) -> Pair<Int, Int>,
    isSupported: (Int, Int, Int) -> Boolean,
): Pair<Int, Int> {
    val target = align(width, height)
    if (frameRate <= 0 || isSupported(target.first, target.second, frameRate)) return target
    var percent = 100 - SIZE_STEP_PERCENT
    while (percent >= MIN_SIZE_PERCENT) {
        val scale = percent / 100.0
        val candidate = align(width * scale, height * scale)
        if (isSupported(candidate.first, candidate.second, frameRate)) return candidate
        percent -= SIZE_STEP_PERCENT
    }
    return target
}
