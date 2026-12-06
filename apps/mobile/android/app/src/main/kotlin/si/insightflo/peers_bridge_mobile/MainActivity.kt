package si.insightflo.peers_bridge_mobile

import android.Manifest
import android.annotation.SuppressLint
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

class MainActivity : FlutterActivity() {
    companion object {
        private const val BG_CHANNEL = "si.insightflo.peers_bridge/bg_alerts"
        private const val WEB_AUTH_CHANNEL = "si.insightflo.peers_bridge/web_auth"
        private const val APP_UPDATER_CHANNEL = "si.insightflo.peers_bridge/app_updater"
        private const val VOICE_CHANNEL = "si.insightflo.peers_bridge/voice"
        private const val MEDIA_VIEWER_CHANNEL = "si.insightflo.peers_bridge/media_viewer"
        private const val REQ_WEB_LOGIN = 4201
    }

    private var pendingWebAuthResult: MethodChannel.Result? = null
    private lateinit var appUpdater: AppUpdater
    private var voiceBridge: VoiceBridge? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BG_CHANNEL).setMethodCallHandler { call, result ->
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
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(intent)
                    } else {
                        startService(intent)
                    }
                    result.success(true)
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

        appUpdater = AppUpdater(this)
        val updaterChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, APP_UPDATER_CHANNEL)
        updaterChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "downloadAndInstall" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    if (url.isEmpty()) {
                        result.error("invalid_args", "url is required", null)
                        return@setMethodCallHandler
                    }
                    appUpdater.downloadAndInstall(
                        downloadUrl = url,
                        onProgress = { pct, recv, total ->
                            updaterChannel.invokeMethod(
                                "progress",
                                mapOf("percent" to pct, "received" to recv, "total" to total),
                            )
                        },
                        onComplete = { ok, needsPerm, msg ->
                            result.success(
                                mapOf(
                                    "ok" to ok,
                                    "needsPermission" to needsPerm,
                                    "message" to msg,
                                ),
                            )
                        },
                    )
                }
                else -> result.notImplemented()
            }
        }

        val voiceChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, VOICE_CHANNEL)
        val vb = VoiceBridge(this, voiceChannel)
        voiceBridge = vb
        voiceChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startDeviceStt" -> {
                    val lang = call.argument<String>("language") ?: "ko"
                    vb.startDeviceStt(lang)
                    result.success(true)
                }
                "startLiveKitStt" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    val token = call.argument<String>("token")?.trim().orEmpty()
                    if (url.isEmpty() || token.isEmpty()) {
                        result.error("invalid_args", "url and token are required", null)
                        return@setMethodCallHandler
                    }
                    vb.startLiveKitStt(url, token)
                    result.success(true)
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
                "stopSpeak" -> {
                    vb.stopSpeak()
                    result.success(true)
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
                    if (uri.isEmpty()) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    result.success(AttachmentDownloader.openUri(this, uri, mime))
                }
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
        voiceBridge?.dispose()
        voiceBridge = null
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

    @SuppressLint("BatteryLife")
    private fun openBatterySettings(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
            if (pm?.isIgnoringBatteryOptimizations(packageName) != true) {
                try {
                    startActivity(
                        Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                            data = Uri.parse("package:$packageName")
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        },
                    )
                    return true
                } catch (_: Throwable) {
                }
            }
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
