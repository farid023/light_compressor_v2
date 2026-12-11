package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import android.os.Environment
import android.os.StatFs
import java.io.File
import kotlin.math.ceil
import kotlin.math.max

// A compression that can't fit on the storage it writes to used to run until
// the muxer failed, after most of the work. It now fails before it starts
// when the free space is clearly short of what it will write. The need is an
// estimate (bitrate x duration), so a shortfall within its error is let
// through: a false "not enough space" would be worse than the old behaviour.

/** Container overhead on top of the streams, as in the size estimate. */
private const val CONTAINER_OVERHEAD = 1.02

/** Fail only when the free space is below this share of the need. */
private const val SPACE_TOLERANCE = 0.9

private const val BYTES_PER_MB = 1_000_000.0

/**
 * The bytes [bitsPerSecond] of media take over [durationUs], with container
 * overhead — the math of the size estimate. Zero when either is unknown.
 */
fun estimatedBytes(bitsPerSecond: Long, durationUs: Long): Long {
    if (bitsPerSecond <= 0 || durationUs <= 0) return 0
    return (bitsPerSecond / 8.0 * (durationUs / 1_000_000.0) * CONTAINER_OVERHEAD).toLong()
}

/**
 * The free space a compression needs on the volume it writes its output to:
 * the output ([outputBytes]) and what exists next to it. While it encodes,
 * that is the re-encoded audio spilled to the cache ([audioSpillBytes], 0 when
 * the audio is copied or the cache is elsewhere). When the finished output is
 * then copied once more on the same volume ([copiedOnSameVolume], shared
 * storage), both copies exist until the first is deleted — the spill is gone
 * by then.
 */
fun requiredFreeBytes(outputBytes: Long, audioSpillBytes: Long, copiedOnSameVolume: Boolean): Long =
    if (copiedOnSameVolume) outputBytes + max(outputBytes, audioSpillBytes)
    else outputBytes + audioSpillBytes

/**
 * Whether [availableBytes] is clearly short of [neededBytes]: below it by more
 * than the estimate's error. An unknown value (null, negative, or a zero
 * need) never fails.
 */
fun isClearlyShortOfSpace(availableBytes: Long?, neededBytes: Long): Boolean =
    availableBytes != null && availableBytes >= 0 && neededBytes > 0 &&
        availableBytes < neededBytes * SPACE_TOLERANCE

/**
 * The failure message. Dart classifies a failure by words in its message, so
 * it must not contain "codec", "format", "track", "permission", "not found" or
 * the like, or a returned OnFailure would be thrown instead.
 */
fun notEnoughSpaceMessage(neededBytes: Long, availableBytes: Long): String {
    val needed = ceil(neededBytes / BYTES_PER_MB).toLong()
    val available = (availableBytes / BYTES_PER_MB).toLong()
    return "Not enough free storage space: needs about $needed MB, $available MB available."
}

/**
 * Which storage volume [path] is on, as far as the paths this plugin writes
 * to go: the app's own directories are one volume, and so is the primary
 * shared storage under [externalRoot] when it is emulated (backed by the app
 * data partition, as on nearly every device). Physical shared storage and
 * removable cards (`/storage/XXXX-XXXX`) are volumes of their own.
 */
fun volumeKey(path: String, externalRoot: String, externalEmulated: Boolean): String = when {
    path == externalRoot || path.startsWith("$externalRoot/") ->
        if (externalEmulated) INTERNAL_VOLUME else externalRoot
    path.startsWith("/storage/") || path.startsWith("/mnt/") ->
        path.split('/').take(3).joinToString("/")
    else -> INTERNAL_VOLUME
}

private const val INTERNAL_VOLUME = "internal"

/** Free bytes on the volume holding [dir] (or its nearest existing parent), or null when unreadable. */
fun availableBytes(dir: File): Long? = try {
    var existing: File? = dir.absoluteFile
    while (existing != null && !existing.exists()) existing = existing.parentFile
    existing?.let { StatFs(it.path).availableBytes }
} catch (e: Exception) {
    null
}

/** Whether [a] and [b] are on the same storage volume (see [volumeKey]). */
fun onSameVolume(a: File, b: File): Boolean {
    val external = canonical(Environment.getExternalStorageDirectory())
    val emulated = try { Environment.isExternalStorageEmulated() } catch (e: Exception) { false }
    return volumeKey(canonical(a), external, emulated) == volumeKey(canonical(b), external, emulated)
}

private fun canonical(file: File): String =
    try { file.canonicalPath } catch (e: Exception) { file.absolutePath }
