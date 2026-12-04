package com.gurfdev.light_compressor_v2.lightcompressorlibrary.video

/**
 * Chooses which decoded frame a thumbnail uses, as the frames come out of a
 * decoder (in presentation order) after a seek to the sync frame at or before
 * [targetUs].
 *
 * Not [exact]: the first frame — the sync frame, like
 * `MediaMetadataRetriever.OPTION_CLOSEST_SYNC`.
 *
 * [exact]: the frame nearest to [targetUs], like `OPTION_CLOSEST`. Every frame
 * up to the target is kept (rendered into the SurfaceTexture, replacing the one
 * before), until the first frame past the target shows whether it or the kept
 * one is nearer. A tie goes to the earlier frame. When the stream ends first
 * (a target past the last frame), the kept frame is the answer.
 */
internal class FramePicker(private val targetUs: Long, private val exact: Boolean) {

    enum class Decision {
        /** Render this frame and keep decoding: a later one may be nearer. */
        KEEP,
        /** Render this frame: it is the answer. */
        TAKE,
        /** Drop this frame: the one kept before it is the answer. */
        TAKE_KEPT,
        /** Drop this frame and keep decoding: it is no nearer than the kept one. */
        SKIP,
    }

    /** Presentation time of the frame kept so far, or null if none. */
    var keptUs: Long? = null
        private set

    /** Decides what to do with a decoded frame presented at [ptsUs]. */
    fun onFrame(ptsUs: Long): Decision {
        if (!exact) {
            keptUs = ptsUs
            return Decision.TAKE
        }
        val kept = keptUs
        if (ptsUs <= targetUs) {
            // An out-of-order frame earlier than the kept one is never nearer.
            if (kept != null && ptsUs < kept) return Decision.SKIP
            keptUs = ptsUs
            return if (ptsUs == targetUs) Decision.TAKE else Decision.KEEP
        }
        if (kept == null || ptsUs - targetUs < targetUs - kept) {
            keptUs = ptsUs
            return Decision.TAKE
        }
        return Decision.TAKE_KEPT
    }
}
