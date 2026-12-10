package com.gurfdev.light_compressor_v2.lightcompressorlibrary.video

import com.gurfdev.light_compressor_v2.lightcompressorlibrary.config.WatermarkOptions
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WatermarkScheduleTest {

    @Test
    fun visibilityRespectsShowDurationGapAndInitialDelay() {
        val options = WatermarkOptions(
            imagePath = "/tmp/wm.png",
            positionMode = "fixed",
            showDurationMs = 2000L,
            intervalDurationMs = 10000L,
            initialDelayMs = 1000L,
        )
        val schedule = WatermarkSchedule(options, 1280, 720, 200, 50, editRotation = 0)

        // Before initialDelayMs -> hidden
        assertFalse(schedule.evaluate(500L).visible)

        // First appearance: 1000..3000 ms
        assertTrue(schedule.evaluate(1000L).visible)
        assertTrue(schedule.evaluate(2500L).visible)
        assertEquals(0L, schedule.evaluate(2500L).windowIndex)

        // Hidden gap: 3000..13000 ms
        assertFalse(schedule.evaluate(3000L).visible)
        assertFalse(schedule.evaluate(12999L).visible)

        // Second appearance: 13000..15000 ms
        val second = schedule.evaluate(13000L)
        assertTrue(second.visible)
        assertEquals(1L, second.windowIndex)
    }

    @Test
    fun fadeAppliesLinearRampWithinShowWindow() {
        val options = WatermarkOptions(
            imagePath = "/tmp/wm.png",
            opacity = 0.8f,
            showDurationMs = 2000L,
            intervalDurationMs = 5000L,
            fadeDurationMs = 500L,
        )
        val schedule = WatermarkSchedule(options, 1280, 720, 200, 50, editRotation = 0)

        assertEquals(0.4f, schedule.evaluate(250L).alpha, 0.01f)
        assertEquals(0.8f, schedule.evaluate(1000L).alpha, 0.01f)
        assertEquals(0.4f, schedule.evaluate(1750L).alpha, 0.01f)
    }

    @Test
    fun randomCornerNeverRepeatsSameCornerConsecutivelyAndIsDeterministic() {
        val options = WatermarkOptions(
            imagePath = "/tmp/wm.png",
            positionMode = "randomCorner",
            showDurationMs = 2000L,
            intervalDurationMs = 2000L,
            seed = 123456L,
        )
        val s1 = WatermarkSchedule(options, 1280, 720, 200, 50, editRotation = 0)
        val s2 = WatermarkSchedule(options, 1280, 720, 200, 50, editRotation = 0)

        var prevFirstVertexX = Float.NaN
        var prevFirstVertexY = Float.NaN
        for (w in 0 until 20) {
            val t = w * 4000L + 100L
            val e1 = s1.evaluate(t)
            val e2 = s2.evaluate(t)
            assertTrue(e1.visible)
            // Deterministic across two instances (e.g. pass 1 vs pass 2).
            assertEquals(e1.vertices[0], e2.vertices[0], 1e-5f)
            assertEquals(e1.vertices[1], e2.vertices[1], 1e-5f)
            if (w > 0) {
                assertTrue(
                    "Corner repeated at window $w",
                    e1.vertices[0] != prevFirstVertexX || e1.vertices[1] != prevFirstVertexY,
                )
            }
            prevFirstVertexX = e1.vertices[0]
            prevFirstVertexY = e1.vertices[1]
        }
    }

    @Test
    fun randomEverywhereStaysWithinSafeMarginBoundsAcrossRotations() {
        for (rot in listOf(0, 90, 180, 270)) {
            val options = WatermarkOptions(
                imagePath = "/tmp/wm.png",
                positionMode = "randomEverywhere",
                widthFraction = 0.25f,
                marginX = 0.05f,
                marginY = 0.05f,
                intervalDurationMs = 1000L,
                seed = 9876L,
            )
            val schedule = WatermarkSchedule(options, 1280, 720, 200, 50, editRotation = rot)
            for (w in 0 until 25) {
                val eval = schedule.evaluate(w * 1000L + 10L)
                assertTrue(eval.visible)
                // All 4 vertices must stay strictly inside NDC [-1..1] margin bounds.
                for (i in 0 until 4) {
                    val x = eval.vertices[i * 5]
                    val y = eval.vertices[i * 5 + 1]
                    assertTrue("x out of bounds ($x) at rot=$rot", x in -0.95f..0.95f)
                    assertTrue("y out of bounds ($y) at rot=$rot", y in -0.95f..0.95f)
                }
            }
        }
    }

    @Test
    fun rotation90CounterRotatesWatermarkQuad() {
        val options = WatermarkOptions(
            imagePath = "/tmp/wm.png",
            positionMode = "fixed",
            alignment = "topLeft",
            marginX = 0f,
            marginY = 0f,
            widthFraction = 0.25f,
        )
        val rot0 = WatermarkSchedule(options, 1000, 1000, 200, 100, editRotation = 0)
        val rot90 = WatermarkSchedule(options, 1000, 1000, 200, 100, editRotation = 90)

        val e0 = rot0.evaluate(0L)
        val e90 = rot90.evaluate(0L)

        // At 0 deg, display topLeft (0,0) -> stored (0,0) -> NDC (-1, +1)
        assertEquals(-1f, e0.vertices[0], 1e-5f)
        assertEquals(1f, e0.vertices[1], 1e-5f)

        // At 90 deg CW output hint, display topLeft (0,0) -> stored bottomLeft (0,1) -> NDC (-1, -1)
        assertEquals(-1f, e90.vertices[0], 1e-5f)
        assertEquals(-1f, e90.vertices[1], 1e-5f)
        assertNotEquals(e0.vertices[1], e90.vertices[1])
    }
}

