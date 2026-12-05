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

class WebLoginActivity : Activity() {
    companion object {
        const val EXTRA_HUB_URL = "hub_url"
        const val EXTRA_COOKIE = "cookie"
    }

    private lateinit var webView: WebView
    private var hubOrigin = ""
    private var hubHost = ""
    private var sawExternalAuth = false
    private var completed = false
    private var verifying = false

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
        val scheme = parsed.scheme ?: "https"
        val portSuffix = if (parsed.port > 0) ":${parsed.port}" else ""
        hubOrigin = "$scheme://$hubHost$portSuffix"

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
                clearHubAccessCookies(clearAll = true)
                loadHubLoginPage()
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
            settings.userAgentString = ua.replace("; wv", "").replace("Version/4.0 ", "")
        }

        val cookieManager = CookieManager.getInstance()
        cookieManager.setAcceptCookie(true)
        cookieManager.setAcceptThirdPartyCookies(webView, true)

        // Clear stale/expired hub CF_Authorization cookies before starting so we never
        // bounce straight back with an expired cached session or cached /dashboard HTML.
        webView.clearCache(true)
        clearHubAccessCookies(clearAll = false)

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
                val loadedUri = try {
                    Uri.parse(loaded)
                } catch (_: Exception) {
                    null
                }
                val loadedHost = loadedUri?.host.orEmpty().lowercase()
                val loadedPath = loadedUri?.path.orEmpty().lowercase()

                if (loadedHost != hubHost ||
                    loadedPath.contains("/cdn-cgi/access") ||
                    loadedPath.contains("/login") ||
                    loadedPath.contains("/oauth")
                ) {
                    sawExternalAuth = true
                    return
                }

                cookieManager.flush()
                val cookies = cookieManager.getCookie(hubOrigin).orEmpty().trim()
                val hasCfAuth = cookies.contains("CF_Authorization=")
                val returnedToHub = loadedHost == hubHost &&
                    !loadedPath.contains("/cdn-cgi/access") &&
                    !loadedPath.contains("/login")

                if (returnedToHub && (hasCfAuth || (sawExternalAuth && cookies.isNotEmpty()))) {
                    verifyHubAccessBeforeFinishing()
                }
            }
        }

        root.addView(topBar)
        root.addView(progressBar)
        root.addView(webView)
        setContentView(root)

        loadHubLoginPage()
    }

    private fun clearHubAccessCookies(clearAll: Boolean) {
        val cm = CookieManager.getInstance()
        if (clearAll) {
            cm.removeAllCookies(null)
            cm.flush()
            return
        }
        // Expire stale Cloudflare Access session cookies on the hub host while preserving
        // upstream IdP cookies (e.g. Google) so SSO re-issuance is fast and never bounces
        // with an expired token.
        for (name in listOf("CF_Authorization", "CF_AppSession")) {
            cm.setCookie(hubOrigin, "$name=; Max-Age=0; Path=/; Secure")
            cm.setCookie(hubOrigin, "$name=; Expires=Thu, 01 Jan 1970 00:00:01 GMT; Path=/; Secure")
            if (hubHost.isNotEmpty()) {
                cm.setCookie(hubOrigin, "$name=; Max-Age=0; Path=/; Domain=$hubHost; Secure")
            }
        }
        cm.flush()
    }

    private fun loadHubLoginPage() {
        verifying = false
        val target = "${hubOrigin.trimEnd('/')}/dashboard?_cf_login=${System.currentTimeMillis()}"
        webView.loadUrl(target)
    }

    /**
     * Proves the newly issued cookie actually passes Cloudflare Access on an API
     * endpoint (`/api/version`) before auto-closing the login screen.
     */
    private fun verifyHubAccessBeforeFinishing() {
        if (completed || verifying) return
        verifying = true
        val probeJs = """
            (function(){
              fetch('/api/version', { credentials: 'include', cache: 'no-store', redirect: 'manual' })
                .then(function(r){
                  var ct = (r.headers.get('content-type') || '').toLowerCase();
                  var passed = (r.type !== 'opaqueredirect') && !ct.includes('text/html') && (r.status === 200 || r.status === 401 || r.status === 403);
                  window.__peersAuthCheck = passed ? 'PASS' : 'BLOCKED:' + r.status + ':' + ct;
                })
                .catch(function(e){ window.__peersAuthCheck = 'ERR:' + e; });
            })();
        """.trimIndent()
        webView.evaluateJavascript(probeJs, null)
        webView.postDelayed({ pollVerifyResult(0) }, 350)
    }

    private fun pollVerifyResult(attempt: Int) {
        if (completed || isFinishing || isDestroyed) return
        webView.evaluateJavascript("window.__peersAuthCheck || ''") { raw ->
            val v = raw?.trim('"').orEmpty()
            if (v == "PASS") {
                verifying = false
                val cm = CookieManager.getInstance()
                cm.flush()
                val cookies = cm.getCookie(hubOrigin).orEmpty().trim()
                if (cookies.isNotEmpty()) {
                    finishWithCookie(cookies)
                }
            } else if (v.isEmpty() && attempt < 12) {
                webView.postDelayed({ pollVerifyResult(attempt + 1) }, 250)
            } else {
                // Cookie did not pass Cloudflare Access — keep WebView open so user can sign in.
                verifying = false
            }
        }
    }

    private fun completeWithCurrentCookies() {
        val cookieManager = CookieManager.getInstance()
        cookieManager.flush()
        val cookies = cookieManager.getCookie(hubOrigin).orEmpty().trim()
        if (cookies.isNotEmpty()) {
            finishWithCookie(cookies)
        } else {
            setResult(RESULT_CANCELED)
            finish()
        }
    }

    private fun finishWithCookie(cookie: String) {
        if (completed) return
        completed = true
        val data = Intent().apply { putExtra(EXTRA_COOKIE, cookie) }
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
