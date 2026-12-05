package si.insightflo.peers_bridge_mobile

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.atomic.AtomicBoolean

class AppUpdater(private val activity: Activity) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val inFlight = AtomicBoolean(false)

    fun downloadAndInstall(
        downloadUrl: String,
        onProgress: (percent: Int, receivedBytes: Long, totalBytes: Long) -> Unit,
        onComplete: (ok: Boolean, needsPermission: Boolean, message: String) -> Unit,
    ) {
        val cleanUrl = downloadUrl.trim()
        if (!cleanUrl.startsWith("https://")) {
            onComplete(false, false, "HTTPS APK 주소만 지원합니다.")
            return
        }
        if (!inFlight.compareAndSet(false, true)) {
            onComplete(false, false, "이미 업데이트를 다운로드 중입니다.")
            return
        }

        val worker = Thread {
            try {
                val updatesDir = File(activity.cacheDir, "updates").apply { mkdirs() }
                val tmpFile = File(updatesDir, "peers-bridge-update.apk.part")
                val apkFile = File(updatesDir, "peers-bridge-update.apk")
                if (tmpFile.exists()) tmpFile.delete()

                downloadWithRedirects(cleanUrl, tmpFile) { pct, recv, total ->
                    mainHandler.post { onProgress(pct, recv, total) }
                }
                if (apkFile.exists()) apkFile.delete()
                if (!tmpFile.renameTo(apkFile)) {
                    tmpFile.copyTo(apkFile, overwrite = true)
                    tmpFile.delete()
                }

                mainHandler.post {
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                            !activity.packageManager.canRequestPackageInstalls()
                        ) {
                            val permIntent = Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:${activity.packageName}"),
                            ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            activity.startActivity(permIntent)
                            onComplete(
                                false,
                                true,
                                "'알 수 없는 앱 설치' 권한을 허용한 뒤 업데이트 버튼을 한 번 더 눌러 주세요.",
                            )
                            return@post
                        }

                        val contentUri = FileProvider.getUriForFile(
                            activity,
                            "${activity.packageName}.fileprovider",
                            apkFile,
                        )
                        val installIntent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(contentUri, "application/vnd.android.package-archive")
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        activity.startActivity(installIntent)
                        onComplete(true, false, "설치 화면을 열었습니다.")
                    } catch (e: Exception) {
                        onComplete(false, false, "설치 화면을 열지 못했습니다: ${e.message ?: e.javaClass.simpleName}")
                    }
                }
            } catch (e: Exception) {
                mainHandler.post {
                    onComplete(false, false, "다운로드 실패: ${e.message ?: e.javaClass.simpleName}")
                }
            } finally {
                inFlight.set(false)
            }
        }
        worker.name = "peers-bridge-apk-updater"
        worker.isDaemon = true
        worker.start()
    }

    private fun downloadWithRedirects(
        startUrl: String,
        target: File,
        onProgress: (percent: Int, received: Long, total: Long) -> Unit,
    ) {
        var currentUrl = startUrl
        var hops = 0
        while (hops < 6) {
            val conn = (URL(currentUrl).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                requestMethod = "GET"
                connectTimeout = 15_000
                readTimeout = 30_000
                setRequestProperty("Accept", "application/octet-stream,*/*")
                setRequestProperty("User-Agent", "peers-bridge-mobile-updater/1.0")
            }
            try {
                val code = conn.responseCode
                if (code in 301..303 || code == 307 || code == 308) {
                    val location = conn.getHeaderField("Location")?.trim().orEmpty()
                    if (location.isEmpty()) throw IllegalStateException("Redirect without Location")
                    currentUrl = URL(URL(currentUrl), location).toString()
                    hops++
                    continue
                }
                if (code !in 200..299) {
                    throw IllegalStateException("HTTP $code")
                }
                val total = conn.contentLengthLong
                var received = 0L
                var lastReportedPct = -1
                conn.inputStream.use { input ->
                    FileOutputStream(target).use { out ->
                        val buf = ByteArray(16 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n <= 0) break
                            out.write(buf, 0, n)
                            received += n
                            val pct = if (total > 0) ((received * 100L) / total).toInt().coerceIn(0, 100) else -1
                            if (pct != lastReportedPct || total <= 0) {
                                lastReportedPct = pct
                                onProgress(pct, received, total)
                            }
                        }
                    }
                }
                onProgress(100, received, if (total > 0) total else received)
                return
            } finally {
                conn.disconnect()
            }
        }
        throw IllegalStateException("Too many redirects")
    }
}
