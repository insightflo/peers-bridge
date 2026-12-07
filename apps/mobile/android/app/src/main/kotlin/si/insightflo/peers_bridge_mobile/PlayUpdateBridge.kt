package si.insightflo.peers_bridge_mobile

import android.app.Activity
import com.google.android.play.core.appupdate.AppUpdateManager
import com.google.android.play.core.appupdate.AppUpdateManagerFactory
import com.google.android.play.core.appupdate.AppUpdateOptions
import com.google.android.play.core.install.InstallStateUpdatedListener
import com.google.android.play.core.install.model.AppUpdateType
import com.google.android.play.core.install.model.InstallStatus
import com.google.android.play.core.install.model.UpdateAvailability
import io.flutter.plugin.common.MethodChannel

/**
 * Official Google Play In-App Updates bridge (`com.google.android.play:app-update`).
 *
 * Used strictly on Google Play Store builds (`DISTRIBUTION=play`) so app updates
 * reflect what is actually live on Google Play — never GitHub Releases or APK sideloading.
 * Fails gracefully (returns `available: false`) on non-Play installs or emulators.
 */
class PlayUpdateBridge(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    companion object {
        const val REQ_PLAY_UPDATE = 4209
    }

    private val appUpdateManager: AppUpdateManager by lazy {
        AppUpdateManagerFactory.create(activity.applicationContext)
    }

    private var listenerRegistered = false

    private val installStateListener = InstallStateUpdatedListener { state ->
        if (state.installStatus() == InstallStatus.DOWNLOADED) {
            activity.runOnUiThread {
                channel.invokeMethod("onUpdateDownloaded", null)
            }
        }
    }

    private fun ensureListenerRegistered() {
        if (listenerRegistered) return
        try {
            appUpdateManager.registerListener(installStateListener)
            listenerRegistered = true
        } catch (_: Throwable) {
        }
    }

    fun checkUpdate(callback: (Map<String, Any?>) -> Unit) {
        try {
            ensureListenerRegistered()
            appUpdateManager.appUpdateInfo
                .addOnSuccessListener { info ->
                    val available =
                        info.updateAvailability() == UpdateAvailability.UPDATE_AVAILABLE
                    val downloaded = info.installStatus() == InstallStatus.DOWNLOADED
                    val flexibleAllowed = info.isUpdateTypeAllowed(AppUpdateType.FLEXIBLE)
                    val immediateAllowed = info.isUpdateTypeAllowed(AppUpdateType.IMMEDIATE)
                    callback(
                        mapOf(
                            "ok" to true,
                            "available" to (available && (flexibleAllowed || immediateAllowed)),
                            "downloaded" to downloaded,
                            "availableVersionCode" to info.availableVersionCode(),
                            "flexibleAllowed" to flexibleAllowed,
                            "immediateAllowed" to immediateAllowed,
                        ),
                    )
                }
                .addOnFailureListener { err ->
                    callback(
                        mapOf(
                            "ok" to false,
                            "available" to false,
                            "downloaded" to false,
                            "error" to (err.message ?: "play_update_unavailable"),
                        ),
                    )
                }
        } catch (t: Throwable) {
            callback(
                mapOf(
                    "ok" to false,
                    "available" to false,
                    "downloaded" to false,
                    "error" to (t.message ?: "play_update_error"),
                ),
            )
        }
    }

    fun startUpdate(callback: (Map<String, Any?>) -> Unit) {
        try {
            ensureListenerRegistered()
            appUpdateManager.appUpdateInfo
                .addOnSuccessListener { info ->
                    if (info.installStatus() == InstallStatus.DOWNLOADED) {
                        appUpdateManager.completeUpdate()
                            .addOnSuccessListener {
                                callback(
                                    mapOf(
                                        "ok" to true,
                                        "started" to true,
                                        "completed" to true,
                                        "fallbackToStore" to false,
                                    ),
                                )
                            }
                            .addOnFailureListener { err ->
                                callback(
                                    mapOf(
                                        "ok" to false,
                                        "started" to false,
                                        "fallbackToStore" to true,
                                        "message" to (err.message ?: "complete_failed"),
                                    ),
                                )
                            }
                        return@addOnSuccessListener
                    }

                    val availability = info.updateAvailability()
                    val isAvailable =
                        availability == UpdateAvailability.UPDATE_AVAILABLE ||
                            availability == UpdateAvailability.DEVELOPER_TRIGGERED_UPDATE_IN_PROGRESS
                    if (!isAvailable) {
                        callback(
                            mapOf(
                                "ok" to false,
                                "started" to false,
                                "fallbackToStore" to true,
                                "message" to "no_play_update_available",
                            ),
                        )
                        return@addOnSuccessListener
                    }

                    val updateType = when {
                        info.isUpdateTypeAllowed(AppUpdateType.FLEXIBLE) -> AppUpdateType.FLEXIBLE
                        info.isUpdateTypeAllowed(AppUpdateType.IMMEDIATE) -> AppUpdateType.IMMEDIATE
                        else -> {
                            callback(
                                mapOf(
                                    "ok" to false,
                                    "started" to false,
                                    "fallbackToStore" to true,
                                    "message" to "update_type_not_allowed",
                                ),
                            )
                            return@addOnSuccessListener
                        }
                    }

                    try {
                        val started = appUpdateManager.startUpdateFlowForResult(
                            info,
                            activity,
                            AppUpdateOptions.defaultOptions(updateType),
                            REQ_PLAY_UPDATE,
                        )
                        callback(
                            mapOf(
                                "ok" to started,
                                "started" to started,
                                "completed" to false,
                                "fallbackToStore" to !started,
                                "mode" to if (updateType == AppUpdateType.FLEXIBLE) "flexible" else "immediate",
                            ),
                        )
                    } catch (err: Throwable) {
                        callback(
                            mapOf(
                                "ok" to false,
                                "started" to false,
                                "fallbackToStore" to true,
                                "message" to (err.message ?: "start_flow_failed"),
                            ),
                        )
                    }
                }
                .addOnFailureListener { err ->
                    callback(
                        mapOf(
                            "ok" to false,
                            "started" to false,
                            "fallbackToStore" to true,
                            "message" to (err.message ?: "play_info_failed"),
                        ),
                    )
                }
        } catch (t: Throwable) {
            callback(
                mapOf(
                    "ok" to false,
                    "started" to false,
                    "fallbackToStore" to true,
                    "message" to (t.message ?: "play_update_error"),
                ),
            )
        }
    }

    fun completeUpdate(callback: (Boolean) -> Unit) {
        try {
            appUpdateManager.completeUpdate()
                .addOnSuccessListener { callback(true) }
                .addOnFailureListener { callback(false) }
        } catch (_: Throwable) {
            callback(false)
        }
    }

    fun checkDownloadedOnResume() {
        if (!listenerRegistered) return
        try {
            appUpdateManager.appUpdateInfo.addOnSuccessListener { info ->
                if (info.installStatus() == InstallStatus.DOWNLOADED) {
                    activity.runOnUiThread {
                        channel.invokeMethod("onUpdateDownloaded", null)
                    }
                }
            }
        } catch (_: Throwable) {
        }
    }

    fun dispose() {
        if (listenerRegistered) {
            try {
                appUpdateManager.unregisterListener(installStateListener)
            } catch (_: Throwable) {
            }
            listenerRegistered = false
        }
    }
}
