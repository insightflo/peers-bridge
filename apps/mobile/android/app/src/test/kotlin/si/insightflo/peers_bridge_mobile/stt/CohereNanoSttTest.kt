package si.insightflo.peers_bridge_mobile.stt

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.security.MessageDigest
import java.util.zip.GZIPOutputStream
import kotlin.math.abs
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class CohereNanoSttTest {
    @Rule
    @JvmField
    val temporaryFolder = TemporaryFolder()

    @Test
    fun `byte shuffle gzip restore verifies sha256`() {
        val original = ByteArray(1027) { ((it * 37) + 11).toByte() }
        val packed = shuffleLikeOnnxBundle(original)
        val compressed = gzip(packed)
        val output = ByteArrayOutputStream()

        val result = ModelStore.unpackByteShuffleGzip(
            input = ByteArrayInputStream(compressed),
            output = output,
            expectedBytes = original.size.toLong(),
            blockBytes = original.size,
        )

        assertEquals(original.size.toLong(), result.bytes)
        assertEquals(sha256(original), result.sha256)
        assertTrue(original.contentEquals(output.toByteArray()))
    }

    @Test
    fun `byte shuffle gzip rejects truncated input`() {
        val original = ByteArray(512) { it.toByte() }
        val compressed = gzip(shuffleLikeOnnxBundle(original))
        val truncated = compressed.copyOf(compressed.size - 3)
        try {
            ModelStore.unpackByteShuffleGzip(
                input = ByteArrayInputStream(truncated),
                output = ByteArrayOutputStream(),
                expectedBytes = original.size.toLong(),
                blockBytes = original.size,
            )
            fail("truncated packed input must be rejected")
        } catch (_: Exception) {
        }
    }

    @Test
    fun `restore packed file rejects corrupt checksum and removes target`() {
        val original = ByteArray(256) { (255 - it).toByte() }
        val compressed = gzip(shuffleLikeOnnxBundle(original))
        val source = temporaryFolder.newFile("model.onnx.data.bsgz")
        source.writeBytes(compressed)
        val target = temporaryFolder.newFile("model.onnx.data")
        target.delete()
        try {
            ModelStore.restorePackedFile(
                source = source,
                target = target,
                encoding = "byte-shuffle-gzip-v1",
                expectedBytes = original.size.toLong(),
                expectedSha256 = "00".repeat(32),
                blockBytes = original.size,
            )
            fail("corrupt checksum must be rejected")
        } catch (_: IOException) {
        }
        assertFalse(target.exists())
    }

    @Test
    fun `bundle path validation rejects traversal and absolute paths`() {
        ModelStore.validateBundlePath("encoder/model.onnx")
        assertPathRejected("../encoder/model.onnx")
        assertPathRejected("encoder/../model.onnx")
        assertPathRejected("/tmp/model.onnx")
        assertPathRejected("encoder\\..\\model.onnx")
    }

    @Test
    fun `model store staging cleanup removes stale generations and preserves current generation`() {
        val root = temporaryFolder.newFolder("models")
        val store = ModelStore(root)
        val legacyStaging = File(root, ".${ModelStore.MODEL_ID}.download")
        val staleGeneration = store.stagingDirForGeneration(41)
        val currentGeneration = store.stagingDirForGeneration(42)
        File(legacyStaging, "unpacked/encoder").mkdirs()
        File(legacyStaging, "config.json").writeText("{}")
        File(staleGeneration, "unpacked").mkdirs()
        File(staleGeneration, "unpacked/stale.bin").writeBytes(ByteArray(32) { it.toByte() })
        File(currentGeneration, "unpacked").mkdirs()
        File(currentGeneration, "unpacked/current.bin").writeBytes(ByteArray(16) { it.toByte() })
        val unrelated = File(root, "unrelated.txt")
        unrelated.writeText("keep")

        assertTrue(store.cleanupStagingDirectories(except = currentGeneration))

        assertFalse(legacyStaging.exists())
        assertFalse(staleGeneration.exists())
        assertTrue(currentGeneration.isDirectory)
        assertTrue(File(currentGeneration, "unpacked/current.bin").isFile)
        assertTrue(unrelated.isFile)
    }

    @Test
    fun `model store cancel invalidates older download generation and staging is generation scoped`() {
        val root = temporaryFolder.newFolder("models")
        val store = ModelStore(root)
        val initialGeneration = store.currentDownloadGeneration()
        assertTrue(store.isDownloadGenerationCurrent(initialGeneration))

        store.cancel()

        val nextGeneration = store.currentDownloadGeneration()
        assertTrue(nextGeneration > initialGeneration)
        assertFalse(store.isDownloadGenerationCurrent(initialGeneration))
        assertTrue(store.isDownloadGenerationCurrent(nextGeneration))
        assertNotEquals(
            store.stagingDirForGeneration(initialGeneration).absolutePath,
            store.stagingDirForGeneration(nextGeneration).absolutePath,
        )
    }

    @Test
    fun `fft radix2 computes expected spectrum for constant input`() {
        val real = FloatArray(512) { 1f }
        val imag = FloatArray(512)
        MelFrontend.fftRadix2(real, imag)
        assertEquals(512f, real[0], 0.01f)
        assertEquals(0f, imag[0], 0.01f)
        for (i in 1 until 512) {
            assertEquals(0f, real[i], 0.01f)
            assertEquals(0f, imag[i], 0.01f)
        }
    }

    @Test
    fun `mel frontend emits finite normalized features with expected shape`() {
        val frontend = MelFrontend(
            tables = makeFrontendTables(),
            dither = 0f,
            preemphasis = 0f,
        )
        val audio = FloatArray(16000) { sin(2.0 * Math.PI * 440.0 * it / 16000.0).toFloat() }
        val features = frontend.extractFeatures(audio)

        assertEquals(100, features.validFrames)
        assertEquals(101, features.frames)
        assertEquals(128, features.featureBins)
        assertEquals(101 * 128, features.data.size)
        assertTrue(features.data.all { it.isFinite() })
        for (bin in 0 until 128) {
            assertEquals(0f, features.data[100 * 128 + bin], 0.0001f)
        }
        assertTrue(features.attentionMask.take(100).all { it })
        assertFalse(features.attentionMask[100])
    }

    @Test
    fun `energy chunking chooses low energy boundary and covers all audio`() {
        val frontend = MelFrontend(
            tables = makeFrontendTables(),
            dither = 0f,
            preemphasis = 0f,
            maxChunkSamples = 1000,
            boundarySearchSamples = 300,
            energyWindowSamples = 100,
        )
        val audio = FloatArray(1500) { 0.8f }
        for (i in 800 until 900) audio[i] = 0f
        val ranges = frontend.chunkRanges(audio)

        assertEquals(2, ranges.size)
        assertTrue(intArrayOf(0, 800).contentEquals(ranges[0]))
        assertTrue(intArrayOf(800, 1500).contentEquals(ranges[1]))
    }

    @Test
    fun `bpe tokenizer decodes korean byte fallback`() {
        val tokenizer = BpeTokenizer(makeTokenizerJson())
        assertEquals("안", tokenizer.decode(listOf(10, 11, 12)))
    }

    @Test
    fun `bpe tokenizer replaces sentencepiece space strips one leading space and skips specials`() {
        val tokenizer = BpeTokenizer(makeTokenizerJson())
        assertEquals("hello world", tokenizer.decode(listOf(0, 5, 6, 999999)))
    }

    private fun assertPathRejected(path: String) {
        try {
            ModelStore.validateBundlePath(path)
            fail("path should be rejected: $path")
        } catch (_: IOException) {
        }
    }

    private fun shuffleLikeOnnxBundle(original: ByteArray): ByteArray {
        val packed = ByteArray(original.size)
        val aligned = (original.size / 4) * 4
        val quarter = aligned / 4
        for (i in 0 until quarter) {
            for (j in 0..3) {
                packed[j * quarter + i] = original[i * 4 + j]
            }
        }
        if (aligned < original.size) {
            System.arraycopy(original, aligned, packed, aligned, original.size - aligned)
        }
        return packed
    }

    private fun gzip(bytes: ByteArray): ByteArray {
        val output = ByteArrayOutputStream()
        GZIPOutputStream(output).use { gzip -> gzip.write(bytes) }
        return output.toByteArray()
    }

    private fun sha256(bytes: ByteArray): String {
        return MessageDigest.getInstance("SHA-256")
            .digest(bytes)
            .joinToString("") { "%02x".format(it) }
    }

    private fun makeFrontendTables(): FloatArray {
        val windowSize = 400
        val featureBins = 128
        val fftBins = 257
        val tables = FloatArray(windowSize + featureBins * fftBins)
        for (i in 0 until windowSize) tables[i] = 1f
        for (bin in 0 until featureBins) {
            tables[windowSize + bin * fftBins + bin] = 1f
        }
        return tables
    }

    private fun makeTokenizerJson(): String {
        return """
            {
              "added_tokens": [
                {"id": 0, "content": "<unk>", "special": true},
                {"id": 1, "content": "<|nospeech|>", "special": true}
              ],
              "model": {
                "type": "BPE",
                "vocab": {
                  "<unk>": 0,
                  "<|nospeech|>": 1,
                  "▁hello": 5,
                  "▁world": 6,
                  "<0xEC>": 10,
                  "<0x95>": 11,
                  "<0x88>": 12
                },
                "merges": []
              }
            }
        """.trimIndent()
    }
}
