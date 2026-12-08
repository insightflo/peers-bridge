package si.insightflo.peers_bridge_mobile.stt

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.cos
import kotlin.math.ln
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.random.Random

class MelFrontend(
    tables: FloatArray,
    val sampleRate: Int = 16000,
    val featureBins: Int = 128,
    val fftSize: Int = 512,
    val windowSize: Int = 400,
    val hopSize: Int = 160,
    val dither: Float = 1e-5f,
    val preemphasis: Float = 0.97f,
    val maxChunkSamples: Int = 560000,
    val boundarySearchSamples: Int = 80000,
    val energyWindowSamples: Int = 1600,
) {
    constructor(frontendBytes: ByteArray) : this(readLittleEndianFloats(frontendBytes))

    data class Features(
        val data: FloatArray,
        val frames: Int,
        val validFrames: Int,
        val featureBins: Int,
        val attentionMask: BooleanArray,
    ) {
        val shape: LongArray
            get() = longArrayOf(1L, frames.toLong(), featureBins.toLong())
    }

    private val fftBins = fftSize / 2 + 1
    private val window = FloatArray(fftSize)
    private val mel = Array(featureBins) { FloatArray(fftBins) }

    init {
        require(fftSize > 0 && (fftSize and (fftSize - 1)) == 0) { "fftSize must be a power of two" }
        require(windowSize in 1..fftSize) { "windowSize must fit inside fftSize" }
        require(hopSize > 0) { "hopSize must be positive" }
        val expected = windowSize + featureBins * fftBins
        require(tables.size >= expected) { "frontend table too small: ${tables.size} < $expected" }
        val padLeft = (fftSize - windowSize) / 2
        for (i in 0 until windowSize) {
            window[padLeft + i] = tables[i]
        }
        for (bin in 0 until featureBins) {
            val rowOffset = windowSize + bin * fftBins
            for (frequency in 0 until fftBins) {
                mel[bin][frequency] = tables[rowOffset + frequency]
            }
        }
    }

    fun extractFeatures(audio: FloatArray): Features {
        val count = audio.size
        val validFrames = count / hopSize
        require(validFrames >= 2) { "Audio must contain at least two feature frames (20 ms)." }
        require(audio.all { it.isFinite() }) { "Audio contains non-finite samples" }

        val random = java.util.Random(count.toLong())
        val dithered = FloatArray(count)
        for (i in 0 until count) {
            dithered[i] = audio[i] + dither * random.nextGaussian().toFloat()
        }
        val emphasized = FloatArray(count)
        emphasized[0] = dithered[0]
        for (i in 1 until count) {
            emphasized[i] = dithered[i] - preemphasis * dithered[i - 1]
        }

        val frames = 1 + count / hopSize
        val pad = fftSize / 2
        val power = FloatArray(fftBins)
        val values = FloatArray(frames * featureBins)
        val real = FloatArray(fftSize)
        val imag = FloatArray(fftSize)

        for (frame in 0 until frames) {
            val frameStart = frame * hopSize
            for (i in 0 until fftSize) {
                val inputIndex = frameStart + i - pad
                val sample = if (inputIndex in 0 until count) emphasized[inputIndex] else 0f
                real[i] = sample * window[i]
                imag[i] = 0f
            }
            fftRadix2(real, imag)
            for (frequency in 0 until fftBins) {
                power[frequency] = real[frequency] * real[frequency] + imag[frequency] * imag[frequency]
            }
            val rowBase = frame * featureBins
            for (bin in 0 until featureBins) {
                val row = mel[bin]
                var sum = 0f
                for (frequency in 0 until fftBins) {
                    sum += row[frequency] * power[frequency]
                }
                values[rowBase + bin] = ln(sum + TWO_TO_MINUS_24)
            }
        }

        val mask = BooleanArray(frames) { it < validFrames }
        for (bin in 0 until featureBins) {
            var sum = 0f
            for (frame in 0 until validFrames) {
                sum += values[frame * featureBins + bin]
            }
            val mean = sum / validFrames
            var varianceSum = 0f
            for (frame in 0 until validFrames) {
                val delta = values[frame * featureBins + bin] - mean
                varianceSum += delta * delta
            }
            val variance = varianceSum / (validFrames - 1)
            val inverseScale = 1f / (sqrt(variance) + 1e-5f)
            for (frame in 0 until frames) {
                val index = frame * featureBins + bin
                values[index] = if (mask[frame]) (values[index] - mean) * inverseScale else 0f
            }
        }

        return Features(
            data = values,
            frames = frames,
            validFrames = validFrames,
            featureBins = featureBins,
            attentionMask = mask,
        )
    }

    fun chunkRanges(audio: FloatArray): List<IntArray> {
        val ranges = ArrayList<IntArray>()
        var start = 0
        while (start < audio.size) {
            var end = min(start + maxChunkSamples, audio.size)
            if (end < audio.size) {
                val searchStart = maxOf(start, end - boundarySearchSamples)
                var bestEnd = (searchStart + end) / 2
                var bestEnergy = Double.MAX_VALUE
                var offset = searchStart
                while (offset < end - energyWindowSamples) {
                    var energy = 0.0
                    val stop = min(offset + energyWindowSamples, audio.size)
                    for (i in offset until stop) {
                        val sample = audio[i].toDouble()
                        energy += sample * sample
                    }
                    energy /= energyWindowSamples.toDouble()
                    if (energy < bestEnergy) {
                        bestEnergy = energy
                        bestEnd = offset
                    }
                    offset += energyWindowSamples
                }
                end = bestEnd
            }
            if (end <= start) {
                end = min(start + maxChunkSamples, audio.size)
            }
            ranges.add(intArrayOf(start, end))
            start = end
        }
        return ranges
    }

    companion object {
        private const val TWO_TO_MINUS_24 = 5.9604644775390625e-8f

        fun readLittleEndianFloats(bytes: ByteArray): FloatArray {
            require(bytes.size % 4 == 0) { "frontend.f32 length must be divisible by 4" }
            val buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
            val output = FloatArray(buffer.remaining())
            buffer.get(output)
            return output
        }

        internal fun fftRadix2(real: FloatArray, imag: FloatArray) {
            require(real.size == imag.size) { "real and imaginary arrays must have the same size" }
            val n = real.size
            require(n > 0 && (n and (n - 1)) == 0) { "FFT size must be a power of two" }

            var j = 0
            for (i in 1 until n) {
                var bit = n shr 1
                while ((j and bit) != 0) {
                    j = j xor bit
                    bit = bit shr 1
                }
                j = j xor bit
                if (i < j) {
                    var tmp = real[i]
                    real[i] = real[j]
                    real[j] = tmp
                    tmp = imag[i]
                    imag[i] = imag[j]
                    imag[j] = tmp
                }
            }

            var length = 2
            while (length <= n) {
                val angle = (-2.0 * Math.PI / length).toFloat()
                val stepReal = cos(angle)
                val stepImag = sin(angle)
                val half = length / 2
                var block = 0
                while (block < n) {
                    var weightReal = 1f
                    var weightImag = 0f
                    for (offset in 0 until half) {
                        val evenIndex = block + offset
                        val oddIndex = evenIndex + half
                        val oddReal = real[oddIndex] * weightReal - imag[oddIndex] * weightImag
                        val oddImag = real[oddIndex] * weightImag + imag[oddIndex] * weightReal
                        val evenReal = real[evenIndex]
                        val evenImag = imag[evenIndex]
                        real[evenIndex] = evenReal + oddReal
                        imag[evenIndex] = evenImag + oddImag
                        real[oddIndex] = evenReal - oddReal
                        imag[oddIndex] = evenImag - oddImag
                        val nextReal = weightReal * stepReal - weightImag * stepImag
                        weightImag = weightReal * stepImag + weightImag * stepReal
                        weightReal = nextReal
                    }
                    block += length
                }
                length = length shl 1
            }
        }
    }
}
