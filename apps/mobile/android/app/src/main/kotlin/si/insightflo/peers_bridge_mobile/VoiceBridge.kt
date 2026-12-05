package si.insightflo.peers_bridge_mobile

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.view.View
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.PermissionRequest
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.widget.FrameLayout
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.Locale

/**
 * Native Android voice engine for peers-bridge:
 * 1) Built-in device STT via [SpeechRecognizer] (zero external deps, free Korean/English).
 * 2) LiveKit Inference Deepgram Nova-3 STT via a tiny attached 1x1 WebView running
 *    `livekit-client` JS SDK + WebRTC audio capture (zero 40MB libwebrtc APK bloat).
 * 3) Built-in device TTS via [TextToSpeech] for reading messages aloud.
 */
class VoiceBridge(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    companion object {
        const val REQ_RECORD_AUDIO = 4205
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var speechRecognizer: SpeechRecognizer? = null
    private var liveKitWebView: WebView? = null
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var pendingSpeakText: String? = null
    private var pendingSpeakLang: String = "ko"
    private var pendingPermissionAction: (() -> Unit)? = null
    private var activeEngine: String? = null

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

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_RECORD_AUDIO) return false
        val action = pendingPermissionAction
        pendingPermissionAction = null
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        if (granted) {
            action?.invoke()
        } else {
            emit("onVoiceError", mapOf("message" to "마이크 권한이 필요합니다. 설정에서 마이크 권한을 허용해 주세요."))
            emit("onVoiceState", mapOf("state" to "idle", "engine" to (activeEngine ?: "device")))
        }
        return true
    }

    fun startDeviceStt(language: String) {
        mainHandler.post {
            ensureRecordAudioPermission {
                stopSttInternal(emitIdle = false)
                if (!SpeechRecognizer.isRecognitionAvailable(activity)) {
                    emit(
                        "onVoiceError",
                        mapOf("message" to "이 기기에서 기본 음성 인식 서비스를 찾을 수 없습니다. Google 음성 서비스를 확인하거나 LiveKit Nova-3를 사용해 주세요."),
                    )
                    emit("onVoiceState", mapOf("state" to "idle", "engine" to "device"))
                    return@ensureRecordAudioPermission
                }
                activeEngine = "device"
                val localeTag = if (language.lowercase(Locale.US).startsWith("en")) "en-US" else "ko-KR"
                val recognizer = SpeechRecognizer.createSpeechRecognizer(activity)
                speechRecognizer = recognizer
                recognizer.setRecognitionListener(object : RecognitionListener {
                    override fun onReadyForSpeech(params: Bundle?) {
                        emit(
                            "onVoiceState",
                            mapOf(
                                "state" to "listening",
                                "engine" to "device",
                                "message" to "듣는 중 · 디바이스 기본 (입력창 확인 후 전송)",
                            ),
                        )
                    }

                    override fun onBeginningOfSpeech() {}
                    override fun onRmsChanged(rmsdB: Float) {}
                    override fun onBufferReceived(buffer: ByteArray?) {}

                    override fun onEndOfSpeech() {}

                    override fun onError(error: Int) {
                        val msg = when (error) {
                            SpeechRecognizer.ERROR_NO_MATCH -> ""
                            SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> ""
                            SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "마이크 권한이 필요합니다."
                            SpeechRecognizer.ERROR_AUDIO -> "마이크 오디오 입력 오류"
                            SpeechRecognizer.ERROR_NETWORK,
                            SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "음성 인식 네트워크 오류"
                            else -> "음성 인식 오류 (코드 $error)"
                        }
                        stopSttInternal(emitIdle = true)
                        if (msg.isNotEmpty()) {
                            emit("onVoiceError", mapOf("message" to msg))
                        }
                    }

                    override fun onResults(results: Bundle?) {
                        val list = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = list?.firstOrNull()?.trim().orEmpty()
                        if (text.isNotEmpty()) {
                            emit(
                                "onVoiceTranscript",
                                mapOf("text" to text, "isFinal" to true, "engine" to "device"),
                            )
                        }
                        stopSttInternal(emitIdle = true)
                    }

                    override fun onPartialResults(partialResults: Bundle?) {
                        val list = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = list?.firstOrNull()?.trim().orEmpty()
                        if (text.isNotEmpty()) {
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
                try {
                    recognizer.startListening(intent)
                } catch (e: Throwable) {
                    stopSttInternal(emitIdle = true)
                    emit("onVoiceError", mapOf("message" to "음성 인식 시작 실패: ${e.message}"))
                }
            }
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    fun startLiveKitStt(url: String, token: String) {
        mainHandler.post {
            ensureRecordAudioPermission {
                stopSttInternal(emitIdle = false)
                activeEngine = "livekit"
                emit(
                    "onVoiceState",
                    mapOf(
                        "state" to "connecting",
                        "engine" to "livekit",
                        "message" to "LiveKit Nova-3 연결 중…",
                    ),
                )

                val wv = WebView(activity).apply {
                    visibility = View.INVISIBLE
                    settings.javaScriptEnabled = true
                    settings.domStorageEnabled = true
                    settings.mediaPlaybackRequiresUserGesture = false
                    webChromeClient = object : WebChromeClient() {
                        override fun onPermissionRequest(request: PermissionRequest?) {
                            if (request == null) return
                            val audioOnly = request.resources.filter {
                                it == PermissionRequest.RESOURCE_AUDIO_CAPTURE
                            }.toTypedArray()
                            if (audioOnly.isNotEmpty()) {
                                request.grant(audioOnly)
                            } else {
                                request.deny()
                            }
                        }
                    }
                    addJavascriptInterface(
                        object {
                            @JavascriptInterface
                            fun onEvent(rawJson: String) {
                                try {
                                    val obj = JSONObject(rawJson)
                                    when (obj.optString("kind")) {
                                        "state" -> emit(
                                            "onVoiceState",
                                            mapOf(
                                                "state" to obj.optString("state", "listening"),
                                                "engine" to "livekit",
                                                "message" to obj.optString("message", ""),
                                            ),
                                        )
                                        "transcript" -> emit(
                                            "onVoiceTranscript",
                                            mapOf(
                                                "text" to obj.optString("text", ""),
                                                "isFinal" to obj.optBoolean("isFinal", false),
                                                "engine" to "livekit",
                                            ),
                                        )
                                        "error" -> {
                                            val errMsg = obj.optString("message", "LiveKit STT 오류")
                                            mainHandler.post { stopSttInternal(emitIdle = true) }
                                            emit("onVoiceError", mapOf("message" to errMsg))
                                        }
                                        "closed" -> {
                                            mainHandler.post { stopSttInternal(emitIdle = true) }
                                        }
                                    }
                                } catch (_: Throwable) {
                                }
                            }
                        },
                        "PeersVoiceJs",
                    )
                }

                val root = activity.window?.decorView as? ViewGroup
                root?.addView(wv, FrameLayout.LayoutParams(1, 1))
                liveKitWebView = wv

                val safeUrl = JSONObject.quote(url)
                val safeToken = JSONObject.quote(token)
                val html = """
<!doctype html>
<html>
<head><meta charset="utf-8"></head>
<body>
<script>
(function(){
  const LK_URL = $safeUrl;
  const LK_TOKEN = $safeToken;
  let room = null;
  function send(obj){ try { PeersVoiceJs.onEvent(JSON.stringify(obj)); } catch(e){} }
  function loadSdk(){
    const urls = [
      'https://cdn.jsdelivr.net/npm/livekit-client@2/dist/livekit-client.umd.min.js',
      'https://unpkg.com/livekit-client@2/dist/livekit-client.umd.min.js'
    ];
    return new Promise((resolve, reject) => {
      let i = 0;
      function next(){
        if (window.LivekitClient) return resolve(window.LivekitClient);
        if (i >= urls.length) return reject(new Error('livekit-client SDK 로드 실패'));
        const s = document.createElement('script');
        s.src = urls[i++];
        s.async = true;
        s.onload = () => window.LivekitClient ? resolve(window.LivekitClient) : next();
        s.onerror = next;
        document.head.appendChild(s);
      }
      next();
    });
  }
  window.__stopLiveKitStt = async function(){
    try {
      if (room) {
        await room.localParticipant.setMicrophoneEnabled(false);
        await room.disconnect();
      }
    } catch(e){}
    room = null;
  };
  loadSdk().then(async (LK) => {
    room = new LK.Room({ adaptiveStream: false, dynacast: false });
    const decoder = new TextDecoder();
    room.on(LK.RoomEvent.DataReceived, (payload, _p, _k, topic) => {
      if (topic && topic !== 'stt.transcript') return;
      try {
        const msg = JSON.parse(decoder.decode(payload));
        if (msg.type === 'ready') {
          send({ kind: 'state', state: 'listening', message: '듣는 중 · LiveKit Nova-3 (입력창 확인 후 전송)' });
          return;
        }
        if (typeof msg.text === 'string' && msg.text.trim()) {
          send({ kind: 'transcript', text: msg.text.trim(), isFinal: msg.is_final === true || msg.type === 'final' });
        }
      } catch(e){}
    });
    room.on(LK.RoomEvent.Disconnected, () => send({ kind: 'closed' }));
    await room.connect(LK_URL, LK_TOKEN);
    await room.localParticipant.setMicrophoneEnabled(true);
    send({ kind: 'state', state: 'listening', message: '듣는 중 · LiveKit Nova-3 (입력창 확인 후 전송)' });
  }).catch((err) => {
    send({ kind: 'error', message: (err && err.message) ? err.message : String(err) });
  });
})();
</script>
</body>
</html>
""".trimIndent()
                wv.loadDataWithBaseURL(
                    "https://livekit.peers.local/",
                    html,
                    "text/html",
                    "utf-8",
                    null,
                )
            }
        }
    }

    fun stopStt() {
        mainHandler.post { stopSttInternal(emitIdle = true) }
    }

    private fun stopSttInternal(emitIdle: Boolean) {
        val prevEngine = activeEngine ?: "device"
        activeEngine = null
        speechRecognizer?.let {
            try {
                it.stopListening()
                it.cancel()
                it.destroy()
            } catch (_: Throwable) {
            }
        }
        speechRecognizer = null

        liveKitWebView?.let { wv ->
            try {
                wv.evaluateJavascript("window.__stopLiveKitStt && window.__stopLiveKitStt();", null)
            } catch (_: Throwable) {
            }
            try {
                (wv.parent as? ViewGroup)?.removeView(wv)
                wv.stopLoading()
                wv.destroy()
            } catch (_: Throwable) {
            }
        }
        liveKitWebView = null

        if (emitIdle) {
            emit("onVoiceState", mapOf("state" to "idle", "engine" to prevEngine))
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
        }
    }

    fun dispose() {
        stopSttInternal(emitIdle = false)
        try {
            tts?.stop()
            tts?.shutdown()
        } catch (_: Throwable) {
        }
        tts = null
        ttsReady = false
    }
}
