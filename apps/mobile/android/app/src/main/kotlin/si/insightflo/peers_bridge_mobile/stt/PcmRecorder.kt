package si.insightflo.peers_bridge_mobile.stt

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import kotlin.math.sqrt

class PcmRecorder(
    private val sampleRate: Int = 16000,
    private val maxSeconds: Int = 35,
    private val silenceMillis: Long = 2200L,
    private val speechRmsThreshold: Float = 0.012f,
    private val onAutoStop: ((FloatArray) -> Unit)? = null,
) {
    private enum class State {
        IDLE,
        RECORDING,
        STOPPED,
        ABORTED,
    }

    private val lock = Any()
    private val samples = FloatArray(sampleRate * maxSeconds)
    private var sampleCount = 0
    private var audioRecord: AudioRecord? = null
    private var captureThread: Thread? = null
    private var state = State.IDLE
    private var completedPcm: FloatArray? = null
    private var completedConsumed = true
    private var speechDetected = false
    private var lastSpeechNanos = 0L

    val isRecording: Boolean
        get() = synchronized(lock) { state == State.RECORDING }

    val capturedSampleCount: Int
        get() = synchronized(lock) { sampleCount }

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        synchronized(lock) {
            if (state == State.RECORDING) return true
            releaseLocked()
            sampleCount = 0
            completedPcm = null
            completedConsumed = true
            speechDetected = false
            lastSpeechNanos = 0L
            state = State.IDLE
        }

        val minBuffer = AudioRecord.getMinBufferSize(
            sampleRate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuffer <= 0) return false
        val bufferBytes = maxOf(minBuffer * 2, sampleRate * 2 / 5)
        val recorder = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_RECOGNITION,
                sampleRate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferBytes,
            )
        } catch (_: Throwable) {
            return false
        }
        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            runCatching { recorder.release() }
            return false
        }

        return try {
            recorder.startRecording()
            val worker = Thread({ captureLoop(recorder) }, "CohereNanoPcmCapture")
            synchronized(lock) {
                audioRecord = recorder
                captureThread = worker
                state = State.RECORDING
            }
            worker.start()
            true
        } catch (_: Throwable) {
            runCatching { recorder.release() }
            false
        }
    }

    fun stopAndFlush(): FloatArray {
        val direct = finishRecording(abort = false)
        if (direct != null) {
            synchronized(lock) { completedConsumed = true }
            return direct
        }
        return synchronized(lock) {
            val completed = completedPcm
            if (completed != null && !completedConsumed) {
                completedConsumed = true
                completed.copyOf()
            } else {
                FloatArray(0)
            }
        }
    }

    fun abort() {
        finishRecording(abort = true)
    }

    private fun captureLoop(recorder: AudioRecord) {
        val chunk = ShortArray(1024)
        var autoPcm: FloatArray? = null
        while (true) {
            val shouldCapture = synchronized(lock) {
                state == State.RECORDING && audioRecord === recorder
            }
            if (!shouldCapture) break
            val read = try {
                recorder.read(chunk, 0, chunk.size)
            } catch (_: Throwable) {
                -1
            }
            if (read <= 0) {
                if (read < 0) break
                continue
            }

            var squareSum = 0.0
            val stillRecording = synchronized(lock) {
                if (state != State.RECORDING) {
                    false
                } else {
                    val writable = minOf(read, samples.size - sampleCount)
                    for (i in 0 until writable) {
                        val value = chunk[i] / 32768.0f
                        samples[sampleCount + i] = value
                        squareSum += value.toDouble() * value.toDouble()
                    }
                    sampleCount += writable
                    true
                }
            }
            if (!stillRecording) break
            if (read > 0) {
                val rms = sqrt(squareSum / read.toDouble()).toFloat()
                val now = System.nanoTime()
                var shouldStop = false
                synchronized(lock) {
                    if (rms >= speechRmsThreshold) {
                        speechDetected = true
                        lastSpeechNanos = now
                    }
                    val silenceElapsedNanos = if (lastSpeechNanos == 0L) 0L else now - lastSpeechNanos
                    if ((speechDetected && silenceElapsedNanos >= silenceMillis * 1_000_000L) ||
                        sampleCount >= samples.size
                    ) {
                        shouldStop = true
                    }
                }
                if (shouldStop) {
                    autoPcm = finishRecording(abort = false)
                    break
                }
            }
        }

        val completed = autoPcm
        if (completed != null) {
            val callback = onAutoStop
            callback?.invoke(completed)
            synchronized(lock) {
                if (completedPcm === completed) completedConsumed = true
            }
        }
    }

    private fun finishRecording(abort: Boolean): FloatArray? {
        val recorder: AudioRecord?
        val worker: Thread?
        val captured: FloatArray?
        synchronized(lock) {
            if (state != State.RECORDING) {
                return null
            }
            captured = if (abort) null else samples.copyOf(sampleCount)
            completedPcm = captured
            completedConsumed = captured == null
            state = if (abort) State.ABORTED else State.STOPPED
            recorder = audioRecord
            worker = captureThread
            audioRecord = null
            captureThread = null
            sampleCount = 0
            speechDetected = false
            lastSpeechNanos = 0L
        }

        if (recorder != null) {
            runCatching { recorder.stop() }
            runCatching { recorder.release() }
        }
        if (worker != null && worker !== Thread.currentThread()) {
            runCatching { worker.join(300L) }
        }
        return captured
    }

    private fun releaseLocked() {
        val recorder = audioRecord
        val worker = captureThread
        audioRecord = null
        captureThread = null
        state = State.IDLE
        if (recorder != null) {
            runCatching { recorder.stop() }
            runCatching { recorder.release() }
        }
        if (worker != null && worker !== Thread.currentThread()) {
            runCatching { worker.join(150L) }
        }
    }
}
