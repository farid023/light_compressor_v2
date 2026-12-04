package com.gurfdev.light_compressor_v2.lightcompressorlibrary.video

import com.gurfdev.light_compressor_v2.lightcompressorlibrary.video.FramePicker.Decision
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class FramePickerTest {

    @Test
    fun syncModeTakesTheFirstFrame() {
        val picker = FramePicker(targetUs = 900_000, exact = false)
        assertEquals(Decision.TAKE, picker.onFrame(0))
        assertEquals(0L, picker.keptUs)
    }

    @Test
    fun exactModeTakesTheFrameAtTheTarget() {
        val picker = FramePicker(targetUs = 100_000, exact = true)
        assertEquals(Decision.KEEP, picker.onFrame(0))
        assertEquals(Decision.KEEP, picker.onFrame(33_333))
        assertEquals(Decision.KEEP, picker.onFrame(66_666))
        assertEquals(Decision.TAKE, picker.onFrame(100_000))
        assertEquals(100_000L, picker.keptUs)
    }

    @Test
    fun exactModeTakesTheKeyframeWhenItIsTheTarget() {
        val picker = FramePicker(targetUs = 0, exact = true)
        assertEquals(Decision.TAKE, picker.onFrame(0))
    }

    @Test
    fun exactModeTakesTheNextFrameWhenItIsNearer() {
        // 30 fps: the target sits 30 ms after 66.6 ms and 3 ms before 100 ms.
        val picker = FramePicker(targetUs = 97_000, exact = true)
        assertEquals(Decision.KEEP, picker.onFrame(0))
        assertEquals(Decision.KEEP, picker.onFrame(33_333))
        assertEquals(Decision.KEEP, picker.onFrame(66_666))
        assertEquals(Decision.TAKE, picker.onFrame(100_000))
        assertEquals(100_000L, picker.keptUs)
    }

    @Test
    fun exactModeKeepsThePreviousFrameWhenItIsNearer() {
        val picker = FramePicker(targetUs = 70_000, exact = true)
        assertEquals(Decision.KEEP, picker.onFrame(33_333))
        assertEquals(Decision.KEEP, picker.onFrame(66_666))
        assertEquals(Decision.TAKE_KEPT, picker.onFrame(100_000))
        assertEquals(66_666L, picker.keptUs)
    }

    @Test
    fun aTieGoesToTheEarlierFrame() {
        val picker = FramePicker(targetUs = 50_000, exact = true)
        assertEquals(Decision.KEEP, picker.onFrame(0))
        assertEquals(Decision.TAKE_KEPT, picker.onFrame(100_000))
        assertEquals(0L, picker.keptUs)
    }

    @Test
    fun aFirstFramePastTheTargetIsTaken() {
        // A seek can land after the target when the stream starts late.
        val picker = FramePicker(targetUs = 10_000, exact = true)
        assertEquals(Decision.TAKE, picker.onFrame(40_000))
    }

    @Test
    fun anEarlierFrameThanTheKeptOneIsSkipped() {
        val picker = FramePicker(targetUs = 100_000, exact = true)
        assertEquals(Decision.KEEP, picker.onFrame(66_666))
        assertEquals(Decision.SKIP, picker.onFrame(33_333))
        assertEquals(66_666L, picker.keptUs)
    }

    @Test
    fun aTargetPastTheLastFrameLeavesTheLastOneKept() {
        val picker = FramePicker(targetUs = 5_000_000, exact = true)
        assertNull(picker.keptUs)
        assertEquals(Decision.KEEP, picker.onFrame(1_900_000))
        assertEquals(Decision.KEEP, picker.onFrame(1_933_333))
        // The stream ends here; the caller uses the kept frame.
        assertEquals(1_933_333L, picker.keptUs)
    }
}
