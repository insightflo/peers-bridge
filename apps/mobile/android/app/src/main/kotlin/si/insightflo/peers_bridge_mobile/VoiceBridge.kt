package si.insightflo.peers_bridge_mobile

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import java.io.File
import si.insightflo.peers_bridge_mobile.stt.LocalSttBridge
import java.util.Locale

/**
 * Native Android voice engine for peers-bridge:
 * 1) Built-in device STT via system speech sheet (`ACTION_RECOGNIZE_SPEECH`)
 *    with inline [SpeechRecognizer] fallback (zero external deps, free).
 * 2) Direct Cloud STT recording via native [MediaRecorder] (AAC 16kHz mono),
 *    proxied by the user's hub to Deepgram Nova-3 / Groq / OpenAI Whisper.
 * 3) Built-in device TTS via [TextToSpeech] for reading messages aloud.
 */
class VoiceBridge(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    companion object {
        const val REQ_RECORD_AUDIO = 4205
        const val REQ_SYSTEM_SPEECH = 4206
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var speechRecognizer: SpeechRecognizer? = null
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var pendingSpeakText: String? = null
    private var pendingSpeakLang: String = "ko"
    private var pendingPermissionAction: (() -> Unit)? = null
    private var pendingPermissionCallback: ((Boolean) -> Unit)? = null
    @Volatile private var activeEngine: String? = null
    private var deviceLastPartial: String = ""
    private var deviceEmittedFinal: Boolean = false
    private var deviceFinishing: Boolean = false
    private var finishTimeoutRunnable: Runnable? = null
    private var mediaRecorder: MediaRecorder? = null
    private var recordedAudioFile: File? = null
    private var mediaPlayer: MediaPlayer? = null
    private var playingAudioFile: File? = null
    private var localSttBridge: LocalSttBridge? = null

    private fun extractRecognitionText(bundle: Bundle?): String {
        if (bundle == null) return ""
        val primary = bundle.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
            ?.firstOrNull()
            ?.trim()
            .orEmpty()
        val unstable = bundle.getStringArrayList("android.speech.extra.UNSTABLE_TEXT")
            ?.firstOrNull()
            ?.trim()
            .orEmpty()
        return when {
            primary.isNotEmpty() && unstable.isNotEmpty() && !primary.endsWith(unstable) -> "$primary $unstable".trim()
            primary.isNotEmpty() -> primary
            else -> unstable
        }
    }

    private fun cancelPendingTimers() {
        finishTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        finishTimeoutRunnable = null
    }

    private fun emit(method: String, args: Map<String, Any?>) {
        mainHandler.post {
            try {
                channel.invokeMethod(method, args)
            } catch (_: Throwable) {
            }
        }
    }

    private fun ensureRecordAudioPermission(onGranted: () -> Unit) {
        val granted = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (granted) {
            onGranted()
            return
        }
        pendingPermissionAction = onGranted
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.RECORD_AUDIO),
            REQ_RECORD_AUDIO,
        )
    }

    fun attachLocalSttBridge(bridge: LocalSttBridge) {
        localSttBridge = bridge
    }

    internal fun withRecordAudioPermission(onGranted: () -> Unit) {
        ensureRecordAudioPermission(onGranted)
    }

    internal fun activateLocalEngine() {
        stopSttInternal(emitIdle = false, forceCancel = true)
        activeEngine = "local"
    }

    internal fun deactivateLocalEngine() {
        if (activeEngine == "local") {
            activeEngine = null
        }
    }

    fun requestMicPermission(onResult: (Boolean) -> Unit) {
        mainHandler.post {
            val granted = ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.RECORD_AUDIO,
            ) == PackageManager.PERMISSION_GRANTED
            if (granted) {
                onResult(true)
                return@post
            }
            pendingPermissionCallback?.invoke(false)
            pendingPermissionCallback = onResult
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQ_RECORD_AUDIO,
            )
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_RECORD_AUDIO) return false
        val action = pendingPermissionAction
        pendingPermissionAction = null
        val cb = pendingPermissionCallback
        pendingPermissionCallback = null
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        cb?.invoke(granted)
        if (granted) {
            action?.invoke()
        } else if (action != null) {
            emit("onVoiceError", mapOf("message" to "마이크 권한이 필요합니다. 설정에서 마이크 권한을 허용해 주세요."))
            emit("onVoiceState", mapOf("state" to "idle", "engine" to (activeEngine ?: "device")))
        }
        return true
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQ_SYSTEM_SPEECH) return false
        activeEngine = null
        if (resultCode == Activity.RESULT_OK) {
            val text = data?.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                ?.firstOrNull()
                ?.trim()
                .orEmpty()
            if (text.isNotEmpty()) {
                emit(
                    "onVoiceTranscript",
                    mapOf("text" to text, "isFinal" to true, "engine" to "device"),
                )
            } else {
                emit(
                    "onVoiceError",
                    mapOf("message" to "음성이 인식되지 않았습니다. 다시 말씀해 주세요."),
                )
            }
        }
        emit("onVoiceState", mapOf("state" to "idle", "engine" to "device"))
        return true
    }

    @Suppress("DEPRECATION")
    fun startDeviceStt(language: String) {
        mainHandler.post {
            ensureRecordAudioPermission {
                stopSttInternal(emitIdle = false, forceCancel = true)
                val isEnglish = language.lowercase(Locale.US).startsWith("en")
                val localeTag = if (isEnglish) "en-US" else "ko-KR"

                // Prefer inline SpeechRecognizer so dictation stays inside the chat
                // composer bar without popping up Android's full-screen Google dialog.
                if (SpeechRecognizer.isRecognitionAvailable(activity)) {
                    try {
                        activeEngine = "device"
                        deviceLastPartial = ""
                        deviceEmittedFinal = false
                        deviceFinishing = false
                        val recognizer = SpeechRecognizer.createSpeechRecognizer(activity)
                        speechRecognizer = recognizer
                        recognizer.setRecognitionListener(object : RecognitionListener {
                            override fun onReadyForSpeech(params: Bundle?) {
                                emit(
                                    "onVoiceState",
                                    mapOf(
                                        "state" to "listening",
                                        "engine" to "device",
                                        "message" to if (isEnglish) "Listening · Device STT (tap Done)" else "듣는 중 · 디바이스 기본 (입력창 확인 후 전송)",
                                    ),
                                )
                            }

                            override fun onBeginningOfSpeech() {}
                            override fun onRmsChanged(rmsdB: Float) {}
                            override fun onBufferReceived(buffer: ByteArray?) {}

                            override fun onEndOfSpeech() {
                                if (activeEngine == "device" && !deviceEmittedFinal) {
                                    emit(
                                        "onVoiceState",
                                        mapOf(
                                            "state" to "listening",
                                            "engine" to "device",
                                            "message" to "음성 인식 결과 정리 중…",
                                        ),
                                    )
                                }
                            }

                            override fun onError(error: Int) {
                                val fallbackPartial = deviceLastPartial.trim()
                                if (!deviceEmittedFinal && fallbackPartial.isNotEmpty()) {
                                    deviceEmittedFinal = true
                                    emit(
                                        "onVoiceTranscript",
                                        mapOf("text" to fallbackPartial, "isFinal" to true, "engine" to "device"),
                                    )
                                }
                                val hadText = deviceEmittedFinal
                                val msg = when (error) {
                                    SpeechRecognizer.ERROR_NO_MATCH,
                                    SpeechRecognizer.ERROR_SPEECH_TIMEOUT ->
                                        if (hadText) "" else "음성이 인식되지 않았습니다. 마이크를 다시 눌러 말씀해 주세요."
                                    SpeechRecognizer.ERROR_CLIENT -> ""
                                    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "마이크 권한이 필요합니다."
                                    SpeechRecognizer.ERROR_AUDIO -> "마이크 오디오 입력 오류"
                                    SpeechRecognizer.ERROR_NETWORK,
                                    SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "음성 인식 네트워크 오류"
                                    else -> if (hadText) "" else "음성 인식 오류 (코드 $error)"
                                }
                                stopSttInternal(emitIdle = true, forceCancel = true)
                                if (msg.isNotEmpty()) {
                                    emit("onVoiceError", mapOf("message" to msg))
                                }
                            }

                            override fun onResults(results: Bundle?) {
                                val text = extractRecognitionText(results).ifEmpty { deviceLastPartial.trim() }
                                if (text.isNotEmpty() && !deviceEmittedFinal) {
                                    deviceEmittedFinal = true
                                    emit(
                                        "onVoiceTranscript",
                                        mapOf("text" to text, "isFinal" to true, "engine" to "device"),
                                    )
                                }
                                stopSttInternal(emitIdle = true, forceCancel = true)
                            }

                            override fun onPartialResults(partialResults: Bundle?) {
                                val text = extractRecognitionText(partialResults)
                                if (text.isNotEmpty()) {
                                    deviceLastPartial = text
                                    emit(
                                        "onVoiceTranscript",
                                        mapOf("text" to text, "isFinal" to false, "engine" to "device"),
                                    )
                                }
                            }

                            override fun onEvent(eventType: Int, params: Bundle?) {}
                        })

                        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                            putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, activity.packageName)
                            putExtra(RecognizerIntent.EXTRA_LANGUAGE, localeTag)
                            putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, localeTag)
                            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 2200L)
                            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 1800L)
                        }
                        emit(
                            "onVoiceState",
                            mapOf(
                                "state" to "connecting",
                                "engine" to "device",
                                "message" to "마이크 준비 중…",
                            ),
                        )
                        recognizer.startListening(intent)
                        return@ensureRecordAudioPermission
                    } catch (_: Throwable) {
                        stopSttInternal(emitIdle = false, forceCancel = true)
                    }
                }

                // Fallback only when inline SpeechRecognizer is unavailable on this device.
                val sysIntent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE, localeTag)
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, localeTag)
                    putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, activity.packageName)
                    putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                    putExtra(
                        RecognizerIntent.EXTRA_PROMPT,
                        if (isEnglish) "Speak your message…" else "보낼 내용을 말씀하세요…",
                    )
                }
                try {
                    activeEngine = "device"
                    emit(
                        "onVoiceState",
                        mapOf(
                            "state" to "listening",
                            "engine" to "device",
                            "message" to if (isEnglish) "Listening via system speech…" else "시스템 음성 입력 실행 중…",
                        ),
                    )
                    activity.startActivityForResult(sysIntent, REQ_SYSTEM_SPEECH)
                } catch (_: Throwable) {
                    activeEngine = null
                    emit(
                        "onVoiceError",
                        mapOf("message" to "이 기기에서 기본 음성 인식 서비스를 찾을 수 없습니다. 음성 설정에서 Deepgram/Groq API 키를 입력해 주세요."),
                    )
                    emit("onVoiceState", mapOf("state" to "idle", "engine" to "device"))
                }
            }
        }
    }

    fun stopStt() {
        mainHandler.post { stopSttInternal(emitIdle = true, forceCancel = false) }
    }

    private fun stopSttInternal(emitIdle: Boolean, forceCancel: Boolean = true) {
        cancelPendingTimers()

        val rec = speechRecognizer
        if (!forceCancel && activeEngine == "device" && rec != null) {
            if (!deviceFinishing) {
                deviceFinishing = true
                try {
                    rec.stopListening()
                } catch (_: Throwable) {
                    stopSttInternal(emitIdle = emitIdle, forceCancel = true)
                    return
                }
                val timeoutTask = Runnable {
                    val partial = deviceLastPartial.trim()
                    if (!deviceEmittedFinal && partial.isNotEmpty()) {
                        deviceEmittedFinal = true
                        emit(
                            "onVoiceTranscript",
                            mapOf("text" to partial, "isFinal" to true, "engine" to "device"),
                        )
                    }
                    stopSttInternal(emitIdle = emitIdle, forceCancel = true)
                }
                finishTimeoutRunnable = timeoutTask
                mainHandler.postDelayed(timeoutTask, 2500L)
            }
            return
        }

        val localWasActive = activeEngine == "local" || localSttBridge?.isActive() == true
        if (localWasActive) {
            localSttBridge?.abort()
            if (activeEngine == "local") {
                activeEngine = null
            }
        }

        val prevEngine = if (localWasActive) "local" else activeEngine ?: "device"
        activeEngine = null
        deviceFinishing = false
        deviceLastPartial = ""
        deviceEmittedFinal = false

        rec?.let {
            try {
                it.stopListening()
                it.cancel()
                it.destroy()
            } catch (_: Throwable) {
            }
        }
        speechRecognizer = null

        releaseMediaRecorder(deleteFile = forceCancel)

        if (emitIdle) {
            emit("onVoiceState", mapOf("state" to "idle", "engine" to prevEngine))
        }
    }

    private fun releaseMediaRecorder(deleteFile: Boolean) {
        val mr = mediaRecorder
        mediaRecorder = null
        if (mr != null) {
            try {
                mr.stop()
            } catch (_: Throwable) {
            }
            try {
                mr.reset()
                mr.release()
            } catch (_: Throwable) {
            }
        }
        if (deleteFile) {
            try {
                recordedAudioFile?.delete()
            } catch (_: Throwable) {
            }
            recordedAudioFile = null
        }
    }

    @Suppress("DEPRECATION")
    fun startAudioRecording() {
        mainHandler.post {
            ensureRecordAudioPermission {
                stopSttInternal(emitIdle = false, forceCancel = true)
                val outFile = File(activity.cacheDir, "peers_voice_rec_${System.currentTimeMillis()}.m4a")
                try {
                    val mr = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        MediaRecorder(activity)
                    } else {
                        MediaRecorder()
                    }
                    mr.setAudioSource(MediaRecorder.AudioSource.MIC)
                    mr.setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                    mr.setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                    mr.setAudioSamplingRate(16000)
                    mr.setAudioEncodingBitRate(64000)
                    mr.setAudioChannels(1)
                    mr.setOutputFile(outFile.absolutePath)
                    mr.prepare()
                    mr.start()
                    mediaRecorder = mr
                    recordedAudioFile = outFile
                    activeEngine = "cloud"
                    emit(
                        "onVoiceState",
                        mapOf(
                            "state" to "listening",
                            "engine" to "cloud",
                            "message" to "녹음 중… 말한 뒤 완료를 누르세요",
                        ),
                    )
                } catch (e: Throwable) {
                    releaseMediaRecorder(deleteFile = true)
                    activeEngine = null
                    emit("onVoiceError", mapOf("message" to "마이크 녹음 시작 실패: ${e.message}"))
                    emit("onVoiceState", mapOf("state" to "idle", "engine" to "cloud"))
                }
            }
        }
    }

    fun stopAudioRecording(callback: (String?) -> Unit) {
        mainHandler.post {
            val file = recordedAudioFile
            val mr = mediaRecorder
            mediaRecorder = null
            recordedAudioFile = null
            if (activeEngine == "cloud") {
                activeEngine = null
            }
            if (mr != null) {
                try {
                    mr.stop()
                } catch (_: Throwable) {
                }
                try {
                    mr.reset()
                    mr.release()
                } catch (_: Throwable) {
                }
            }
            val validPath = if (file != null && file.exists() && file.length() >= 64L) {
                file.absolutePath
            } else {
                try { file?.delete() } catch (_: Throwable) {}
                null
            }
            callback(validPath)
        }
    }

    fun speak(text: String, language: String) {
        val clean = text.replace(Regex("```[\\s\\S]*?```"), " ").replace(Regex("\\s+"), " ").trim()
        if (clean.isEmpty()) return
        mainHandler.post {
            if (tts == null) {
                pendingSpeakText = clean
                pendingSpeakLang = language
                tts = TextToSpeech(activity.applicationContext) { status ->
                    ttsReady = status == TextToSpeech.SUCCESS
                    if (ttsReady) {
                        val queued = pendingSpeakText
                        pendingSpeakText = null
                        if (queued != null) {
                            speakNow(queued, pendingSpeakLang)
                        }
                    }
                }
                return@post
            }
            if (!ttsReady) {
                pendingSpeakText = clean
                pendingSpeakLang = language
                return@post
            }
            speakNow(clean, language)
        }
    }

    private fun speakNow(clean: String, language: String) {
        val engine = tts ?: return
        val hasKorean = clean.any { it in '\uAC00'..'\uD7A3' }
        val locale = if (hasKorean || !language.lowercase(Locale.US).startsWith("en")) {
            Locale.KOREAN
        } else {
            Locale.US
        }
        try {
            engine.language = locale
            engine.speak(clean.take(1500), TextToSpeech.QUEUE_FLUSH, null, "peers-tts")
        } catch (_: Throwable) {
        }
    }

    fun stopSpeak() {
        mainHandler.post {
            pendingSpeakText = null
            try {
                tts?.stop()
            } catch (_: Throwable) {
            }
            stopAudioPlaybackInternal()
        }
    }

    private fun stopAudioPlaybackInternal() {
        val mp = mediaPlayer
        mediaPlayer = null
        if (mp != null) {
            try {
                if (mp.isPlaying) mp.stop()
            } catch (_: Throwable) {
            }
            try {
                mp.reset()
                mp.release()
            } catch (_: Throwable) {
            }
        }
        try {
            playingAudioFile?.delete()
        } catch (_: Throwable) {
        }
        playingAudioFile = null
    }

    fun playAudioFile(path: String): Boolean {
        val file = File(path)
        if (!file.exists() || file.length() == 0L) return false
        mainHandler.post {
            try {
                tts?.stop()
            } catch (_: Throwable) {
            }
            stopAudioPlaybackInternal()
            try {
                val mp = MediaPlayer()
                mp.setDataSource(file.absolutePath)
                mp.setOnCompletionListener {
                    stopAudioPlaybackInternal()
                    emit("onVoiceState", mapOf("state" to "tts_done", "engine" to "tts"))
                }
                mp.setOnErrorListener { _, _, _ ->
                    stopAudioPlaybackInternal()
                    emit("onVoiceState", mapOf("state" to "tts_done", "engine" to "tts"))
                    true
                }
                mp.prepare()
                mp.start()
                mediaPlayer = mp
                playingAudioFile = file
            } catch (e: Throwable) {
                stopAudioPlaybackInternal()
                emit("onVoiceError", mapOf("message" to "TTS 오디오 재생 실패: ${e.message}"))
                emit("onVoiceState", mapOf("state" to "tts_done", "engine" to "tts"))
            }
        }
        return true
    }

    fun dispose() {
        stopSttInternal(emitIdle = false)
        localSttBridge?.dispose()
        stopAudioPlaybackInternal()
        try {
            tts?.stop()
            tts?.shutdown()
        } catch (_: Throwable) {
        }
        tts = null
        ttsReady = false
    }
}
