package si.insightflo.peers_bridge_mobile

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.Locale

data class AttachmentDownloadResult(
    val ok: Boolean,
    val filename: String = "",
    val uri: String = "",
    val mimeType: String = "",
    val bytes: Long = 0,
    val error: String = "",
)

/**
 * Authenticated attachment downloader for Android.
 *
 * Uses [HttpURLConnection] directly with the hub's `Cookie` (Cloudflare Access),
 * `Authorization: Bearer ...`, `CF-Access-Client-*`, and `User-Agent` headers,
 * preserving them across same-host redirects, and saves directly into Android's
 * public Downloads collection via [MediaStore.Downloads] (API 29+, zero runtime
 * permissions required) or app-scoped Downloads + [FileProvider] on API < 29.
 */
object AttachmentDownloader {
    private val mainHandler = Handler(Looper.getMainLooper())

    fun downloadAsync(
        context: Context,
        url: String,
        filename: String,
        mimeType: String = "",
        cookie: String = "",
        authToken: String = "",
        cfClientId: String = "",
        cfClientSecret: String = "",
        userAgent: String = "",
        onComplete: (AttachmentDownloadResult) -> Unit,
    ) {
        val appCtx = context.applicationContext
        Thread {
            val result = downloadBlocking(
                context = appCtx,
                url = url,
                filename = filename,
                mimeType = mimeType,
                cookie = cookie,
                authToken = authToken,
                cfClientId = cfClientId,
                cfClientSecret = cfClientSecret,
                userAgent = userAgent,
            )
            mainHandler.post { onComplete(result) }
        }.start()
    }

    private fun sanitizeFilename(raw: String): String {
        val cleaned = raw.trim().replace(Regex("[/\\\\:*?\"<>|\\r\\n]"), "_")
        return if (cleaned.isNotEmpty()) cleaned else "peers-bridge-file"
    }

    private fun resolveMimeType(filename: String, headerMime: String, fallbackMime: String): String {
        val fromHeader = headerMime.substringBefore(";").trim().lowercase(Locale.ROOT)
        if (fromHeader.isNotEmpty() && fromHeader != "application/octet-stream") {
            return fromHeader
        }
        val fromFallback = fallbackMime.substringBefore(";").trim().lowercase(Locale.ROOT)
        if (fromFallback.isNotEmpty() && fromFallback != "application/octet-stream") {
            return fromFallback
        }
        val ext = filename.substringAfterLast('.', "").lowercase(Locale.ROOT)
        if (ext.isNotEmpty()) {
            val guessed = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!guessed.isNullOrBlank()) return guessed
        }
        return "application/octet-stream"
    }

    private fun isCloudflareAccessUrl(location: String): Boolean {
        val lower = location.lowercase(Locale.ROOT)
        return lower.contains("cloudflareaccess.com") || lower.contains("/cdn-cgi/access/login")
    }

    private fun downloadBlocking(
        context: Context,
        url: String,
        filename: String,
        mimeType: String,
        cookie: String,
        authToken: String,
        cfClientId: String,
        cfClientSecret: String,
        userAgent: String,
    ): AttachmentDownloadResult {
        val initialUrl = url.trim()
        if (initialUrl.isEmpty()) {
            return AttachmentDownloadResult(ok = false, error = "다운로드 URL이 비어 있습니다.")
        }

        val safeName = sanitizeFilename(filename)
        val initialHost = runCatching { URL(initialUrl).host.lowercase(Locale.ROOT) }.getOrDefault("")
        val cleanBearer = authToken.trim().replaceFirst(Regex("^Bearer\\s+", RegexOption.IGNORE_CASE), "")

        var currentUrl = initialUrl
        var conn: HttpURLConnection? = null
        try {
            var hop = 0
            while (hop < 6) {
                val target = URL(currentUrl)
                val c = (target.openConnection() as HttpURLConnection).apply {
                    requestMethod = "GET"
                    instanceFollowRedirects = false
                    connectTimeout = 20_000
                    readTimeout = 60_000
                    val sameHost = initialHost.isEmpty() || target.host.lowercase(Locale.ROOT) == initialHost
                    if (sameHost) {
                        if (cookie.isNotEmpty()) setRequestProperty("Cookie", cookie)
                        if (cleanBearer.isNotEmpty()) setRequestProperty("Authorization", "Bearer $cleanBearer")
                        if (cfClientId.isNotEmpty()) setRequestProperty("CF-Access-Client-Id", cfClientId)
                        if (cfClientSecret.isNotEmpty()) setRequestProperty("CF-Access-Client-Secret", cfClientSecret)
                    }
                    if (userAgent.isNotEmpty()) {
                        setRequestProperty("User-Agent", userAgent)
                    } else {
                        setRequestProperty("User-Agent", "peers-bridge-android/1.0")
                    }
                }
                val code = c.responseCode
                if (code in 300..399) {
                    val loc = c.getHeaderField("Location").orEmpty().trim()
                    c.disconnect()
                    if (loc.isEmpty()) {
                        return AttachmentDownloadResult(ok = false, error = "HTTP $code 리다이렉트 대상이 없습니다.")
                    }
                    if (isCloudflareAccessUrl(loc)) {
                        return AttachmentDownloadResult(
                            ok = false,
                            error = "Cloudflare 로그인이 만료되었습니다. 허브에서 다시 로그인해 주세요.",
                        )
                    }
                    currentUrl = URL(target, loc).toString()
                    hop++
                    continue
                }
                conn = c
                break
            }

            val activeConn = conn ?: return AttachmentDownloadResult(ok = false, error = "리다이렉트가 너무 많습니다.")
            val status = activeConn.responseCode
            if (status == 401 || status == 403) {
                return AttachmentDownloadResult(
                    ok = false,
                    error = "인증 오류 (HTTP $status). 허브 토큰 또는 Cloudflare 로그인을 확인해 주세요.",
                )
            }
            if (status !in 200..299) {
                return AttachmentDownloadResult(ok = false, error = "다운로드 실패 (HTTP $status)")
            }

            val headerMime = activeConn.contentType.orEmpty()
            val expectedHtml = safeName.lowercase(Locale.ROOT).endsWith(".html") ||
                safeName.lowercase(Locale.ROOT).endsWith(".htm") ||
                mimeType.lowercase(Locale.ROOT).startsWith("text/html")

            val resolvedMime = resolveMimeType(safeName, headerMime, mimeType)

            // Guard against Cloudflare Access returning an HTML login page with HTTP 200
            if (!expectedHtml && headerMime.lowercase(Locale.ROOT).contains("text/html")) {
                return AttachmentDownloadResult(
                    ok = false,
                    error = "Cloudflare 인증 페이지가 반환되었습니다. 허브에서 다시 로그인해 주세요.",
                )
            }

            return saveStreamToDownloads(
                context = context,
                conn = activeConn,
                filename = safeName,
                mimeType = resolvedMime,
            )
        } catch (e: Throwable) {
            return AttachmentDownloadResult(
                ok = false,
                error = e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName,
            )
        } finally {
            try {
                conn?.disconnect()
            } catch (_: Throwable) {
            }
        }
    }

    private fun saveStreamToDownloads(
        context: Context,
        conn: HttpURLConnection,
        filename: String,
        mimeType: String,
    ): AttachmentDownloadResult {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val resolver = context.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, filename)
                put(MediaStore.Downloads.MIME_TYPE, mimeType)
                put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val itemUri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IOException("Downloads 폴더에 파일을 생성하지 못했습니다.")
            try {
                var total = 0L
                resolver.openOutputStream(itemUri)?.use { out ->
                    total = copyStream(conn, out)
                } ?: throw IOException("출력 스트림을 열지 못했습니다.")

                val doneValues = ContentValues().apply {
                    put(MediaStore.Downloads.IS_PENDING, 0)
                }
                resolver.update(itemUri, doneValues, null, null)
                return AttachmentDownloadResult(
                    ok = true,
                    filename = filename,
                    uri = itemUri.toString(),
                    mimeType = mimeType,
                    bytes = total,
                )
            } catch (e: Throwable) {
                runCatching { resolver.delete(itemUri, null, null) }
                throw e
            }
        }

        val dir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: File(context.cacheDir, "downloads").apply { mkdirs() }
        if (!dir.exists()) dir.mkdirs()
        var target = File(dir, filename)
        if (target.exists()) {
            val base = filename.substringBeforeLast('.', filename)
            val ext = filename.substringAfterLast('.', "")
            val stamp = System.currentTimeMillis()
            target = File(dir, if (ext.isNotEmpty() && ext != filename) "${base}_$stamp.$ext" else "${filename}_$stamp")
        }
        var total = 0L
        FileOutputStream(target).use { out ->
            total = copyStream(conn, out)
        }
        val contentUri = FileProvider.getUriForFile(
            context,
            "${context.packageName}.fileprovider",
            target,
        )
        return AttachmentDownloadResult(
            ok = true,
            filename = target.name,
            uri = contentUri.toString(),
            mimeType = mimeType,
            bytes = total,
        )
    }

    private fun copyStream(conn: HttpURLConnection, out: OutputStream): Long {
        var total = 0L
        val buf = ByteArray(32 * 1024)
        conn.inputStream.use { input ->
            while (true) {
                val n = input.read(buf)
                if (n < 0) break
                if (n > 0) {
                    out.write(buf, 0, n)
                    total += n
                }
            }
        }
        out.flush()
        return total
    }

    fun openUri(context: Context, uriString: String, mimeType: String = ""): Boolean {
        return try {
            val uri = Uri.parse(uriString)
            val resolvedMime = mimeType.trim().ifEmpty {
                context.contentResolver.getType(uri) ?: "*/*"
            }
            val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, resolvedMime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            val chooser = Intent.createChooser(viewIntent, null).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
            true
        } catch (_: Throwable) {
            false
        }
    }
}
