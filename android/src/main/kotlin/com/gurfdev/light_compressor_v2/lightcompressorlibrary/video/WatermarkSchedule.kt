package com.gurfdev.light_compressor_v2.lightcompressorlibrary.video

import com.gurfdev.light_compressor_v2.lightcompressorlibrary.config.WatermarkOptions
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Deterministic per-frame visibility, opacity, and position evaluator for
 * [WatermarkOptions].
 *
 * All calculations happen in normalized display coordinates `[0..1, 0..1]`
 * (top-left origin) so the same schedule works identically for any output
 * resolution and rotation. Reuses internal state across monotonic frames to
 * avoid per-frame allocations.
 */
class WatermarkSchedule(
    private val options: WatermarkOptions,
    displayWidth: Int,
    displayHeight: Int,
    bitmapWidth: Int,
    bitmapHeight: Int,
    private val editRotation: Int,
) {
    data class Evaluation(
        val visible: Boolean,
        val alpha: Float,
        val windowIndex: Long,
        /** Stored-surface NDC quad: 4 vertices of (ndcX, ndcY, 0f, u, v). */
        val vertices: FloatArray,
    )

    private val normWmW: Float
    private val normWmH: Float

    private var cachedWindowIndex: Long = -1L
    private var prevCorner: Int = -1
    private var prevRandU: Float = -1f
    private var prevRandV: Float = -1f

    // 4 vertices * (x, y, z, u, v)
    private val vertices = FloatArray(20)

    init {
        val safeDispW = max(1, displayWidth).toFloat()
        val safeDispH = max(1, displayHeight).toFloat()
        val safeBmpW = max(1, bitmapWidth).toFloat()
        val safeBmpH = max(1, bitmapHeight).toFloat()

        val maxWFrac = (1f - 2f * options.marginX).coerceAtLeast(0.05f)
        val maxHFrac = (1f - 2f * options.marginY).coerceAtLeast(0.05f)

        var wFrac = options.widthFraction.coerceIn(0.01f, maxWFrac)
        val wmPxW = wFrac * safeDispW
        val wmPxH = wmPxW * (safeBmpH / safeBmpW)
        var hFrac = wmPxH / safeDispH

        if (hFrac > maxHFrac) {
            val scaleDown = maxHFrac / hFrac
            wFrac *= scaleDown
            hFrac = maxHFrac
        }

        normWmW = wFrac
        normWmH = hFrac
    }

    /** Evaluates watermark state at rebased presentation time [ptsMs]. */
    fun evaluate(ptsMs: Long): Evaluation {
        val tMs = max(0L, ptsMs)
        if (tMs < options.initialDelayMs) {
            return Evaluation(visible = false, alpha = 0f, windowIndex = -1L, vertices = vertices)
        }

        val elapsed = tMs - options.initialDelayMs
        val showMs = options.showDurationMs
        val intervalMs = options.intervalDurationMs

        val windowIndex: Long
        val fadeFactor: Float

        if (showMs == null || showMs <= 0L) {
            // Always visible; optionally jump every intervalMs when random.
            windowIndex = if (intervalMs != null && intervalMs > 0L) {
                elapsed / intervalMs
            } else {
                0L
            }
            val fadeMs = options.fadeDurationMs
            fadeFactor = if (fadeMs > 0L && elapsed < fadeMs) {
                (elapsed.toFloat() / fadeMs.toFloat()).coerceIn(0f, 1f)
            } else {
                1f
            }
        } else {
            val gapMs = max(0L, intervalMs ?: 0L)
            val cycleMs = showMs + gapMs
            windowIndex = elapsed / cycleMs
            val posInCycle = elapsed % cycleMs
            if (posInCycle >= showMs) {
                return Evaluation(visible = false, alpha = 0f, windowIndex = windowIndex, vertices = vertices)
            }
            val fadeMs = options.fadeDurationMs
            fadeFactor = if (fadeMs > 0L) {
                val effectiveFade = min(fadeMs, showMs / 2L).coerceAtLeast(1L)
                val fadeIn = (posInCycle.toFloat() / effectiveFade.toFloat()).coerceIn(0f, 1f)
                val fadeOut = ((showMs - posInCycle).toFloat() / effectiveFade.toFloat()).coerceIn(0f, 1f)
                min(fadeIn, fadeOut)
            } else {
                1f
            }
        }

        if (windowIndex != cachedWindowIndex) {
            updatePlacementForWindow(windowIndex)
        }

        val alpha = (options.opacity * fadeFactor).coerceIn(0f, 1f)
        return Evaluation(
            visible = alpha > 0f,
            alpha = alpha,
            windowIndex = windowIndex,
            vertices = vertices,
        )
    }

    private fun updatePlacementForWindow(targetWindow: Long) {
        if (targetWindow < cachedWindowIndex) {
            cachedWindowIndex = -1L
            prevCorner = -1
            prevRandU = -1f
            prevRandV = -1f
        }
        var dx = 0f
        var dy = 0f
        val start = cachedWindowIndex + 1L
        for (w in start..targetWindow) {
            val pos = computePositionForWindow(w)
            dx = pos.first
            dy = pos.second
            cachedWindowIndex = w
        }
        writeQuadVertices(dx, dy)
    }

    private fun computePositionForWindow(windowIndex: Long): Pair<Float, Float> {
        val minX = options.marginX
        val maxX = max(minX, 1f - options.marginX - normWmW)
        val minY = options.marginY
        val maxY = max(minY, 1f - options.marginY - normWmH)
        val spanX = max(0f, maxX - minX)
        val spanY = max(0f, maxY - minY)

        return when (options.positionMode) {
            "randomCorner" -> {
                var corner = (nextUnit(windowIndex, 0) * 4f).toInt().coerceIn(0, 3)
                if (corner == prevCorner) {
                    corner = (corner + 1 + (nextUnit(windowIndex, 1) * 3f).toInt().coerceIn(0, 2)) % 4
                }
                prevCorner = corner
                when (corner) {
                    0 -> Pair(minX, minY) // topLeft
                    1 -> Pair(maxX, minY) // topRight
                    2 -> Pair(minX, maxY) // bottomLeft
                    else -> Pair(maxX, maxY) // bottomRight
                }
            }

            "randomEverywhere" -> {
                var u = nextUnit(windowIndex, 0)
                var v = nextUnit(windowIndex, 1)
                if (prevRandU >= 0f && (spanX > 0.05f || spanY > 0.05f)) {
                    for (attempt in 1..4) {
                        val du = abs(u - prevRandU)
                        val dv = abs(v - prevRandV)
                        if (du >= 0.20f || dv >= 0.20f) break
                        u = nextUnit(windowIndex, attempt * 2)
                        v = nextUnit(windowIndex, attempt * 2 + 1)
                    }
                }
                prevRandU = u
                prevRandV = v
                Pair(minX + u * spanX, minY + v * spanY)
            }

            else -> {
                // "fixed"
                val x = when (options.alignment) {
                    "topLeft", "centerLeft", "bottomLeft" -> minX
                    "topCenter", "center", "bottomCenter" -> (1f - normWmW) * 0.5f
                    else -> maxX
                }
                val y = when (options.alignment) {
                    "topLeft", "topCenter", "topRight" -> minY
                    "centerLeft", "center", "centerRight" -> (1f - normWmH) * 0.5f
                    else -> maxY
                }
                Pair(x.coerceIn(minX, maxX), y.coerceIn(minY, maxY))
            }
        }
    }

    private fun writeQuadVertices(dx: Float, dy: Float) {
        val dx1 = dx + normWmW
        val dy1 = dy + normWmH
        // Triangle strip order: TL, BL, TR, BR
        setVertex(0, dx, dy, 0f, 0f)
        setVertex(1, dx, dy1, 0f, 1f)
        setVertex(2, dx1, dy, 1f, 0f)
        setVertex(3, dx1, dy1, 1f, 1f)
    }

    private fun setVertex(index: Int, dx: Float, dy: Float, u: Float, v: Float) {
        val sx: Float
        val sy: Float
        when (((editRotation % 360) + 360) % 360) {
            90 -> {
                sx = dy
                sy = 1f - dx
            }
            180 -> {
                sx = 1f - dx
                sy = 1f - dy
            }
            270 -> {
                sx = 1f - dy
                sy = dx
            }
            else -> {
                sx = dx
                sy = dy
            }
        }
        val offset = index * 5
        vertices[offset] = sx * 2f - 1f
        vertices[offset + 1] = 1f - sy * 2f
        vertices[offset + 2] = 0f
        vertices[offset + 3] = u
        vertices[offset + 4] = v
    }

    /** Deterministic SplitMix64 hash -> `[0, 1)`. */
    private fun nextUnit(windowIndex: Long, salt: Int): Float {
        var z = options.seed + windowIndex * -0x61c8864680b583ebL + salt * -0x4b12b3f74d351901L
        z = (z xor (z ushr 30)) * -0x40a7b892e31b1a47L
        z = (z xor (z ushr 27)) * -0x6b2fb644ecceee15L
        z = z xor (z ushr 31)
        val positive = (z ushr 40).toInt() and 0xFFFFFF
        return positive / 16777216f
    }
}

