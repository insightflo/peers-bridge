package si.insightflo.peers_bridge_mobile.stt

import android.content.Context
import android.os.StatFs
import android.util.Log
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.zip.GZIPInputStream
import org.json.JSONObject

class ModelStore(
    context: Context,
    private val sourceBaseUrl: String = DEFAULT_BASE_URL,
) {
    companion object {
        const val MODEL_ID = "cohere-transcribe-2.0-nano"
        const val DEFAULT_BASE_URL =
            "https://huggingface.co/whisperian/cohere-transcribe-2.0-nano-onnx/resolve/main/"
        const val MIN_FREE_BYTES = 850L * 1024L * 1024L
        const val STORAGE_BLOCK_BYTES = 1024 * 1024
        private const val CONNECT_TIMEOUT_MS = 20_000
        private const val READ_TIMEOUT_MS = 45_000
        private const val COPY_BUFFER_BYTES = 64 * 1024
        private const val TAG = "CohereNanoModelStore"

        data class BundleEntry(
            val name: String,
            val bytes: Long,
            val sha256: String,
            val asset: String,
            val encoding: String,
            val assetBytes: Long,
            val assetSha256: String,
        )

        data class BundleManifest(
            val configJson: String,
            val storageBlockBytes: Int,
            val files: LinkedHashMap<String, BundleEntry>,
        )

        data class UnpackResult(
            val bytes: Long,
            val sha256: String,
        )

        fun validateBundlePath(path: String) {
            if (path.isBlank()) throw IOException("Unsafe empty bundle path")
            val normalized = path.replace('\\', '/')
            if (normalized.startsWith('/') || Regex("^[A-Za-z]:/").containsMatchIn(normalized)) {
                throw IOException("Unsafe absolute bundle path: $path")
            }
            val parts = normalized.split('/')
            if (parts.any { it == ".." }) {
                throw IOException("Unsafe bundle path traversal: $path")
            }
            if (parts.any { it.isEmpty() }) {
                throw IOException("Unsafe malformed bundle path: $path")
            }
        }

        fun safeChild(root: File, relativePath: String): File {
            validateBundlePath(relativePath)
            val canonicalRoot = root.canonicalFile
            val child = File(canonicalRoot, relativePath.replace('\\', '/')).canonicalFile
            val rootPath = canonicalRoot.path
            if (child.path != rootPath && !child.path.startsWith(rootPath + File.separator)) {
                throw IOException("Unsafe bundle path outside target: $relativePath")
            }
            return child
        }

        fun parseManifest(configJson: String): BundleManifest {
            val bundle = JSONObject(configJson).getJSONObject("onnx_bundle")
            val blockBytes = bundle.getInt("storage_block_bytes")
            if (blockBytes != STORAGE_BLOCK_BYTES) {
                throw IOException("Unsupported model storage block size: $blockBytes")
            }
            val filesObject = bundle.getJSONObject("files")
            val files = LinkedHashMap<String, BundleEntry>()
            val keys = filesObject.keys()
            while (keys.hasNext()) {
                val name = keys.next()
                validateBundlePath(name)
                val item = filesObject.getJSONObject(name)
                val entry = BundleEntry(
                    name = name,
                    bytes = item.getLong("bytes"),
                    sha256 = item.getString("sha256").lowercase(Locale.ROOT),
                    asset = item.getString("asset"),
                    encoding = item.optString("encoding", "raw"),
                    assetBytes = item.getLong("asset_bytes"),
                    assetSha256 = item.getString("asset_sha256").lowercase(Locale.ROOT),
                )
                validateBundlePath(entry.asset)
                files[name] = entry
            }
            return BundleManifest(
                configJson = configJson,
                storageBlockBytes = blockBytes,
                files = files,
            )
        }

        fun sha256Hex(file: File): String {
            val digest = MessageDigest.getInstance("SHA-256")
            FileInputStream(file).use { input ->
                val buffer = ByteArray(COPY_BUFFER_BYTES)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    if (read > 0) digest.update(buffer, 0, read)
                }
            }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }

        private fun copyAndDigest(
            input: InputStream,
            output: OutputStream,
            cancelRequested: AtomicBoolean? = null,
        ): UnpackResult {
            val digest = MessageDigest.getInstance("SHA-256")
            val buffer = ByteArray(COPY_BUFFER_BYTES)
            var total = 0L
            while (true) {
                if (cancelRequested?.get() == true) throw IOException("cancelled")
                val read = input.read(buffer)
                if (read < 0) break
                if (read > 0) {
                    output.write(buffer, 0, read)
                    digest.update(buffer, 0, read)
                    total += read
                }
            }
            output.flush()
            return UnpackResult(
                bytes = total,
                sha256 = digest.digest().joinToString("") { "%02x".format(it) },
            )
        }

        private fun readFully(input: InputStream, target: ByteArray, count: Int): Boolean {
            var offset = 0
            while (offset < count) {
                val read = input.read(target, offset, count - offset)
                if (read < 0) return false
                if (read == 0) continue
                offset += read
            }
            return true
        }

        fun unpackByteShuffleGzip(
            input: InputStream,
            output: OutputStream,
            expectedBytes: Long,
            blockBytes: Int = STORAGE_BLOCK_BYTES,
            cancelRequested: AtomicBoolean? = null,
        ): UnpackResult {
            require(blockBytes > 0) { "blockBytes must be positive" }
            val digest = MessageDigest.getInstance("SHA-256")
            var remaining = expectedBytes
            var total = 0L
            GZIPInputStream(input).use { gzip ->
                while (remaining > 0L) {
                    if (cancelRequested?.get() == true) throw IOException("cancelled")
                    val count = minOf(remaining, blockBytes.toLong()).toInt()
                    val packed = ByteArray(count)
                    if (!readFully(gzip, packed, count)) {
                        throw IOException("Truncated packed model file")
                    }
                    val aligned = (count / 4) * 4
                    val quarter = aligned / 4
                    val restored = ByteArray(count)
                    for (i in 0 until quarter) {
                        for (j in 0..3) {
                            restored[i * 4 + j] = packed[j * quarter + i]
                        }
                    }
                    if (aligned < count) {
                        System.arraycopy(packed, aligned, restored, aligned, count - aligned)
                    }
                    output.write(restored)
                    digest.update(restored)
                    total += count
                    remaining -= count
                }
                if (gzip.read() >= 0) {
                    throw IOException("Oversized packed model file")
                }
            }
            output.flush()
            return UnpackResult(
                bytes = total,
                sha256 = digest.digest().joinToString("") { "%02x".format(it) },
            )
        }

        fun restorePackedFile(
            source: File,
            target: File,
            encoding: String,
            expectedBytes: Long,
            expectedSha256: String,
            blockBytes: Int = STORAGE_BLOCK_BYTES,
            cancelRequested: AtomicBoolean? = null,
        ) {
            target.parentFile?.mkdirs()
            val result = try {
                when (encoding) {
                    "raw" -> {
                        FileInputStream(source).use { input ->
                            FileOutputStream(target).use { output ->
                                copyAndDigest(input, output, cancelRequested)
                            }
                        }
                    }
                    "byte-shuffle-gzip-v1" -> {
                        FileInputStream(source).use { input ->
                            FileOutputStream(target).use { output ->
                                unpackByteShuffleGzip(
                                    input = input,
                                    output = output,
                                    expectedBytes = expectedBytes,
                                    blockBytes = blockBytes,
                                    cancelRequested = cancelRequested,
                                )
                            }
                        }
                    }
                    else -> throw IOException("Unsupported model file encoding: $encoding")
                }
            } catch (error: Throwable) {
                target.delete()
                throw error
            }
            if (expectedBytes >= 0 && result.bytes != expectedBytes) {
                target.delete()
                throw IOException("Restored model file size mismatch: ${target.name}")
            }
            if (expectedSha256.isNotEmpty() && !result.sha256.equals(expectedSha256, ignoreCase = true)) {
                target.delete()
                throw IOException("Restored model file checksum mismatch: ${target.name}")
            }
        }

        fun requiredRuntimeFilesPresent(modelDir: File): Boolean {
            val required = listOf(
                "config.json",
                "frontend.f32",
                "tokenizer.json",
                "encoder/model.onnx",
                "encoder/model.onnx.data",
                "cache_init/model.onnx",
                "cache_init/model.onnx.data",
                "decoder/model.onnx",
                "decoder/model.onnx.data",
            )
            return required.all { File(modelDir, it).isFile }
        }

        fun directoryBytes(root: File?): Long {
            if (root == null || !root.exists()) return 0L
            if (root.isFile) return root.length()
            var total = 0L
            root.listFiles()?.forEach { child ->
                total += if (child.isDirectory) directoryBytes(child) else child.length()
            }
            return total
        }

        internal fun joinUrl(base: String, path: String): String {
            val cleanBase = if (base.endsWith("/")) base else "$base/"
            return cleanBase + path.split('/').joinToString("/") { segment ->
                segment.replace(" ", "%20")
            }
        }
    }

    private val appContext = context.applicationContext
    val modelDir: File = File(appContext.noBackupFilesDir, MODEL_ID)
    private val modelsRoot: File = appContext.noBackupFilesDir
    private val stagingDir: File = File(modelsRoot, ".$MODEL_ID.download")

    private val cancelRequested = AtomicBoolean(false)
    private val stateLock = Any()

    @Volatile private var downloadThread: Thread? = null
    @Volatile private var active = false
    @Volatile private var phase = "idle"
    @Volatile private var progress = 0.0
    @Volatile private var bytesDownloaded = 0L
    @Volatile private var bytesTotal = 0L
    @Volatile private var lastError: String? = null
    @Volatile private var activeFileName: String? = null

    fun isInstalled(): Boolean {
        return File(modelDir, "ready.json").isFile && requiredRuntimeFilesPresent(modelDir)
    }

    fun status(): Map<String, Any?> {
        val installed = isInstalled()
        val isActive = active
        val error = lastError
        val resolvedPhase = when {
            isActive -> phase
            error != null -> "error"
            installed -> "ready"
            else -> "idle"
        }
        return mapOf(
            "installed" to installed,
            "downloading" to isActive,
            "phase" to resolvedPhase,
            "progress" to if (installed && !isActive && error == null) 1.0 else progress,
            "bytesDownloaded" to bytesDownloaded,
            "bytesTotal" to bytesTotal,
            "diskBytes" to (directoryBytes(modelDir) + directoryBytes(stagingDir)),
            "modelId" to MODEL_ID,
            "error" to error,
        )
    }

    fun download(onProgress: ((Map<String, Any?>) -> Unit)? = null): Boolean {
        synchronized(stateLock) {
            if (active) return true
            cancelRequested.set(false)
            active = true
            phase = "downloading"
            progress = 0.0
            bytesDownloaded = 0L
            bytesTotal = 0L
            lastError = null
            activeFileName = null
            val worker = Thread({ runDownload(onProgress) }, "CohereNanoModelDownload")
            downloadThread = worker
            worker.start()
            return true
        }
    }

    fun cancel() {
        cancelRequested.set(true)
        downloadThread?.interrupt()
        synchronized(stateLock) {
            if (active) {
                active = false
                phase = "idle"
                activeFileName = null
            }
        }
    }

    fun delete(): Boolean {
        cancel()
        var ok = true
        if (modelDir.exists()) ok = modelDir.deleteRecursively() && ok
        if (stagingDir.exists()) ok = stagingDir.deleteRecursively() && ok
        synchronized(stateLock) {
            active = false
            phase = "idle"
            progress = 0.0
            bytesDownloaded = 0L
            bytesTotal = 0L
            lastError = null
            activeFileName = null
        }
        return ok
    }

    private fun updateProgress(
        callback: ((Map<String, Any?>) -> Unit)?,
        downloaded: Long,
        total: Long,
        fileName: String?,
        currentPhase: String = "downloading",
    ) {
        val ratio = if (total > 0L) {
            (downloaded.toDouble() / total.toDouble()).coerceIn(0.0, 1.0)
        } else {
            0.0
        }
        synchronized(stateLock) {
            bytesDownloaded = downloaded
            bytesTotal = total
            progress = ratio
            phase = currentPhase
            activeFileName = fileName
        }
        val payload = LinkedHashMap(status())
        if (fileName != null) payload["fileName"] = fileName
        callback?.invoke(payload)
    }

    private fun finishWithError(error: String, callback: ((Map<String, Any?>) -> Unit)?) {
        synchronized(stateLock) {
            active = false
            phase = "error"
            lastError = error
            activeFileName = null
        }
        callback?.invoke(status())
    }

    private fun finishCancelled(callback: ((Map<String, Any?>) -> Unit)?) {
        synchronized(stateLock) {
            active = false
            phase = "idle"
            activeFileName = null
        }
        callback?.invoke(status())
    }

    private fun finishReady(callback: ((Map<String, Any?>) -> Unit)?) {
        synchronized(stateLock) {
            active = false
            phase = "ready"
            progress = 1.0
            lastError = null
            activeFileName = null
        }
        callback?.invoke(status())
    }

    private fun throwIfCancelled() {
        if (cancelRequested.get() || Thread.currentThread().isInterrupted) {
            throw IOException("cancelled")
        }
    }

    private fun runDownload(onProgress: ((Map<String, Any?>) -> Unit)?) {
        try {
            modelsRoot.mkdirs()
            val freeBytes = runCatching {
                StatFs(modelsRoot.absolutePath).availableBytes
            }.getOrDefault(0L)
            if (freeBytes < MIN_FREE_BYTES) {
                finishWithError("insufficient_storage", onProgress)
                return
            }

            stagingDir.mkdirs()
            val configFile = File(stagingDir, "config.json")
            downloadPlainFile(
                url = joinUrl(sourceBaseUrl, "config.json"),
                target = configFile,
                resume = false,
                expectedBytes = -1L,
            )
            throwIfCancelled()
            val manifest = parseManifest(configFile.readText(Charsets.UTF_8))
            val entries = LinkedHashMap(manifest.files)
            if (!entries.containsKey("tokenizer.json")) {
                entries["tokenizer.json"] = BundleEntry(
                    name = "tokenizer.json",
                    bytes = -1L,
                    sha256 = "",
                    asset = "tokenizer.json",
                    encoding = "raw",
                    assetBytes = -1L,
                    assetSha256 = "",
                )
            }

            var totalBytes = 0L
            entries.values.forEach { entry ->
                if (entry.assetBytes > 0L) totalBytes += entry.assetBytes
            }
            var completedBytes = 0L
            val unpackedDir = File(stagingDir, "unpacked")
            if (unpackedDir.exists()) unpackedDir.deleteRecursively()
            unpackedDir.mkdirs()

            updateProgress(onProgress, 0L, totalBytes, "config.json")

            entries.values.forEachIndexed { index, entry ->
                throwIfCancelled()
                validateBundlePath(entry.name)
                validateBundlePath(entry.asset)
                val partFile = safeChild(stagingDir, entry.asset + ".part")
                partFile.parentFile?.mkdirs()
                val fileBaseBytes = completedBytes
                val initialOffset = preparePartialFile(partFile, entry.assetBytes)
                updateProgress(onProgress, fileBaseBytes + initialOffset, totalBytes, entry.asset)
                downloadAsset(
                    url = joinUrl(sourceBaseUrl, entry.asset),
                    target = partFile,
                    expectedBytes = entry.assetBytes,
                    initialOffset = initialOffset,
                ) { writtenBytes ->
                    throwIfCancelled()
                    updateProgress(
                        onProgress,
                        fileBaseBytes + writtenBytes,
                        totalBytes,
                        entry.asset,
                    )
                }
                throwIfCancelled()
                verifyPackedAsset(partFile, entry)
                if (entry.assetBytes >= 0L) {
                    completedBytes = fileBaseBytes + entry.assetBytes
                }

                val targetFile = safeChild(unpackedDir, entry.name)
                val unpackProgress = ((index + 1).toDouble() / entries.size.toDouble()).coerceIn(0.0, 1.0)
                synchronized(stateLock) {
                    phase = "unpacking"
                    progress = unpackProgress
                    activeFileName = entry.name
                }
                val unpackPayload = LinkedHashMap(status())
                unpackPayload["fileName"] = entry.name
                onProgress?.invoke(unpackPayload)

                restorePackedFile(
                    source = partFile,
                    target = targetFile,
                    encoding = entry.encoding,
                    expectedBytes = entry.bytes,
                    expectedSha256 = entry.sha256,
                    blockBytes = manifest.storageBlockBytes,
                    cancelRequested = cancelRequested,
                )
                partFile.delete()
                throwIfCancelled()
            }

            val finalConfig = File(unpackedDir, "config.json")
            finalConfig.writeText(manifest.configJson, Charsets.UTF_8)
            verifyRuntimeFilesOrThrow(unpackedDir)
            writeReadyMarker(unpackedDir)
            swapIntoPlace(unpackedDir)
            finishReady(onProgress)
        } catch (error: Throwable) {
            if (cancelRequested.get() || error.message == "cancelled") {
                finishCancelled(onProgress)
            } else {
                Log.w(TAG, "Model download failed", error)
                finishWithError(error.message ?: error.javaClass.simpleName, onProgress)
            }
        } finally {
            downloadThread = null
        }
    }

    private fun preparePartialFile(partFile: File, expectedBytes: Long): Long {
        if (!partFile.exists() || expectedBytes < 0L) return 0L
        val length = partFile.length()
        return when {
            length in 1 until expectedBytes -> length
            length == expectedBytes -> length
            length > expectedBytes -> {
                partFile.delete()
                0L
            }
            else -> 0L
        }
    }

    private fun verifyPackedAsset(partFile: File, entry: BundleEntry) {
        if (entry.assetBytes >= 0L && partFile.length() != entry.assetBytes) {
            throw IOException("Packed model file size mismatch: ${entry.asset}")
        }
        if (entry.assetSha256.isNotEmpty() &&
            !sha256Hex(partFile).equals(entry.assetSha256, ignoreCase = true)
        ) {
            throw IOException("Packed model file checksum mismatch: ${entry.asset}")
        }
    }

    private fun verifyRuntimeFilesOrThrow(unpackedDir: File) {
        val missing = listOf(
            "config.json",
            "frontend.f32",
            "tokenizer.json",
            "encoder/model.onnx",
            "encoder/model.onnx.data",
            "cache_init/model.onnx",
            "cache_init/model.onnx.data",
            "decoder/model.onnx",
            "decoder/model.onnx.data",
        ).filter { !File(unpackedDir, it).isFile }
        if (missing.isNotEmpty()) {
            throw IOException("Missing unpacked model files: ${missing.joinToString(",")}")
        }
    }

    private fun writeReadyMarker(unpackedDir: File) {
        val bytes = directoryBytes(unpackedDir)
        val marker = JSONObject()
            .put("version", 1)
            .put("model", "cohere-transcribe-2.0-nano")
            .put("ready", true)
            .put("bytes", bytes)
            .toString()
        val tmp = File(unpackedDir, "ready.json.tmp")
        val ready = File(unpackedDir, "ready.json")
        tmp.writeText(marker + "\n", Charsets.UTF_8)
        if (ready.exists()) ready.delete()
        if (!tmp.renameTo(ready)) {
            tmp.copyTo(ready, overwrite = true)
            tmp.delete()
        }
    }

    private fun swapIntoPlace(unpackedDir: File) {
        val backup = File(modelsRoot, "$MODEL_ID.old-${System.nanoTime()}")
        var movedOld = false
        if (modelDir.exists()) {
            if (!modelDir.renameTo(backup)) {
                throw IOException("Unable to replace existing model directory")
            }
            movedOld = true
        }
        if (!unpackedDir.renameTo(modelDir)) {
            if (movedOld) backup.renameTo(modelDir)
            throw IOException("Unable to install downloaded model directory")
        }
        if (movedOld) backup.deleteRecursively()
    }

    private fun openConnection(url: String, offset: Long): HttpURLConnection {
        var currentUrl = url
        var hops = 0
        while (hops < 8) {
            val conn = (URL(currentUrl).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                instanceFollowRedirects = false
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = READ_TIMEOUT_MS
                setRequestProperty("User-Agent", "peers-bridge-android/1.0")
                setRequestProperty("Accept-Encoding", "identity")
                if (offset > 0L) setRequestProperty("Range", "bytes=$offset-")
            }
            when (val code = conn.responseCode) {
                in 300..399 -> {
                    val location = conn.getHeaderField("Location")?.trim().orEmpty()
                    conn.disconnect()
                    if (location.isEmpty()) throw IOException("HTTP $code redirect without Location")
                    currentUrl = URL(URL(currentUrl), location).toString()
                    hops++
                }
                else -> return conn
            }
        }
        throw IOException("Too many HTTP redirects")
    }

    private fun downloadPlainFile(
        url: String,
        target: File,
        resume: Boolean,
        expectedBytes: Long,
    ) {
        target.parentFile?.mkdirs()
        val offset = if (resume && target.exists()) target.length() else 0L
        downloadAsset(url, target, expectedBytes, offset) { }
    }

    private fun downloadAsset(
        url: String,
        target: File,
        expectedBytes: Long,
        initialOffset: Long,
        onBytes: (Long) -> Unit,
    ) {
        var offset = initialOffset
        if (expectedBytes >= 0L && offset == expectedBytes && target.exists()) {
            onBytes(offset)
            return
        }
        var conn = openConnection(url, offset)
        var code = conn.responseCode
        if (code == HttpURLConnection.HTTP_PARTIAL && offset > 0L) {
            // Resume into the existing partial file.
        } else if (code == HttpURLConnection.HTTP_OK) {
            if (offset > 0L) {
                offset = 0L
                target.delete()
            }
        } else if (code == 416 && expectedBytes >= 0L && target.length() == expectedBytes) {
            conn.disconnect()
            onBytes(offset)
            return
        } else {
            conn.disconnect()
            throw IOException("Model download failed (HTTP $code)")
        }

        val append = offset > 0L
        try {
            conn.inputStream.use { input ->
                FileOutputStream(target, append).use { output ->
                    val buffer = ByteArray(COPY_BUFFER_BYTES)
                    var written = offset
                    while (true) {
                        throwIfCancelled()
                        val read = input.read(buffer)
                        if (read < 0) break
                        if (read > 0) {
                            output.write(buffer, 0, read)
                            written += read
                            if (expectedBytes >= 0L && written > expectedBytes) {
                                throw IOException("Packed model file is larger than expected")
                            }
                            onBytes(written)
                        }
                    }
                    output.flush()
                    if (expectedBytes >= 0L && written != expectedBytes) {
                        throw IOException("Packed model file truncated")
                    }
                }
            }
        } finally {
            conn.disconnect()
        }
    }
}
