package si.insightflo.peers_bridge_mobile

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.nio.charset.StandardCharsets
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

    private val textLikeExtensions = setOf(
        "txt", "md", "markdown", "log", "csv", "tsv", "json", "yaml", "yml",
        "toml", "ini", "conf", "cfg", "env", "key", "pem", "pub", "xml",
        "sql", "sh", "bash", "zsh", "py", "js", "mjs", "cjs", "ts", "tsx",
        "jsx", "dart", "kt", "kts", "java", "go", "rs", "c", "cc", "cpp",
        "h", "hpp", "css", "scss", "properties", "gitignore", "dockerfile",
    )

    private val explicitExtensionMimes = mapOf(
        "pdf" to "application/pdf",
        "html" to "text/html",
        "htm" to "text/html",
        "json" to "application/json",
        "csv" to "text/csv",
        "xml" to "application/xml",
        "zip" to "application/zip",
        "gz" to "application/gzip",
        "tgz" to "application/gzip",
        "tar" to "application/x-tar",
        "7z" to "application/x-7z-compressed",
        "rar" to "application/vnd.rar",
        "doc" to "application/msword",
        "docx" to "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xls" to "application/vnd.ms-excel",
        "xlsx" to "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "ppt" to "application/vnd.ms-powerpoint",
        "pptx" to "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "hwp" to "application/x-hwp",
        "hwpx" to "application/haansofthwpx",
        "apk" to "application/vnd.android.package-archive",
    )

    private fun extensionOf(filename: String): String {
        val base = filename.trim().substringAfterLast('/')
        if (!base.contains('.')) return ""
        return base.substringAfterLast('.', "").lowercase(Locale.ROOT)
    }

    private fun isGenericMime(mime: String): Boolean {
        return mime.isEmpty() ||
            mime == "application/octet-stream" ||
            mime == "binary/octet-stream" ||
            mime == "*/*"
    }

    private fun mimeFromFilename(filename: String): String {
        val ext = extensionOf(filename)
        if (ext.isEmpty()) return ""
        explicitExtensionMimes[ext]?.let { return it }
        if (ext in textLikeExtensions) return "text/plain"
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)?.lowercase(Locale.ROOT).orEmpty()
    }

    private fun isTextLikeFile(filename: String, mime: String): Boolean {
        val clean = mime.substringBefore(";").trim().lowercase(Locale.ROOT)
        if (clean.startsWith("text/") && clean != "text/html") return true
        if (clean == "application/json" || clean == "application/xml" || clean == "application/javascript" || clean == "application/x-yaml") {
            return true
        }
        return extensionOf(filename) in textLikeExtensions
    }

    private fun resolveMimeType(filename: String, headerMime: String, fallbackMime: String): String {
        val fromHeader = headerMime.substringBefore(";").trim().lowercase(Locale.ROOT)
        if (!isGenericMime(fromHeader)) {
            return fromHeader
        }
        val fromFallback = fallbackMime.substringBefore(";").trim().lowercase(Locale.ROOT)
        if (!isGenericMime(fromFallback)) {
            return fromFallback
        }
        val fromExt = mimeFromFilename(filename)
        if (fromExt.isNotEmpty()) {
            return fromExt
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

    private fun queryDisplayName(context: Context, uri: Uri): String {
        return runCatching {
            context.contentResolver.query(
                uri,
                arrayOf(OpenableColumns.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0).orEmpty() else ""
            }.orEmpty()
        }.getOrDefault("")
    }

    private fun buildOpenMimeCandidates(
        context: Context,
        uri: Uri,
        mimeType: String,
        displayName: String,
    ): List<String> {
        val candidates = LinkedHashSet<String>()
        val cleanInput = mimeType.substringBefore(";").trim().lowercase(Locale.ROOT)
        if (!isGenericMime(cleanInput) && cleanInput != "text/markdown" && cleanInput != "text/x-markdown") {
            candidates.add(cleanInput)
        }
        val fromExt = mimeFromFilename(displayName)
        if (!isGenericMime(fromExt)) {
            candidates.add(fromExt)
        }
        val fromResolver = runCatching {
            context.contentResolver.getType(uri)?.substringBefore(";")?.trim()?.lowercase(Locale.ROOT).orEmpty()
        }.getOrDefault("")
        if (!isGenericMime(fromResolver)) {
            candidates.add(fromResolver)
        }
        if (isTextLikeFile(displayName, cleanInput) || candidates.any { it.startsWith("text/") }) {
            candidates.add("text/plain")
        }
        candidates.add("*/*")
        return candidates.toList()
    }

    fun openUri(
        context: Context,
        uriString: String,
        mimeType: String = "",
        filename: String = "",
    ): Boolean {
        val uri = runCatching { Uri.parse(uriString) }.getOrNull() ?: return false
        val displayName = filename.trim().ifEmpty { queryDisplayName(context, uri) }
        val clipLabel = displayName.ifEmpty { "file" }
        val candidates = buildOpenMimeCandidates(context, uri, mimeType, displayName)
        val needNewTask = context !is Activity

        for (candidateMime in candidates) {
            val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, candidateMime)
                clipData = ClipData.newRawUri(clipLabel, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                if (needNewTask) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            if (candidateMime != "*/*") {
                try {
                    context.startActivity(viewIntent)
                    return true
                } catch (_: ActivityNotFoundException) {
                    continue
                } catch (_: Throwable) {
                    continue
                }
            } else {
                // Only show the wildcard chooser if at least one activity can handle it.
                val handlers = runCatching {
                    context.packageManager.queryIntentActivities(viewIntent, 0)
                }.getOrDefault(emptyList())
                if (handlers.isEmpty()) {
                    return false
                }
                val chooser = Intent.createChooser(viewIntent, displayName.ifBlank { null }).apply {
                    clipData = ClipData.newRawUri(clipLabel, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    if (needNewTask) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                return try {
                    context.startActivity(chooser)
                    true
                } catch (_: Throwable) {
                    false
                }
            }
        }
        return false
    }

    fun readTextPreviewAsync(
        context: Context,
        uriString: String,
        maxBytes: Int = 512 * 1024,
        onComplete: (Map<String, Any>) -> Unit,
    ) {
        val appCtx = context.applicationContext
        val safeLimit = maxBytes.coerceIn(4 * 1024, 2 * 1024 * 1024)
        Thread {
            val payload = readTextPreviewBlocking(appCtx, uriString, safeLimit)
            mainHandler.post { onComplete(payload) }
        }.start()
    }

    private fun readTextPreviewBlocking(
        context: Context,
        uriString: String,
        maxBytes: Int,
    ): Map<String, Any> {
        return try {
            val uri = Uri.parse(uriString)
            val stream = context.contentResolver.openInputStream(uri)
                ?: return mapOf("ok" to false, "error" to "open_failed")
            val out = ByteArrayOutputStream()
            val buf = ByteArray(16 * 1024)
            var totalRead = 0
            var truncated = false
            stream.use { input ->
                while (true) {
                    val remaining = maxBytes - totalRead
                    if (remaining <= 0) {
                        if (input.read() >= 0) truncated = true
                        break
                    }
                    val n = input.read(buf, 0, minOf(buf.size, remaining))
                    if (n < 0) break
                    if (n > 0) {
                        out.write(buf, 0, n)
                        totalRead += n
                    }
                }
            }
            val bytes = out.toByteArray()
            val sampleLen = minOf(bytes.size, 4096)
            for (i in 0 until sampleLen) {
                if (bytes[i].toInt() == 0) {
                    return mapOf("ok" to false, "error" to "binary_file")
                }
            }
            val text = String(bytes, StandardCharsets.UTF_8)
            mapOf(
                "ok" to true,
                "text" to text,
                "truncated" to truncated,
                "bytes" to totalRead,
            )
        } catch (e: Throwable) {
            mapOf(
                "ok" to false,
                "error" to (e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName),
            )
        }
    }
}
