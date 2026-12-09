package si.insightflo.peers_bridge_mobile

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import si.insightflo.peers_bridge_mobile.stt.LocalSttBridge

class MainActivity : FlutterActivity() {
    companion object {
        private const val BG_CHANNEL = "si.insightflo.peers_bridge/bg_alerts"
        private const val WEB_AUTH_CHANNEL = "si.insightflo.peers_bridge/web_auth"
        private const val VOICE_CHANNEL = "si.insightflo.peers_bridge/voice"
        private const val MEDIA_VIEWER_CHANNEL = "si.insightflo.peers_bridge/media_viewer"
        private const val PLAY_UPDATE_CHANNEL = "si.insightflo.peers_bridge/play_update"
        private const val REQ_WEB_LOGIN = 4201

        @Volatile
        var isForeground: Boolean = false
            private set
    }

    override fun onResume() {
        super.onResume()
        isForeground = true
        HubAlertService.notifyForegroundChanged(true)
        playUpdateBridge?.checkDownloadedOnResume()
        window?.decorView?.requestApplyInsets()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            window?.decorView?.requestApplyInsets()
        }
    }

    override fun onPause() {
        isForeground = false
        HubAlertService.notifyForegroundChanged(false)
        super.onPause()
    }

    private var pendingWebAuthResult: MethodChannel.Result? = null
    private var voiceBridge: VoiceBridge? = null
    private var playUpdateBridge: PlayUpdateBridge? = null
    private var bgAlertsChannel: MethodChannel? = null
    private var pendingNotificationPayload: String? = null

    private fun captureNotificationIntent(intent: Intent?, dispatchLive: Boolean) {
        val payload = intent
            ?.getStringExtra(HubAlertService.EXTRA_NOTIFICATION_PAYLOAD)
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?: return
        intent.removeExtra(HubAlertService.EXTRA_NOTIFICATION_PAYLOAD)
        if (dispatchLive && bgAlertsChannel != null) {
            runOnUiThread {
                bgAlertsChannel?.invokeMethod("onNotificationTap", payload)
            }
        } else {
            pendingNotificationPayload = payload
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureNotificationIntent(intent, dispatchLive = true)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        captureNotificationIntent(intent, dispatchLive = false)
        val bgChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BG_CHANNEL)
        bgAlertsChannel = bgChannel
        bgChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    if (url.isEmpty()) {
                        result.error("invalid_args", "url is required", null)
                        return@setMethodCallHandler
                    }
                    val intent = Intent(this, HubAlertService::class.java).apply {
                        action = HubAlertService.ACTION_START
                        putExtra(HubAlertService.EXTRA_URL, url)
                        putExtra(HubAlertService.EXTRA_TOKEN, call.argument<String>("token") ?: "")
                        putExtra(HubAlertService.EXTRA_HUB_NAME, call.argument<String>("hubName") ?: "peers-bridge")
                        putExtra(HubAlertService.EXTRA_MY_PEER_ID, call.argument<String>("myPeerId") ?: "")
                        putExtra(HubAlertService.EXTRA_CF_CLIENT_ID, call.argument<String>("cfClientId") ?: "")
                        putExtra(HubAlertService.EXTRA_CF_CLIENT_SECRET, call.argument<String>("cfClientSecret") ?: "")
                        putExtra(HubAlertService.EXTRA_COOKIE, call.argument<String>("cookie") ?: "")
                        putExtra(HubAlertService.EXTRA_USER_AGENT, call.argument<String>("userAgent") ?: "")
                    }
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(true)
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }
                "stop" -> {
                    val stopIntent = Intent(this, HubAlertService::class.java).apply {
                        action = HubAlertService.ACTION_STOP
                    }
                    try {
                        startService(stopIntent)
                    } catch (_: Throwable) {
                        stopService(Intent(this, HubAlertService::class.java))
                    }
                    result.success(true)
                }
                "isRunning" -> result.success(HubAlertService.isRunning)
                "getPermissionStatus" -> {
                    val notifOk = NotificationManagerCompat.from(this).areNotificationsEnabled()
                    val micOk = ContextCompat.checkSelfPermission(
                        this,
                        Manifest.permission.RECORD_AUDIO,
                    ) == PackageManager.PERMISSION_GRANTED
                    val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
                    val batteryUnrestricted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        pm?.isIgnoringBatteryOptimizations(packageName) == true
                    } else {
                        true
                    }
                    result.success(
                        mapOf(
                            "notificationsGranted" to notifOk,
                            "micGranted" to micOk,
                            "batteryOptimizationIgnored" to batteryUnrestricted,
                            "backgroundServiceRunning" to HubAlertService.isRunning,
                        ),
                    )
                }
                "openAppDetailsSettings" -> {
                    result.success(openAppDetailsSettings())
                }
                "openNotificationSettings" -> {
                    result.success(openNotificationSettings())
                }
                "openBatterySettings" -> {
                    result.success(openBatterySettings())
                }
                "consumePendingNotificationPayload" -> {
                    val payload = pendingNotificationPayload
                    pendingNotificationPayload = null
                    result.success(payload)
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WEB_AUTH_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openLogin" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    if (url.isEmpty()) {
                        result.error("invalid_args", "url is required", null)
                        return@setMethodCallHandler
                    }
                    pendingWebAuthResult?.success(mapOf("ok" to false))
                    pendingWebAuthResult = result
                    val intent = Intent(this, WebLoginActivity::class.java).apply {
                        putExtra(WebLoginActivity.EXTRA_HUB_URL, url)
                    }
                    @Suppress("DEPRECATION")
                    startActivityForResult(intent, REQ_WEB_LOGIN)
                }
                else -> result.notImplemented()
            }
        }

        val voiceChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, VOICE_CHANNEL)
        val vb = VoiceBridge(this, voiceChannel)
        val localSttBridge = LocalSttBridge(this, voiceChannel, vb)
        vb.attachLocalSttBridge(localSttBridge)
        voiceBridge = vb
        voiceChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startDeviceStt" -> {
                    val lang = call.argument<String>("language") ?: "ko"
                    vb.startDeviceStt(lang)
                    result.success(true)
                }
                "startLiveKitStt" -> {
                    // Hidden WebView LiveKit bridge removed for Google Play Protect compliance;
                    // return false so Flutter cleanly guides users to Direct STT or Device STT.
                    result.success(false)
                }
                "startAudioRecording" -> {
                    vb.startAudioRecording()
                    result.success(true)
                }
                "stopAudioRecording" -> {
                    vb.stopAudioRecording { path ->
                        result.success(path)
                    }
                }
                "localModelStatus" -> {
                    result.success(localSttBridge.localModelStatus())
                }
                "downloadLocalModel" -> {
                    result.success(localSttBridge.downloadLocalModel())
                }
                "cancelLocalModelDownload" -> {
                    result.success(localSttBridge.cancelLocalModelDownload())
                }
                "deleteLocalModel" -> {
                    result.success(localSttBridge.deleteLocalModel())
                }
                "startLocalStt" -> {
                    result.success(
                        localSttBridge.startLocalStt(
                            language = call.argument<String>("language") ?: "ko-KR",
                            mode = call.argument<String>("mode") ?: "verbatim",
                        ),
                    )
                }
                "stopLocalStt" -> {
                    result.success(localSttBridge.stopLocalStt())
                }
                "stopStt" -> {
                    vb.stopStt()
                    result.success(true)
                }
                "speak" -> {
                    val text = call.argument<String>("text").orEmpty()
                    val lang = call.argument<String>("language") ?: "ko"
                    vb.speak(text, lang)
                    result.success(true)
                }
                "playAudioFile" -> {
                    val path = call.argument<String>("path")?.trim().orEmpty()
                    result.success(if (path.isNotEmpty()) vb.playAudioFile(path) else false)
                }
                "stopSpeak" -> {
                    vb.stopSpeak()
                    result.success(true)
                }
                "requestMicPermission" -> {
                    vb.requestMicPermission { granted ->
                        result.success(granted)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MEDIA_VIEWER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openMedia" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    if (url.isEmpty()) {
                        result.error("invalid_args", "url is required", null)
                        return@setMethodCallHandler
                    }
                    val intent = Intent(this, MediaViewerActivity::class.java).apply {
                        putExtra(MediaViewerActivity.EXTRA_URL, url)
                        putExtra(MediaViewerActivity.EXTRA_DOWNLOAD_URL, call.argument<String>("downloadUrl") ?: url)
                        putExtra(MediaViewerActivity.EXTRA_TITLE, call.argument<String>("title") ?: "미디어")
                        putExtra(MediaViewerActivity.EXTRA_KIND, call.argument<String>("kind") ?: "video")
                        putExtra(MediaViewerActivity.EXTRA_COOKIE, call.argument<String>("cookie") ?: "")
                        putExtra(MediaViewerActivity.EXTRA_AUTH_TOKEN, call.argument<String>("authToken") ?: "")
                        putExtra(MediaViewerActivity.EXTRA_USER_AGENT, call.argument<String>("userAgent") ?: "")
                        putExtra(MediaViewerActivity.EXTRA_CF_CLIENT_ID, call.argument<String>("cfClientId") ?: "")
                        putExtra(MediaViewerActivity.EXTRA_CF_CLIENT_SECRET, call.argument<String>("cfClientSecret") ?: "")
                    }
                    startActivity(intent)
                    result.success(true)
                }
                "downloadFile" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    val filename = call.argument<String>("filename")?.trim().orEmpty()
                    if (url.isEmpty()) {
                        result.error("invalid_args", "url is required", null)
                        return@setMethodCallHandler
                    }
                    AttachmentDownloader.downloadAsync(
                        context = this,
                        url = url,
                        filename = filename.ifEmpty { "peers-bridge-file" },
                        mimeType = call.argument<String>("mimeType") ?: "",
                        cookie = call.argument<String>("cookie") ?: "",
                        authToken = call.argument<String>("authToken") ?: "",
                        cfClientId = call.argument<String>("cfClientId") ?: "",
                        cfClientSecret = call.argument<String>("cfClientSecret") ?: "",
                        userAgent = call.argument<String>("userAgent") ?: "",
                    ) { res ->
                        result.success(
                            mapOf(
                                "ok" to res.ok,
                                "filename" to res.filename,
                                "uri" to res.uri,
                                "mimeType" to res.mimeType,
                                "bytes" to res.bytes,
                                "error" to res.error,
                            ),
                        )
                    }
                }
                "openDownloadedFile" -> {
                    val uri = call.argument<String>("uri")?.trim().orEmpty()
                    val mime = call.argument<String>("mimeType") ?: ""
                    val filename = call.argument<String>("filename") ?: ""
                    if (uri.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    result.success(AttachmentDownloader.openUri(this, uri, mime, filename))
                }
                "readDownloadedText" -> {
                    val uri = call.argument<String>("uri")?.trim().orEmpty()
                    val maxBytes = call.argument<Int>("maxBytes") ?: (512 * 1024)
                    if (uri.isEmpty()) {
                        result.success(mapOf("ok" to false, "error" to "empty_uri"))
                        return@setMethodCallHandler
                    }
                    AttachmentDownloader.readTextPreviewAsync(this, uri, maxBytes) { payload ->
                        result.success(payload)
                    }
                }
                else -> result.notImplemented()
            }
        }

        val playUpdateChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PLAY_UPDATE_CHANNEL)
        val pub = PlayUpdateBridge(this, playUpdateChannel)
        playUpdateBridge = pub
        playUpdateChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "checkUpdate" -> pub.checkUpdate { payload -> runOnUiThread { result.success(payload) } }
                "startUpdate" -> pub.startUpdate { payload -> runOnUiThread { result.success(payload) } }
                "completeUpdate" -> pub.completeUpdate { ok -> runOnUiThread { result.success(ok) } }
                else -> result.notImplemented()
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (voiceBridge?.onRequestPermissionsResult(requestCode, grantResults) == true) {
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onDestroy() {
        isForeground = false
        HubAlertService.notifyForegroundChanged(false)
        voiceBridge?.dispose()
        voiceBridge = null
        playUpdateBridge?.dispose()
        playUpdateBridge = null
        super.onDestroy()
    }

    private fun openAppDetailsSettings(): Boolean {
        return try {
            startActivity(
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.fromParts("package", packageName, null)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                },
            )
            true
        } catch (_: Throwable) {
            false
        }
    }

    private fun openNotificationSettings(): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startActivity(
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                        putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    },
                )
                true
            } else {
                openAppDetailsSettings()
            }
        } catch (_: Throwable) {
            openAppDetailsSettings()
        }
    }

    private fun openBatterySettings(): Boolean {
        // Open Android's standard Battery Optimization Settings screen without
        // requesting the restricted REQUEST_IGNORE_BATTERY_OPTIMIZATIONS permission.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            try {
                startActivity(
                    Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    },
                )
                return true
            } catch (_: Throwable) {
            }
        }
        return openAppDetailsSettings()
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (voiceBridge?.onActivityResult(requestCode, resultCode, data) == true) {
            return
        }
        if (requestCode == REQ_WEB_LOGIN) {
            val cb = pendingWebAuthResult
            pendingWebAuthResult = null
            if (resultCode == Activity.RESULT_OK) {
                val cookie = data?.getStringExtra(WebLoginActivity.EXTRA_COOKIE).orEmpty()
                val userAgent = data?.getStringExtra(WebLoginActivity.EXTRA_USER_AGENT).orEmpty()
                val finalOrigin = data?.getStringExtra(WebLoginActivity.EXTRA_FINAL_ORIGIN).orEmpty()
                cb?.success(
                    mapOf(
                        "ok" to cookie.isNotEmpty(),
                        "cookie" to cookie,
                        "userAgent" to userAgent,
                        "finalOrigin" to finalOrigin,
                    ),
                )
            } else {
                cb?.success(mapOf("ok" to false, "cookie" to ""))
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }
}
