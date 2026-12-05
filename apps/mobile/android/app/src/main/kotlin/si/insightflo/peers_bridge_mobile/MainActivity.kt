package si.insightflo.peers_bridge_mobile

import android.app.Activity
import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val BG_CHANNEL = "si.insightflo.peers_bridge/bg_alerts"
        private const val WEB_AUTH_CHANNEL = "si.insightflo.peers_bridge/web_auth"
        private const val REQ_WEB_LOGIN = 4201
    }

    private var pendingWebAuthResult: MethodChannel.Result? = null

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
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(intent)
                    } else {
                        startService(intent)
                    }
                    result.success(true)
                }
                "stop" -> {
                    stopService(Intent(this, HubAlertService::class.java))
                    result.success(true)
                }
                "isRunning" -> result.success(HubAlertService.isRunning)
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
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_WEB_LOGIN) {
            val cb = pendingWebAuthResult
            pendingWebAuthResult = null
            if (resultCode == Activity.RESULT_OK) {
                val cookie = data?.getStringExtra(WebLoginActivity.EXTRA_COOKIE).orEmpty()
                cb?.success(mapOf("ok" to cookie.isNotEmpty(), "cookie" to cookie))
            } else {
                cb?.success(mapOf("ok" to false, "cookie" to ""))
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }
}
