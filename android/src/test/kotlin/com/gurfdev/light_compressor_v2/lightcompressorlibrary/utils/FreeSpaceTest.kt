package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class FreeSpaceTest {

    private val mb = 1_000_000L

    @Test
    fun estimatesBytesFromBitrateAndDurationWithContainerOverhead() {
        // 8 Mbps for 10 s is 10 MB, plus 2%.
        assertEquals(10_200_000L, estimatedBytes(8_000_000L, 10_000_000L))
    }

    @Test
    fun estimatesNothingWithoutABitrateOrDuration() {
        assertEquals(0L, estimatedBytes(0L, 10_000_000L))
        assertEquals(0L, estimatedBytes(8_000_000L, 0L))
        assertEquals(0L, estimatedBytes(-1L, 10_000_000L))
    }

    @Test
    fun needsTheOutputAndTheAudioSpillTogether() {
        assertEquals(110 * mb, requiredFreeBytes(100 * mb, 10 * mb, copiedOnSameVolume = false))
    }

    @Test
    fun needsTwoOutputsWhenTheOutputIsCopiedOnTheSameVolume() {
        // The spill is deleted before the copy, so it adds nothing on top.
        assertEquals(200 * mb, requiredFreeBytes(100 * mb, 10 * mb, copiedOnSameVolume = true))
        assertEquals(200 * mb, requiredFreeBytes(100 * mb, 0, copiedOnSameVolume = true))
    }

    @Test
    fun failsWhenTheSpaceIsClearlyShort() {
        assertTrue(isClearlyShortOfSpace(availableBytes = 50 * mb, neededBytes = 100 * mb))
        assertTrue(isClearlyShortOfSpace(availableBytes = 0, neededBytes = 100 * mb))
    }

    @Test
    fun toleratesAShortfallWithinTheEstimatesError() {
        // An estimate is approximate: within 10% of the need it is not a failure.
        assertFalse(isClearlyShortOfSpace(availableBytes = 95 * mb, neededBytes = 100 * mb))
        assertFalse(isClearlyShortOfSpace(availableBytes = 90 * mb, neededBytes = 100 * mb))
        assertTrue(isClearlyShortOfSpace(availableBytes = 89 * mb, neededBytes = 100 * mb))
    }

    @Test
    fun passesWhenThereIsEnoughSpace() {
        assertFalse(isClearlyShortOfSpace(availableBytes = 500 * mb, neededBytes = 100 * mb))
    }

    @Test
    fun neverFailsOnAnUnknownValue() {
        assertFalse(isClearlyShortOfSpace(availableBytes = null, neededBytes = 100 * mb))
        assertFalse(isClearlyShortOfSpace(availableBytes = -1, neededBytes = 100 * mb))
        assertFalse(isClearlyShortOfSpace(availableBytes = 0, neededBytes = 0))
    }

    @Test
    fun saysHowMuchIsNeededAndAvailable() {
        assertEquals(
            "Not enough free storage space: needs about 1235 MB, 56 MB available.",
            notEnoughSpaceMessage(neededBytes = 1_234_500_000L, availableBytes = 56_900_000L),
        )
    }

    @Test
    fun theMessageKeepsTheFailureAnOnFailureInDart() {
        // Dart throws instead of returning OnFailure for these words.
        val message = notEnoughSpaceMessage(neededBytes = 100 * mb, availableBytes = 5 * mb).lowercase()
        for (word in listOf(
            "unsupported", "codec", "format", "track", "permission", "denied",
            "not found", "no such file", "does not exist",
        )) {
            assertFalse("contains \"$word\"", message.contains(word))
        }
    }

    @Test
    fun appStorageIsOneVolume() {
        val external = "/storage/emulated/0"
        assertEquals(
            volumeKey("/data/user/0/app/cache", external, externalEmulated = false),
            volumeKey("/data/user/0/app/files", external, externalEmulated = false),
        )
    }

    @Test
    fun emulatedSharedStorageIsTheAppVolume() {
        val external = "/storage/emulated/0"
        assertEquals(
            volumeKey("/data/user/0/app/cache", external, externalEmulated = true),
            volumeKey("/storage/emulated/0/Movies", external, externalEmulated = true),
        )
    }

    @Test
    fun physicalSharedStorageIsItsOwnVolume() {
        val external = "/storage/emulated/0"
        assertNotEquals(
            volumeKey("/data/user/0/app/cache", external, externalEmulated = false),
            volumeKey("/storage/emulated/0/Movies", external, externalEmulated = false),
        )
    }

    @Test
    fun aRemovableCardIsItsOwnVolume() {
        val external = "/storage/emulated/0"
        val card = volumeKey("/storage/1A2B-3C4D/Movies", external, externalEmulated = true)
        assertNotEquals(volumeKey("/data/user/0/app/cache", external, externalEmulated = true), card)
        assertEquals(card, volumeKey("/storage/1A2B-3C4D/DCIM", external, externalEmulated = true))
    }
}
