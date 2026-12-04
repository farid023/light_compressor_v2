package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import org.junit.Assert.assertEquals
import org.junit.Test

class SizeAndRateTest {

    private val anySize: (Int, Int) -> Boolean = { _, _ -> true }
    private val align2: (Double, Double) -> Pair<Int, Int> =
        { w, h -> alignOutputSize(w, h, 2, 2, anySize) }
    private val align16: (Double, Double) -> Pair<Int, Int> =
        { w, h -> alignOutputSize(w, h, 16, 16, anySize) }

    /** An encoder limited by pixels per second, like a blocks-per-second limit. */
    private fun pixelRateLimit(width: Int, height: Int, fps: Int): (Int, Int, Int) -> Boolean =
        { w, h, rate -> w.toLong() * h * rate <= width.toLong() * height * fps }

    @Test
    fun keepsTheSourceRateWithoutARequest() {
        assertEquals(60, encodedFrameRate(60, null))
    }

    @Test
    fun usesTheRequestedRateWhenItLowersTheSourceRate() {
        assertEquals(30, encodedFrameRate(60, 30))
    }

    @Test
    fun neverRaisesTheSourceRate() {
        assertEquals(30, encodedFrameRate(30, 60))
        assertEquals(30, encodedFrameRate(30, 30))
    }

    @Test
    fun ignoresANonPositiveRequest() {
        assertEquals(60, encodedFrameRate(60, 0))
        assertEquals(60, encodedFrameRate(60, -5))
    }

    @Test
    fun fallsBackTo30WhenTheSourceRateIsUnknown() {
        assertEquals(30, encodedFrameRate(0, null))
        assertEquals(24, encodedFrameRate(0, 24))
    }

    @Test
    fun keepsTheSizeWhenTheEncoderRunsItAtThatRate() {
        val fit = fitOutputSize(3840.0, 2160.0, 30, align2, pixelRateLimit(3840, 2160, 30))
        assertEquals(Pair(3840, 2160), fit)
    }

    @Test
    fun stepsDownA4k60SourceOnA4k30Encoder() {
        // 4K30's pixel rate fits at 60 fps only below ~70.7% of 4K.
        val fit = fitOutputSize(3840.0, 2160.0, 60, align2, pixelRateLimit(3840, 2160, 30))
        assertEquals(Pair(2688, 1512), fit)
    }

    @Test
    fun stepsDownKeepingTheAspectRatio() {
        val (w, h) = fitOutputSize(1080.0, 1920.0, 240, align2, pixelRateLimit(1280, 720, 240))
        assertEquals(1080.0 / 1920.0, w.toDouble() / h, 0.005)
        assertEquals(true, w.toLong() * h <= 1280L * 720)
    }

    @Test
    fun reAlignsAStepDownToTheEncodersAlignment() {
        val fit = fitOutputSize(1920.0, 1080.0, 240, align16, pixelRateLimit(1280, 720, 240))
        assertEquals(Pair(1248, 704), fit)
    }

    @Test
    fun stepsDownToHalfButNoFurther() {
        val halfFits: (Int, Int, Int) -> Boolean = { w, _, _ -> w <= 960 }
        assertEquals(Pair(960, 540), fitOutputSize(1920.0, 1080.0, 60, align2, halfFits))

        val belowHalf: (Int, Int, Int) -> Boolean = { w, _, _ -> w <= 900 }
        assertEquals(Pair(1920, 1080), fitOutputSize(1920.0, 1080.0, 60, align2, belowHalf))
    }

    @Test
    fun keepsTheSizeWhenNoSizeTakesTheRate() {
        val capped120: (Int, Int, Int) -> Boolean = { _, _, fps -> fps <= 120 }
        assertEquals(Pair(1920, 1080), fitOutputSize(1920.0, 1080.0, 240, align2, capped120))
    }

    @Test
    fun asksTheEncoderAboutTheEncodedRate() {
        val asked = mutableListOf<Int>()
        fitOutputSize(1920.0, 1080.0, 48, align2) { _, _, fps -> asked.add(fps); true }
        assertEquals(listOf(48), asked)
    }

    @Test
    fun skipsTheRateCheckWithoutARate() {
        val never: (Int, Int, Int) -> Boolean = { _, _, _ -> false }
        assertEquals(Pair(1920, 1080), fitOutputSize(1920.0, 1080.0, 0, align2, never))
    }
}
