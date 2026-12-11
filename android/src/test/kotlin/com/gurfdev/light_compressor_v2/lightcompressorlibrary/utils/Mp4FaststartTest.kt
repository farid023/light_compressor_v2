package com.gurfdev.light_compressor_v2.lightcompressorlibrary.utils

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File

class Mp4FaststartTest {

    @get:Rule
    val tmp = TemporaryFolder()

    // region Synthetic MP4 builders

    private fun u32(value: Long): ByteArray = byteArrayOf(
        (value ushr 24).toByte(), (value ushr 16).toByte(),
        (value ushr 8).toByte(), value.toByte(),
    )

    private fun u64(value: Long): ByteArray = u32(value ushr 32) + u32(value and 0xFFFFFFFFL)

    private fun concat(parts: List<ByteArray>): ByteArray {
        val out = ByteArrayOutputStream()
        parts.forEach { out.write(it) }
        return out.toByteArray()
    }

    /** A box with a 32-bit size header. */
    private fun box(type: String, vararg payload: ByteArray): ByteArray {
        val body = concat(payload.toList())
        return u32(8L + body.size) + type.toByteArray(Charsets.US_ASCII) + body
    }

    /** A box with a 64-bit `largesize` header (size field = 1). */
    private fun largeBox(type: String, payload: ByteArray): ByteArray =
        u32(1) + type.toByteArray(Charsets.US_ASCII) + u64(16L + payload.size) + payload

    /** A box whose size field is 0: it runs to the end of the file. */
    private fun openEndedBox(type: String, payload: ByteArray): ByteArray =
        u32(0) + type.toByteArray(Charsets.US_ASCII) + payload

    private fun ftyp(): ByteArray =
        box("ftyp", "isom".toByteArray(), u32(512), "isomiso2avc1mp41".toByteArray())

    private fun stco(offsets: List<Long>): ByteArray =
        box("stco", u32(0), u32(offsets.size.toLong()), concat(offsets.map { u32(it) }))

    private fun co64(offsets: List<Long>): ByteArray =
        box("co64", u32(0), u32(offsets.size.toLong()), concat(offsets.map { u64(it) }))

    /** A track whose sample table ends with the given chunk offset table. */
    private fun trak(chunkOffsets: ByteArray): ByteArray = box(
        "trak",
        box("tkhd", ByteArray(84)),
        box(
            "mdia",
            box("mdhd", ByteArray(24)),
            box("hdlr", ByteArray(25)),
            box(
                "minf",
                box("vmhd", ByteArray(12)),
                box(
                    "stbl",
                    box("stsd", u32(0), u32(0)),
                    box("stsz", u32(0), u32(0), u32(0)),
                    chunkOffsets,
                ),
            ),
        ),
    )

    private fun moov(vararg traks: ByteArray): ByteArray =
        box("moov", box("mvhd", ByteArray(100)), *traks)

    /** Recognisable media bytes, so a moved chunk can be compared byte for byte. */
    private fun media(length: Int): ByteArray = ByteArray(length) { ((it * 7 + 3) % 251).toByte() }

    private fun write(bytes: ByteArray, name: String = "out.mp4"): File =
        tmp.newFile(name).apply { writeBytes(bytes) }

    // endregion

    // region Test-side MP4 reader (independent from the code under test)

    private data class TestBox(val type: String, val offset: Int, val size: Int, val header: Int)

    private fun readU32(b: ByteArray, i: Int): Long =
        ((b[i].toLong() and 0xFF) shl 24) or ((b[i + 1].toLong() and 0xFF) shl 16) or
            ((b[i + 2].toLong() and 0xFF) shl 8) or (b[i + 3].toLong() and 0xFF)

    private fun children(b: ByteArray, start: Int, end: Int): List<TestBox> {
        val out = mutableListOf<TestBox>()
        var pos = start
        while (pos < end) {
            var size = readU32(b, pos)
            var header = 8
            if (size == 1L) {
                size = (readU32(b, pos + 8) shl 32) or readU32(b, pos + 12)
                header = 16
            } else if (size == 0L) {
                size = (end - pos).toLong()
            }
            out += TestBox(String(b, pos + 4, 4, Charsets.US_ASCII), pos, size.toInt(), header)
            pos += size.toInt()
        }
        return out
    }

    private fun topLevel(b: ByteArray): List<TestBox> = children(b, 0, b.size)

    /** Every chunk offset of every track, in file order. */
    private fun chunkOffsets(b: ByteArray): List<Long> {
        val out = mutableListOf<Long>()
        fun walk(start: Int, end: Int) {
            for (child in children(b, start, end)) {
                val body = child.offset + child.header
                when (child.type) {
                    "moov", "trak", "mdia", "minf", "stbl" -> walk(body, child.offset + child.size)
                    "stco", "co64" -> {
                        val width = if (child.type == "stco") 4 else 8
                        val count = readU32(b, body + 4).toInt()
                        for (i in 0 until count) {
                            val at = body + 8 + i * width
                            out += if (width == 4) readU32(b, at)
                            else (readU32(b, at) shl 32) or readU32(b, at + 4)
                        }
                    }
                }
            }
        }
        val moovBox = topLevel(b).single { it.type == "moov" }
        walk(moovBox.offset, moovBox.offset + moovBox.size)
        return out
    }

    private fun boxBytes(b: ByteArray, box: TestBox): ByteArray =
        b.copyOfRange(box.offset, box.offset + box.size)

    private fun assertNoTempFiles(file: File) {
        val leftovers = file.parentFile!!.listFiles()!!.filter { it != file }
        assertTrue("temp files left behind: $leftovers", leftovers.isEmpty())
    }

    // endregion

    /**
     * ftyp + free + mdat + moov — the layout MediaMuxer writes (it reserves a
     * `free` box after ftyp and puts moov at the end when it doesn't fit).
     * Chunk offsets point at known spots in the mdat payload.
     */
    private fun moovAtEnd(chunkTable: (List<Long>) -> ByteArray = ::stco): Pair<ByteArray, List<Long>> {
        val head = ftyp() + box("free", ByteArray(24))
        val mdat = box("mdat", media(300))
        val payloadStart = (head.size + 8).toLong()
        val video = listOf(payloadStart, payloadStart + 40, payloadStart + 150)
        val audio = listOf(payloadStart + 20, payloadStart + 200)
        val layout = head + mdat + moov(trak(chunkTable(video)), trak(chunkTable(audio)))
        return layout to video + audio
    }

    @Test
    fun movesMoovBeforeMdatAndShiftsStcoOffsets() {
        val (original, offsets) = moovAtEnd()
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertEquals(Mp4Faststart.Outcome.Relocated, outcome)
        val out = file.readBytes()
        assertEquals(original.size, out.size)
        assertEquals(listOf("ftyp", "moov", "free", "mdat"), topLevel(out).map { it.type })

        val moovSize = topLevel(original).single { it.type == "moov" }.size
        assertEquals(offsets.map { it + moovSize }, chunkOffsets(out))
        // Every chunk still points at the same media bytes.
        offsets.zip(chunkOffsets(out)).forEach { (old, new) ->
            assertArrayEquals(
                original.copyOfRange(old.toInt(), old.toInt() + 16),
                out.copyOfRange(new.toInt(), new.toInt() + 16),
            )
        }
        // mdat (header + payload) is copied byte for byte.
        assertArrayEquals(
            boxBytes(original, topLevel(original).single { it.type == "mdat" }),
            boxBytes(out, topLevel(out).single { it.type == "mdat" }),
        )
        assertNoTempFiles(file)
    }

    @Test
    fun copiesThroughATinyBufferJustTheSame() {
        val (original, _) = moovAtEnd()
        val viaDefault = write(original, "a.mp4")
        val viaTiny = write(original, "b.mp4")

        Mp4Faststart.moveMoovToFront(viaDefault)
        val outcome = Mp4Faststart.moveMoovToFront(viaTiny, bufferSize = 7)

        assertEquals(Mp4Faststart.Outcome.Relocated, outcome)
        assertArrayEquals(viaDefault.readBytes(), viaTiny.readBytes())
    }

    @Test
    fun shiftsCo64Offsets() {
        val (original, offsets) = moovAtEnd(::co64)
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertEquals(Mp4Faststart.Outcome.Relocated, outcome)
        val out = file.readBytes()
        assertEquals(listOf("ftyp", "moov", "free", "mdat"), topLevel(out).map { it.type })
        val moovSize = topLevel(original).single { it.type == "moov" }.size
        assertEquals(offsets.map { it + moovSize }, chunkOffsets(out))
    }

    @Test
    fun shiftsMixedStcoAndCo64Tracks() {
        val head = ftyp()
        val mdat = box("mdat", media(120))
        val start = (head.size + 8).toLong()
        val original = head + mdat +
            moov(trak(stco(listOf(start, start + 60))), trak(co64(listOf(start + 30))))
        val file = write(original)

        assertEquals(Mp4Faststart.Outcome.Relocated, Mp4Faststart.moveMoovToFront(file))

        val moovSize = topLevel(original).single { it.type == "moov" }.size
        assertEquals(
            listOf(start, start + 60, start + 30).map { it + moovSize },
            chunkOffsets(file.readBytes()),
        )
    }

    @Test
    fun leavesAnAlreadyFaststartFileUntouched() {
        val head = ftyp()
        // Offsets are irrelevant here: nothing should be rewritten.
        val moovBox = moov(trak(stco(listOf(1000L))))
        val original = head + moovBox + box("free", ByteArray(16)) + box("mdat", media(200))
        val file = write(original)
        val modified = file.lastModified()

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertEquals(Mp4Faststart.Outcome.AlreadyFaststart, outcome)
        assertArrayEquals(original, file.readBytes())
        assertEquals(modified, file.lastModified())
        assertNoTempFiles(file)
    }

    @Test
    fun handlesALargesizeMdat() {
        val head = ftyp()
        val mdat = largeBox("mdat", media(256))
        val start = (head.size + 16).toLong()
        val offsets = listOf(start, start + 128)
        val original = head + mdat + moov(trak(stco(offsets)))
        val file = write(original)

        assertEquals(Mp4Faststart.Outcome.Relocated, Mp4Faststart.moveMoovToFront(file))

        val out = file.readBytes()
        val boxes = topLevel(out)
        assertEquals(listOf("ftyp", "moov", "mdat"), boxes.map { it.type })
        assertEquals(16, boxes.single { it.type == "mdat" }.header)
        val moovSize = topLevel(original).single { it.type == "moov" }.size
        assertEquals(offsets.map { it + moovSize }, chunkOffsets(out))
        assertArrayEquals(boxBytes(original, topLevel(original)[1]), boxBytes(out, boxes[2]))
    }

    @Test
    fun keepsUuidSkipAndTrailingBoxesInOrder() {
        val head = ftyp() + box("uuid", ByteArray(16) { 0x11 }, ByteArray(8)) + box("skip", ByteArray(4))
        val mdat = box("mdat", media(64))
        val start = (head.size + 8).toLong()
        val original = head + mdat + moov(trak(stco(listOf(start, start + 32)))) +
            box("free", ByteArray(10))
        val file = write(original)

        assertEquals(Mp4Faststart.Outcome.Relocated, Mp4Faststart.moveMoovToFront(file))

        val out = file.readBytes()
        assertEquals(
            listOf("ftyp", "moov", "uuid", "skip", "mdat", "free"),
            topLevel(out).map { it.type },
        )
        val moovSize = topLevel(original).single { it.type == "moov" }.size
        assertEquals(listOf(start, start + 32).map { it + moovSize }, chunkOffsets(out))
    }

    @Test
    fun givesAnOpenEndedMoovAnExplicitSize() {
        val head = ftyp()
        val mdat = box("mdat", media(80))
        val start = (head.size + 8).toLong()
        val closed = moov(trak(stco(listOf(start))))
        // The same moov, but with size 0 ("runs to the end of the file").
        val openEnded = openEndedBox("moov", closed.copyOfRange(8, closed.size))
        val file = write(head + mdat + openEnded)

        assertEquals(Mp4Faststart.Outcome.Relocated, Mp4Faststart.moveMoovToFront(file))

        val out = file.readBytes()
        assertEquals(listOf("ftyp", "moov", "mdat"), topLevel(out).map { it.type })
        assertEquals(closed.size.toLong(), readU32(out, head.size))
        assertEquals(listOf(start + closed.size), chunkOffsets(out))
    }

    @Test
    fun keepsTheOriginalWhenTheFileIsTruncated() {
        val (complete, _) = moovAtEnd()
        val truncated = complete.copyOfRange(0, complete.size - 30)
        val file = write(truncated)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(truncated, file.readBytes())
        assertNoTempFiles(file)
    }

    @Test
    fun keepsTheOriginalWhenABoxSizeIsBogus() {
        val (complete, _) = moovAtEnd()
        val bogus = complete.copyOf()
        // The free box right after ftyp claims to be 4 bytes long.
        System.arraycopy(u32(4), 0, bogus, ftyp().size, 4)
        val file = write(bogus)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(bogus, file.readBytes())
        assertNoTempFiles(file)
    }

    @Test
    fun keepsTheOriginalWhenAChunkTableOverrunsItsBox() {
        val head = ftyp()
        val mdat = box("mdat", media(40))
        val start = (head.size + 8).toLong()
        // stco claims 1000 entries but carries one.
        val brokenStco = box("stco", u32(0), u32(1000), u32(start))
        val original = head + mdat + moov(trak(brokenStco))
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(original, file.readBytes())
        assertNoTempFiles(file)
    }

    @Test
    fun keepsTheOriginalWithoutAMoov() {
        val original = ftyp() + box("mdat", media(40))
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(original, file.readBytes())
    }

    @Test
    fun keepsTheOriginalForANonMp4File() {
        val original = "definitely not an mp4 file".toByteArray()
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(original, file.readBytes())
        assertNoTempFiles(file)
    }

    @Test
    fun keepsTheOriginalForAMissingFile() {
        val outcome = Mp4Faststart.moveMoovToFront(File(tmp.root, "missing.mp4"))

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertFalse(File(tmp.root, "missing.mp4").exists())
    }

    @Test
    fun reportsA32BitOverflowInsteadOfWrapping() {
        val moovBox = moov(trak(stco(listOf(0xFFFFFF00L))))

        val fits = Mp4Faststart.relocateChunkOffsets(moovBox.copyOf()) { it + 0xFF }
        val overflows = Mp4Faststart.relocateChunkOffsets(moovBox.copyOf()) { it + 0x100 }

        assertTrue(fits)
        assertFalse(overflows)
    }

    @Test
    fun keepsTheOriginalWhenMoovNestsAbsurdlyDeep() {
        val head = ftyp()
        val mdat = box("mdat", media(40))
        var nested = stco(listOf((head.size + 8).toLong()))
        repeat(1_000) { nested = box("trak", nested) }
        val original = head + mdat + box("moov", nested)
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(original, file.readBytes())
    }

    @Test
    fun co64TablesTakeOffsetsPast4GiB() {
        val moovBox = moov(trak(co64(listOf(0xFFFFFF00L))))

        assertTrue(Mp4Faststart.relocateChunkOffsets(moovBox) { it + 0x1000 })

        val shifted = (readU32(moovBox, moovBox.size - 8) shl 32) or readU32(moovBox, moovBox.size - 4)
        assertEquals(0xFFFFFF00L + 0x1000, shifted)
    }

    @Test
    fun keepsTheOriginalWhenAChunkOffsetPointsPastTheEnd() {
        val head = ftyp()
        val mdat = box("mdat", media(40))
        val original = head + mdat + moov(trak(stco(listOf(0xFFFFFFF0L))))
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(original, file.readBytes())
        assertNoTempFiles(file)
    }

    @Test
    fun keepsTheOriginalWhenAChunkOffsetPointsIntoMoov() {
        val head = ftyp()
        val mdat = box("mdat", media(40))
        val moovStart = (head.size + mdat.size).toLong()
        val original = head + mdat + moov(trak(stco(listOf(moovStart + 12))))
        val file = write(original)

        val outcome = Mp4Faststart.moveMoovToFront(file)

        assertTrue(outcome is Mp4Faststart.Outcome.Skipped)
        assertArrayEquals(original, file.readBytes())
    }

    @Test
    fun onlyShiftsChunksThatSatBeforeTheOldMoov() {
        // ftyp + mdat + moov + mdat: media after moov doesn't move, because
        // moov leaves from just before it.
        val head = ftyp()
        val first = box("mdat", media(50))
        val firstStart = (head.size + 8).toLong()
        val probe = moov(trak(stco(listOf(0L, 0L))))
        val secondStart = (head.size + first.size + probe.size + 8).toLong()
        val moovBox = moov(trak(stco(listOf(firstStart, secondStart))))
        val original = head + first + moovBox + box("mdat", media(30))
        val file = write(original)

        assertEquals(Mp4Faststart.Outcome.Relocated, Mp4Faststart.moveMoovToFront(file))

        val out = file.readBytes()
        assertEquals(listOf("ftyp", "moov", "mdat", "mdat"), topLevel(out).map { it.type })
        assertEquals(listOf(firstStart + moovBox.size, secondStart), chunkOffsets(out))
    }
}
