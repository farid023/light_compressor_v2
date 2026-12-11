package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import java.util.concurrent.atomic.AtomicBoolean

/**
 * Releases a native resource (a `MediaExtractor`, a `MediaMetadataRetriever`,
 * …) at most once, however many exit paths call it.
 *
 * A resource that is released early on the success path and again by a
 * `finally` covering every failure goes through one of these, so the second
 * call does nothing instead of releasing twice. Until the GC finalizes them,
 * these objects hold file descriptors and codec / native memory, so each one
 * is released on every path rather than left to the finalizer.
 *
 * A failing release never throws: it counts as done, since a second attempt
 * would fail the same way.
 */
internal class ReleaseOnce(private val release: () -> Unit) {
    private val done = AtomicBoolean(false)

    /** Whether the release has run (or was attempted and failed). */
    val isReleased: Boolean get() = done.get()

    /** Runs the release the first time it is called; later calls do nothing. */
    operator fun invoke() {
        if (!done.compareAndSet(false, true)) return
        try {
            release()
        } catch (ignored: Exception) {
            // Released as far as it goes.
        }
    }
}
