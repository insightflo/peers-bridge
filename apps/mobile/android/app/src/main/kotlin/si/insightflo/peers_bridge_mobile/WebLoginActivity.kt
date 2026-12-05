package si.insightflo.peers_bridge_mobile

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.atomic.AtomicInteger

class WebLoginActivity : Activity() {
    companion object {
        const val EXTRA_HUB_URL = "hub_url"
        const val EXTRA_COOKIE = "cookie"
        const val EXTRA_USER_AGENT = "user_agent"
        const val EXTRA_FINAL_ORIGIN = "final_origin"
    }

    private lateinit var webView: WebView
    private lateinit var statusView: TextView
    private var hubOrigin = ""
    private var effectiveOrigin = ""
    private var hubHost = ""
    private var webViewUa = ""
    private var sawExternalAuth = false
    private var completed = false
    private var verifying = false
    private var lastLoadedUrl = ""

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val rawUrl = intent.getStringExtra(EXTRA_HUB_URL)?.trim().orEmpty()
        if (rawUrl.isEmpty()) {
            setResult(RESULT_CANCELED)
            finish()
            return
        }
        val parsed = Uri.parse(rawUrl)
        hubHost = parsed.host.orEmpty().lowercase()
        val scheme = parsed.scheme?.lowercase() ?: "https"
        val portSuffix = if (parsed.port > 0) ":${parsed.port}" else ""
        hubOrigin = "$scheme://$hubHost$portSuffix"
        effectiveOrigin = hubOrigin

        val density = resources.displayMetrics.density
        fun dp(v: Int): Int = (v * density).toInt()

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0B101A"))
            fitsSystemWindows = true
        }

        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#111827"))
            setPadding(dp(12), dp(8), dp(10), dp(8))
        }

        val titleView = TextView(this).apply {
            text = "🔐 서비스 로그인 ($hubHost)"
            setTextColor(Color.WHITE)
            textSize = 14f
            layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
        }

        val resetBtn = Button(this).apply {
            text = "세션 초기화"
            setOnClickListener {
                setStatus("세션을 초기화하고 로그인 페이지를 다시 여는 중…", "#F59E0B")
                clearHubAccessCookies(clearAll = true) {
                    loadHubLoginPage()
                }
            }
        }

        val doneBtn = Button(this).apply {
            text = "완료"
            setOnClickListener { completeWithCurrentCookies() }
        }

        val cancelBtn = Button(this).apply {
            text = "닫기"
            setOnClickListener {
                setResult(RESULT_CANCELED)
                finish()
            }
        }

        topBar.addView(titleView)
        topBar.addView(resetBtn)
        topBar.addView(doneBtn)
        topBar.addView(cancelBtn)

        statusView = TextView(this).apply {
            text = "로그인 페이지 준비 중…"
            setTextColor(Color.parseColor("#94A3B8"))
            setBackgroundColor(Color.parseColor("#0F172A"))
            textSize = 11.5f
            setPadding(dp(12), dp(5), dp(12), dp(5))
        }

        val progressBar = ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal).apply {
            max = 100
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(3),
            )
        }

        webView = WebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.databaseEnabled = true
            settings.cacheMode = WebSettings.LOAD_NO_CACHE
            // Strip "; wv" marker so Google / Cloudflare Access OAuth flows allow in-app sign-in.
            val ua = settings.userAgentString.orEmpty()
            val cleanUa = ua.replace("; wv", "").replace("Version/4.0 ", "")
            settings.userAgentString = cleanUa
            webViewUa = cleanUa
        }

        val cookieManager = CookieManager.getInstance()
        cookieManager.setAcceptCookie(true)
        cookieManager.setAcceptThirdPartyCookies(webView, true)
        webView.clearCache(true)

        webView.webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView?, newProgress: Int) {
                progressBar.progress = newProgress
                progressBar.visibility = if (newProgress in 1..99) View.VISIBLE else View.INVISIBLE
            }
        }

        webView.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(
                view: WebView?,
                request: WebResourceRequest?,
            ): Boolean {
                val u = request?.url ?: return false
                val s = u.scheme?.lowercase().orEmpty()
                return s != "http" && s != "https"
            }

            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                val loaded = url.orEmpty()
                lastLoadedUrl = loaded
                val loadedUri = try {
                    Uri.parse(loaded)
                } catch (_: Exception) {
                    null
                }
                val loadedScheme = loadedUri?.scheme?.lowercase().orEmpty()
                val loadedHost = loadedUri?.host.orEmpty().lowercase()
                val loadedPath = loadedUri?.path.orEmpty().lowercase()

                if (loadedHost != hubHost ||
                    loadedPath.contains("/cdn-cgi/access") ||
                    loadedPath.contains("/login") ||
                    loadedPath.contains("/oauth")
                ) {
                    sawExternalAuth = true
                    if (loadedHost.isNotEmpty()) {
                        setStatus("외부 인증 진행 중 ($loadedHost)…", "#94A3B8")
                    }
                    return
                }

                // If hubUrl started as http:// and Cloudflare redirected to https://,
                // track the upgraded HTTPS origin so Secure cookies and HubApiClient match.
                if (loadedScheme == "https" && loadedHost == hubHost) {
                    val loadedPort = if (loadedUri != null && loadedUri.port > 0) ":${loadedUri.port}" else ""
                    effectiveOrigin = "https://$loadedHost$loadedPort"
                }

                cookieManager.flush()
                val cleanCookie = extractCleanHubCookie(loaded)
                val hasCfAuth = hasValidCfAuthJwt(cleanCookie)
                val returnedToHub = loadedHost == hubHost &&
                    !loadedPath.contains("/cdn-cgi/access") &&
                    !loadedPath.contains("/login")

                if (returnedToHub && (hasCfAuth || (sawExternalAuth && cleanCookie.isNotEmpty()))) {
                    verifyCookieOutsideWebView(cleanCookie, hasCfAuth)
                } else if (returnedToHub) {
                    setStatus("허브 페이지 로드됨 · 인증 쿠키 대기 중…", "#F59E0B")
                }
            }
        }

        root.addView(topBar)
        root.addView(statusView)
        root.addView(progressBar)
        root.addView(webView)
        setContentView(root)

        // Wait for async cookie-clear callbacks BEFORE loading the page so stale cookies
        // never race with the fresh Cloudflare Access login redirect.
        clearHubAccessCookies(clearAll = false) {
            loadHubLoginPage()
        }
    }

    private fun setStatus(text: String, hexColor: String) {
        if (isFinishing || isDestroyed) return
        runOnUiThread {
            if (!isFinishing && !isDestroyed) {
                statusView.text = text
                statusView.setTextColor(Color.parseColor(hexColor))
            }
        }
    }

    private fun clearHubAccessCookies(clearAll: Boolean, onDone: () -> Unit) {
        val cm = CookieManager.getInstance()
        if (clearAll) {
            cm.removeAllCookies {
                cm.flush()
                runOnUiThread { onDone() }
            }
            return
        }
        val targets = linkedSetOf(hubOrigin)
        if (hubHost.isNotEmpty()) {
            targets.add("https://$hubHost")
        }
        val ops = mutableListOf<Pair<String, String>>()
        for (origin in targets) {
            for (name in listOf("CF_Authorization", "CF_AppSession")) {
                ops.add(origin to "$name=; Max-Age=0; Path=/; Secure")
                ops.add(origin to "$name=; Expires=Thu, 01 Jan 1970 00:00:01 GMT; Path=/; Secure")
                if (hubHost.isNotEmpty()) {
                    ops.add(origin to "$name=; Max-Age=0; Path=/; Domain=$hubHost; Secure")
                }
            }
        }
        if (ops.isEmpty()) {
            cm.flush()
            onDone()
            return
        }
        val remaining = AtomicInteger(ops.size)
        for ((origin, cookieSpec) in ops) {
            cm.setCookie(origin, cookieSpec) {
                if (remaining.decrementAndGet() == 0) {
                    cm.flush()
                    runOnUiThread { onDone() }
                }
            }
        }
    }

    private fun loadHubLoginPage() {
        verifying = false
        val target = "${effectiveOrigin.trimEnd('/')}/dashboard?_cf_login=${System.currentTimeMillis()}"
        webView.loadUrl(target)
    }

    /**
     * Collects cookies across the loaded URL and HTTPS hub endpoints, drops empty
     * expired placeholders, deduplicates keys, and prefers a valid 3-part JWT for
     * `CF_Authorization`.
     */
    private fun extractCleanHubCookie(loadedUrl: String? = null): String {
        val cm = CookieManager.getInstance()
        cm.flush()
        val candidateUrls = linkedSetOf<String>()
        if (!loadedUrl.isNullOrBlank()) {
            candidateUrls.add(loadedUrl)
        }
        if (hubHost.isNotEmpty()) {
            candidateUrls.add("https://$hubHost/")
            candidateUrls.add("https://$hubHost/api/snapshot")
            candidateUrls.add("https://$hubHost/api/version")
            candidateUrls.add("https://$hubHost/dashboard")
        }
        if (effectiveOrigin.isNotEmpty()) {
            candidateUrls.add("${effectiveOrigin.trimEnd('/')}/")
            candidateUrls.add(effectiveOrigin)
        }
        if (hubOrigin.isNotEmpty()) {
            candidateUrls.add("${hubOrigin.trimEnd('/')}/")
            candidateUrls.add(hubOrigin)
        }

        val merged = LinkedHashMap<String, String>()
        for (u in candidateUrls) {
            val raw = cm.getCookie(u).orEmpty().trim()
            if (raw.isEmpty()) continue
            for (part in raw.split(";")) {
                val idx = part.indexOf('=')
                if (idx <= 0) continue
                val k = part.substring(0, idx).trim()
                val v = part.substring(idx + 1).trim()
                if (k.isEmpty() || v.isEmpty()) continue
                if (k == "CF_Authorization") {
                    val prev = merged[k]
                    val newLooksJwt = v.count { it == '.' } == 2 && v.length > 40
                    val prevLooksJwt = prev != null && prev.count { it == '.' } == 2 && prev.length > 40
                    if (prev == null || (newLooksJwt && !prevLooksJwt) || (newLooksJwt && prevLooksJwt)) {
                        merged[k] = v
                    }
                } else {
                    merged[k] = v
                }
            }
        }
        return merged.entries.joinToString("; ") { "${it.key}=${it.value}" }
    }

    private fun hasValidCfAuthJwt(cookieHeader: String): Boolean {
        for (part in cookieHeader.split(";")) {
            val idx = part.indexOf('=')
            if (idx <= 0) continue
            val k = part.substring(0, idx).trim()
            val v = part.substring(idx + 1).trim()
            if (k == "CF_Authorization" && v.count { it == '.' } == 2 && v.length > 40) {
                return true
            }
        }
        return false
    }

    /**
     * Proves the extracted `Cookie` string actually passes Cloudflare Access from a
     * non-WebView HTTP client (`HttpURLConnection`, matching Flutter `HubApiClient`)
     * BEFORE closing the login screen.
     */
    private fun verifyCookieOutsideWebView(cleanCookie: String, hasCfAuth: Boolean) {
        if (completed || verifying) return
        verifying = true
        setStatus(
            "🔄 API 연결 검증 중 (CF쿠키: ${if (hasCfAuth) "있음" else "없음"})…",
            "#38BDF8",
        )
        val probeUrl = "${effectiveOrigin.trimEnd('/')}/api/version"
        val ua = webViewUa.ifEmpty { "peers-bridge-mobile" }

        Thread {
            var passed = false
            var lastCode = 0
            var lastDetail = ""
            try {
                val conn = (URL(probeUrl).openConnection() as HttpURLConnection).apply {
                    requestMethod = "GET"
                    instanceFollowRedirects = false
                    connectTimeout = 8000
                    readTimeout = 8000
                    setRequestProperty("Accept", "application/json")
                    setRequestProperty("Cookie", cleanCookie)
                    setRequestProperty("User-Agent", ua)
                }
                try {
                    lastCode = conn.responseCode
                    val ct = (conn.contentType ?: "").lowercase()
                    val loc = (conn.getHeaderField("Location") ?: "").lowercase()
                    val isCfRedirect = lastCode in 300..399 &&
                        (loc.contains("cloudflareaccess") || loc.contains("/cdn-cgi/access"))
                    passed = !isCfRedirect &&
                        !ct.contains("text/html") &&
                        (lastCode == 200 || lastCode == 401 || lastCode == 403)
                    lastDetail = when {
                        isCfRedirect -> "HTTP $lastCode (Cloudflare 리다이렉트)"
                        ct.contains("text/html") -> "HTTP $lastCode (HTML 로그인 페이지)"
                        else -> "HTTP $lastCode"
                    }
                } finally {
                    conn.disconnect()
                }
            } catch (e: Exception) {
                lastDetail = e.javaClass.simpleName
            }

            runOnUiThread {
                verifying = false
                if (completed || isFinishing || isDestroyed) return@runOnUiThread
                if (passed) {
                    setStatus("✅ 인증 검증 성공 ($lastDetail) — 앱으로 연결합니다", "#34D399")
                    finishWithCookie(cleanCookie)
                } else {
                    setStatus(
                        "⚠️ 외부 API 검증 실패: $lastDetail · CF쿠키=${if (hasCfAuth) "있음" else "없음"} · [세션 초기화] 또는 [완료]를 눌러주세요",
                        "#FB7185",
                    )
                }
            }
        }.start()
    }

    private fun completeWithCurrentCookies() {
        val cleanCookie = extractCleanHubCookie(lastLoadedUrl)
        if (cleanCookie.isNotEmpty()) {
            finishWithCookie(cleanCookie)
        } else {
            setStatus("⚠️ 저장된 쿠키가 없습니다. 먼저 로그인을 완료해 주세요.", "#FB7185")
            setResult(RESULT_CANCELED)
            finish()
        }
    }

    private fun finishWithCookie(cookie: String) {
        if (completed) return
        completed = true
        val data = Intent().apply {
            putExtra(EXTRA_COOKIE, cookie)
            if (webViewUa.isNotEmpty()) {
                putExtra(EXTRA_USER_AGENT, webViewUa)
            }
            if (effectiveOrigin.isNotEmpty()) {
                putExtra(EXTRA_FINAL_ORIGIN, effectiveOrigin)
            }
        }
        setResult(RESULT_OK, data)
        finish()
    }

    override fun onDestroy() {
        try {
            webView.stopLoading()
            webView.destroy()
        } catch (_: Exception) {
        }
        super.onDestroy()
    }
}
