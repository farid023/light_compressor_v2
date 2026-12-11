package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ReleaseOnceTest {

    @Test
    fun releasesOnTheFirstCall() {
        var releases = 0
        val release = ReleaseOnce { releases++ }

        assertFalse(release.isReleased)
        release()

        assertEquals(1, releases)
        assertTrue(release.isReleased)
    }

    @Test
    fun laterCallsDoNothing() {
        // The success path releases early and the finally releases again.
        var releases = 0
        val release = ReleaseOnce { releases++ }

        release()
        release()
        release()

        assertEquals(1, releases)
    }

    @Test
    fun aFailingReleaseDoesNotThrowAndIsNotRetried() {
        var attempts = 0
        val release = ReleaseOnce {
            attempts++
            throw IllegalStateException("already released")
        }

        release()
        release()

        assertEquals(1, attempts)
        assertTrue(release.isReleased)
    }

    @Test
    fun concurrentCallsReleaseOnce() {
        val releases = AtomicInteger()
        val release = ReleaseOnce { releases.incrementAndGet() }
        val threads = 8
        val pool = Executors.newFixedThreadPool(threads)
        val start = CountDownLatch(1)
        val done = CountDownLatch(threads)
        repeat(threads) {
            pool.execute {
                start.await()
                release()
                done.countDown()
            }
        }

        start.countDown()
        assertTrue(done.await(5, TimeUnit.SECONDS))
        pool.shutdown()

        assertEquals(1, releases.get())
    }
}
