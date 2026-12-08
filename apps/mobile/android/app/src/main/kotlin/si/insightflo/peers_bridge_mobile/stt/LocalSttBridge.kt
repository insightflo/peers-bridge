package si.insightflo.peers_bridge_mobile.stt

import android.app.Activity
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.lang.ref.WeakReference
import si.insightflo.peers_bridge_mobile.VoiceBridge

class LocalSttBridge(
    private val activity: Activity,
    private val channel: MethodChannel,
    private val voiceBridge: VoiceBridge,
) {
    private enum class State {
        IDLE,
        LISTENING,
        PROCESSING,
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val modelStore = ModelStore(activity.applicationContext)
    private val modelProgressDispatcher = ProgressDispatcher(this)
    private val stateLock = Any()
    private val sessionLock = Any()

    private var state = State.IDLE
    private var recorder: PcmRecorder? = null
    private var session: CohereNanoSession? = null
    private var lifecycleGeneration = 0
    private var currentLanguage: String? = "auto"
    private var currentMode: String? = "verbatim"

    fun localModelStatus(): Map<String, Any?> = modelStore.status()

    fun downloadLocalModel(): Boolean {
        closeSession()
        return modelStore.download(modelProgressDispatcher)
    }

    fun cancelLocalModelDownload(): Boolean {
        modelStore.cancel()
        return true
    }

    fun deleteLocalModel(): Boolean {
        abort()
        closeSession()
        return modelStore.delete()
    }

    fun startLocalStt(language: String?, mode: String?): Boolean {
        if (!modelStore.isInstalled()) return false
        val requestToken = synchronized(stateLock) {
            lifecycleGeneration += 1
            lifecycleGeneration
        }
        voiceBridge.withRecordAudioPermission {
            val requestIsCurrent = synchronized(stateLock) {
                requestToken == lifecycleGeneration
            }
            if (!requestIsCurrent) return@withRecordAudioPermission
            if (!modelStore.isInstalled()) {
                emitError("local_model_not_installed")
                emitState("idle")
                return@withRecordAudioPermission
            }

            voiceBridge.activateLocalEngine()
            val captureGeneration = synchronized(stateLock) {
                lifecycleGeneration += 1
                lifecycleGeneration
            }
            val captureRecorder = PcmRecorder(
                onAutoStop = { pcm -> processCapturedPcm(pcm, captureGeneration) },
            )
            synchronized(stateLock) {
                recorder = captureRecorder
                state = State.LISTENING
                currentLanguage = language
                currentMode = mode
            }
            if (!captureRecorder.start()) {
                synchronized(stateLock) {
                    if (recorder === captureRecorder) recorder = null
                    if (captureGeneration == lifecycleGeneration) state = State.IDLE
                }
                voiceBridge.deactivateLocalEngine()
                emitError("microphone_start_failed")
                emitState("idle")
                return@withRecordAudioPermission
            }
            emitState(
                "listening",
                if (language.orEmpty().lowercase().startsWith("en")) {
                    "Listening · on-device Cohere Nano"
                } else {
                    "듣는 중 · 온디바이스 Cohere Nano"
                },
            )
        }
        return true
    }

    fun stopLocalStt(): Boolean {
        val activeRecorder = synchronized(stateLock) {
            if (state != State.LISTENING) null else recorder
        } ?: return true
        val captureGeneration = synchronized(stateLock) { lifecycleGeneration }
        val pcm = activeRecorder.stopAndFlush()
        if (pcm.isNotEmpty()) {
            processCapturedPcm(pcm, captureGeneration)
        } else {
            val stillListening = synchronized(stateLock) {
                state == State.LISTENING && captureGeneration == lifecycleGeneration
            }
            if (stillListening) {
                synchronized(stateLock) { state = State.IDLE }
                voiceBridge.deactivateLocalEngine()
                emitError("no_speech_detected")
                emitState("idle")
            }
        }
        return true
    }

    fun abort() {
        val activeRecorder: PcmRecorder?
        val wasProcessing: Boolean
        synchronized(stateLock) {
            lifecycleGeneration += 1
            activeRecorder = recorder
            recorder = null
            wasProcessing = state == State.PROCESSING
            state = State.IDLE
        }
        activeRecorder?.abort()
        if (wasProcessing) closeSession()
        voiceBridge.deactivateLocalEngine()
    }

    fun dispose() {
        modelProgressDispatcher.detach()
        modelStore.cancel()
        abort()
        closeSession()
    }

    fun isActive(): Boolean {
        return synchronized(stateLock) { state != State.IDLE }
    }

    private fun processCapturedPcm(pcm: FloatArray, captureGeneration: Int) {
        val shouldProcess = synchronized(stateLock) {
            if (captureGeneration == lifecycleGeneration && state == State.LISTENING) {
                state = State.PROCESSING
                recorder = null
                true
            } else {
                false
            }
        }
        if (!shouldProcess) return
        if (pcm.size < 320) {
            completeProcessing("", "audio_too_short", captureGeneration)
            return
        }
        emitState("processing")

        val language: String?
        val mode: String?
        synchronized(stateLock) {
            language = currentLanguage
            mode = currentMode
        }
        try {
            val activeSession = obtainSession()
            activeSession.transcribeAsync(
                pcm = pcm,
                language = language,
                mode = mode,
                onResult = { text -> completeProcessing(text, null, captureGeneration) },
                onError = { error -> completeProcessing("", error, captureGeneration) },
            )
        } catch (error: Throwable) {
            completeProcessing("", error.message ?: error.javaClass.simpleName, captureGeneration)
        }
    }

    private fun completeProcessing(text: String, error: String?, captureGeneration: Int) {
        val isCurrent = synchronized(stateLock) {
            if (captureGeneration == lifecycleGeneration && state == State.PROCESSING) {
                state = State.IDLE
                true
            } else {
                false
            }
        }
        if (!isCurrent) return
        if (error != null) {
            emitError(error)
        } else {
            emitVoice(
                "onVoiceTranscript",
                mapOf(
                    "engine" to "local",
                    "text" to text,
                    "isFinal" to true,
                ),
            )
        }
        emitState("idle")
        voiceBridge.deactivateLocalEngine()
    }

    private fun obtainSession(): CohereNanoSession {
        synchronized(sessionLock) {
            session?.let { return it }
            val created = CohereNanoSession(modelStore.modelDir)
            session = created
            return created
        }
    }

    private fun closeSession() {
        val old = synchronized(sessionLock) {
            val value = session
            session = null
            value
        }
        old?.close()
    }

    private fun emitState(state: String, message: String? = null) {
        val payload = LinkedHashMap<String, Any?>()
        payload["engine"] = "local"
        payload["state"] = state
        if (message != null) payload["message"] = message
        emitVoice("onVoiceState", payload)
    }

    private fun emitError(error: String) {
        emitVoice(
            "onVoiceError",
            mapOf(
                "engine" to "local",
                "error" to error,
                "message" to error,
            ),
        )
    }

    private fun emitVoice(method: String, args: Map<String, Any?>) {
        mainHandler.post {
            try {
                channel.invokeMethod(method, args)
            } catch (_: Throwable) {
            }
        }
    }

    private class ProgressDispatcher(
        bridge: LocalSttBridge,
    ) : (Map<String, Any?>) -> Unit {
        private val bridgeReference = WeakReference(bridge)
        @Volatile private var attached = true

        override fun invoke(status: Map<String, Any?>) {
            if (!attached) return
            bridgeReference.get()?.emitVoice("onLocalModelProgress", status)
        }

        fun detach() {
            attached = false
            bridgeReference.clear()
        }
    }
}
