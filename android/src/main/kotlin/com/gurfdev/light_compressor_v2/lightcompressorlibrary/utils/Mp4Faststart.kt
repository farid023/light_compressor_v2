package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.io.RandomAccessFile

/**
 * Rewrites an MP4 so its `moov` box comes before its media (`mdat`), which lets
 * a player start before the whole file has downloaded ("faststart").
 * `MediaMuxer` has no option for this: it writes `moov` last unless it fits the
 * small `free` box it reserves after `ftyp` (then the file is left as it is).
 *
 * The new file is `ftyp`, `moov`, then every other top-level box in its
 * original order. Moving `moov` forward shifts the media by `moov`'s size, so
 * every chunk offset (`stco`, `co64`) in every track is moved by the same
 * amount. The media is streamed through a fixed buffer (outputs can be several
 * GB); only `moov` itself is held in memory. The result goes to a temp file next
 * to the original, which then replaces it with a rename.
 *
 * Never fails the caller: anything unexpected — a truncated or malformed file,
 * a 32-bit `stco` entry that would overflow once shifted, an I/O error — leaves
 * the original file untouched and is reported as [Outcome.Skipped]. An
 * overflowing `stco` is not converted to `co64`: that only happens within a
 * `moov`'s size of 4 GiB, where `MediaMuxer`'s 32-bit writer is already at its
 * limit, so keeping the original (still valid, just not faststart) is the safer
 * answer.
 *
 * Pure JVM code (no Android APIs), so it is unit tested on the JVM.
 */
object Mp4Faststart {

    /** What [moveMoovToFront] did to the file. */
    sealed class Outcome {
        /** `moov` now precedes the media; the file was rewritten. */
        object Relocated : Outcome() {
            override fun toString() = "relocated"
        }

        /** `moov` already preceded the media; the file was not touched. */
        object AlreadyFaststart : Outcome() {
            override fun toString() = "already faststart"
        }

        /** The file was left as it was, for [reason]. */
        class Skipped(val reason: String) : Outcome() {
            override fun toString() = "skipped ($reason)"
        }
    }

    /** Raised for a file whose box structure can't be trusted. */
    internal class MalformedMp4Exception(message: String) : IOException(message)

    /** The temp file is `<name>` + this, next to the original. Ends in .mp4 so
     *  the plugin's clearCache also removes one left behind by a killed app. */
    internal const val TEMP_SUFFIX = ".faststart.mp4"

    private const val DEFAULT_BUFFER_SIZE = 256 * 1024

    // moov holds only the sample tables (a few MB even for long videos); a
    // larger one is not something MediaMuxer writes and is left alone.
    private const val MAX_MOOV_BYTES = 64L * 1024 * 1024

    private const val UINT32_MAX = 0xFFFFFFFFL

    // The boxes on the path from moov down to the chunk offset tables.
    private val CONTAINERS = setOf("moov", "trak", "mdia", "minf", "stbl")

    // moov > trak > mdia > minf > stbl is five deep; anything far deeper is
    // not a real file (and must not exhaust the stack).
    private const val MAX_DEPTH = 16

    private class Box(val type: String, val offset: Long, val size: Long, val headerSize: Int) {
        val end: Long get() = offset + size
    }

    /**
     * Moves `moov` in front of the media in [file], in place. See the class
     * documentation; [bufferSize] is the copy buffer (tests make it tiny).
     */
    fun moveMoovToFront(file: File, bufferSize: Int = DEFAULT_BUFFER_SIZE): Outcome {
        val temp = File(file.absoluteFile.parentFile, file.name + TEMP_SUFFIX)
        return try {
            val outcome = RandomAccessFile(file, "r").use { source ->
                rewrite(source, temp, bufferSize)
            }
            if (outcome == Outcome.Relocated && !temp.renameTo(file)) {
                throw IOException("could not replace the output with the rewritten file")
            }
            outcome
        } catch (e: Exception) {
            temp.delete()
            Outcome.Skipped(e.message ?: e.javaClass.simpleName)
        } catch (e: OutOfMemoryError) {
            temp.delete()
            Outcome.Skipped("not enough memory to hold moov")
        }
    }

    /**
     * Writes the faststart layout of [source] to [temp] and returns
     * [Outcome.Relocated], or returns another outcome without creating [temp].
     */
    private fun rewrite(source: RandomAccessFile, temp: File, bufferSize: Int): Outcome {
        val length = source.length()
        val boxes = readTopLevelBoxes(source, length)

        val moovBoxes = boxes.filter { it.type == "moov" }
        val firstMdat = boxes.firstOrNull { it.type == "mdat" }
        if (moovBoxes.size != 1 || firstMdat == null) {
            return Outcome.Skipped("expected one moov box and an mdat box")
        }
        val moov = moovBoxes[0]
        if (moov.offset < firstMdat.offset) return Outcome.AlreadyFaststart
        if (boxes.any { it.type == "moof" }) {
            // Fragmented: moof boxes carry their own data offsets.
            return Outcome.Skipped("fragmented file")
        }
        if (moov.size > MAX_MOOV_BYTES) return Outcome.Skipped("moov is too large")

        // moov goes right after ftyp (or first, without one).
        val insertAt = if (boxes[0].type == "ftyp") boxes[0].end else 0L

        // The relocated moov gets a plain 32-bit header, whatever it had before
        // (a size-0 "to the end of the file" box can't stay that way up front).
        val payloadSize = moov.size - moov.headerSize
        val newHeaderSize = if (8 + payloadSize <= UINT32_MAX) 8 else 16
        val newMoovSize = newHeaderSize + payloadSize
        val newMoov = ByteArray(newMoovSize.toInt())
        if (newHeaderSize == 8) {
            putU32(newMoov, 0, newMoovSize)
        } else {
            putU32(newMoov, 0, 1)
            putU64(newMoov, 8, newMoovSize)
        }
        "moov".toByteArray(Charsets.US_ASCII).copyInto(newMoov, 4)
        source.seek(moov.offset + moov.headerSize)
        source.readFully(newMoov, newHeaderSize, payloadSize.toInt())

        // Media between ftyp and the old moov moves down by the new moov's size;
        // media after the old moov moves by the difference of the two sizes.
        val sizeChange = newMoovSize - moov.size
        val fits = relocateChunkOffsets(newMoov) { offset ->
            when {
                offset < insertAt || offset >= length ->
                    throw MalformedMp4Exception("chunk offset $offset is outside the media")
                offset < moov.offset -> offset + newMoovSize
                offset < moov.end ->
                    throw MalformedMp4Exception("chunk offset $offset points into moov")
                else -> offset + sizeChange
            }
        }
        if (!fits) return Outcome.Skipped("a shifted stco entry would not fit in 32 bits")

        val buffer = ByteArray(bufferSize.coerceAtLeast(1))
        FileOutputStream(temp).use { out ->
            copyRange(source, 0, insertAt, out, buffer)
            out.write(newMoov)
            copyRange(source, insertAt, moov.offset - insertAt, out, buffer)
            copyRange(source, moov.end, length - moov.end, out, buffer)
            out.flush()
            out.fd.sync()
        }
        val expectedLength = length + sizeChange
        if (temp.length() != expectedLength) {
            throw IOException("rewritten file is ${temp.length()} bytes, expected $expectedLength")
        }
        return Outcome.Relocated
    }

    /** The top-level boxes of [source], which must tile the file exactly. */
    private fun readTopLevelBoxes(source: RandomAccessFile, length: Long): List<Box> {
        val boxes = mutableListOf<Box>()
        val header = ByteArray(16)
        var position = 0L
        while (position < length) {
            val remaining = length - position
            if (remaining < 8) throw MalformedMp4Exception("$remaining stray bytes at the end")
            source.seek(position)
            source.readFully(header, 0, 8)
            val type = String(header, 4, 4, Charsets.US_ASCII)
            var headerSize = 8
            var size = readU32(header, 0)
            when (size) {
                1L -> {
                    if (remaining < 16) throw MalformedMp4Exception("box $type is cut short")
                    source.readFully(header, 8, 8)
                    size = readU64(header, 8)
                    headerSize = 16
                }
                0L -> size = remaining // Runs to the end of the file.
            }
            if (size < headerSize || size > remaining) {
                throw MalformedMp4Exception("box $type at $position has a bad size ($size)")
            }
            boxes += Box(type, position, size, headerSize)
            position += size
        }
        if (boxes.isEmpty()) throw MalformedMp4Exception("empty file")
        return boxes
    }

    /**
     * Rewrites every chunk offset of every track in [moov] (a whole `moov`
     * box) through [relocate], in place. Returns false, leaving [moov] partly
     * rewritten, when a 32-bit `stco` entry would overflow. Throws
     * [MalformedMp4Exception] for boxes that don't fit their parent.
     */
    internal fun relocateChunkOffsets(moov: ByteArray, relocate: (Long) -> Long): Boolean =
        relocateIn(moov, 0, moov.size, 0, relocate)

    private fun relocateIn(
        buf: ByteArray,
        start: Int,
        end: Int,
        depth: Int,
        relocate: (Long) -> Long,
    ): Boolean {
        if (depth > MAX_DEPTH) throw MalformedMp4Exception("boxes nested too deep")
        var position = start
        while (position < end) {
            val remaining = end - position
            if (remaining < 8) throw MalformedMp4Exception("stray bytes inside moov")
            val type = String(buf, position + 4, 4, Charsets.US_ASCII)
            var headerSize = 8
            var size = readU32(buf, position)
            when (size) {
                1L -> {
                    if (remaining < 16) throw MalformedMp4Exception("box $type is cut short")
                    size = readU64(buf, position + 8)
                    headerSize = 16
                }
                0L -> size = remaining.toLong()
            }
            if (size < headerSize || size > remaining) {
                throw MalformedMp4Exception("box $type inside moov has a bad size ($size)")
            }
            val boxEnd = position + size.toInt()
            val body = position + headerSize
            val fits = when (type) {
                in CONTAINERS -> relocateIn(buf, body, boxEnd, depth + 1, relocate)
                "stco" -> relocateTable(buf, body, boxEnd, 4, relocate)
                "co64" -> relocateTable(buf, body, boxEnd, 8, relocate)
                else -> true
            }
            if (!fits) return false
            position = boxEnd
        }
        return true
    }

    /** A FullBox of [width]-byte chunk offsets: version/flags, count, entries. */
    private fun relocateTable(
        buf: ByteArray,
        start: Int,
        end: Int,
        width: Int,
        relocate: (Long) -> Long,
    ): Boolean {
        if (end - start < 8) throw MalformedMp4Exception("chunk offset table is cut short")
        val count = readU32(buf, start + 4)
        if (8 + count * width > end - start) {
            throw MalformedMp4Exception("chunk offset table lists more entries than it holds")
        }
        for (i in 0 until count.toInt()) {
            val at = start + 8 + i * width
            val old = if (width == 4) readU32(buf, at) else readU64(buf, at)
            val new = relocate(old)
            if (width == 4) {
                if (new > UINT32_MAX) return false
                putU32(buf, at, new)
            } else {
                putU64(buf, at, new)
            }
        }
        return true
    }

    private fun copyRange(
        source: RandomAccessFile,
        from: Long,
        count: Long,
        out: OutputStream,
        buffer: ByteArray,
    ) {
        source.seek(from)
        var left = count
        while (left > 0) {
            val chunk = minOf(left, buffer.size.toLong()).toInt()
            source.readFully(buffer, 0, chunk)
            out.write(buffer, 0, chunk)
            left -= chunk
        }
    }

    private fun readU32(b: ByteArray, i: Int): Long =
        ((b[i].toLong() and 0xFF) shl 24) or ((b[i + 1].toLong() and 0xFF) shl 16) or
            ((b[i + 2].toLong() and 0xFF) shl 8) or (b[i + 3].toLong() and 0xFF)

    /** A 64-bit field; one past Long.MAX_VALUE can't be a real size or offset. */
    private fun readU64(b: ByteArray, i: Int): Long {
        val value = (readU32(b, i) shl 32) or readU32(b, i + 4)
        if (value < 0) throw MalformedMp4Exception("64-bit field out of range")
        return value
    }

    private fun putU32(b: ByteArray, i: Int, value: Long) {
        b[i] = (value ushr 24).toByte()
        b[i + 1] = (value ushr 16).toByte()
        b[i + 2] = (value ushr 8).toByte()
        b[i + 3] = value.toByte()
    }

    private fun putU64(b: ByteArray, i: Int, value: Long) {
        putU32(b, i, value ushr 32)
        putU32(b, i + 4, value and UINT32_MAX)
    }
}
