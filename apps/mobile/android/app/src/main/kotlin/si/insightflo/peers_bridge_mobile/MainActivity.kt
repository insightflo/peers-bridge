package si.insightflo.peers_bridge_mobile

import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "si.insightflo.peers_bridge/bg_alerts"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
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
    }
}
