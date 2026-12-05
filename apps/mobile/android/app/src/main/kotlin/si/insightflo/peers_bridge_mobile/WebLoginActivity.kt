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
            // Strip "; wv" marker so Google / Cloudflare Access OAuth flows allow in-app sign-in.
            val ua = settings.userAgentString.orEmpty()
            settings.userAgentString = ua.replace("; wv", "").replace("Version/4.0 ", "")
        }

        val cookieManager = CookieManager.getInstance()
        cookieManager.setAcceptCookie(true)
        cookieManager.setAcceptThirdPartyCookies(webView, true)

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
                }

                cookieManager.flush()
                val cookies = cookieManager.getCookie(hubOrigin).orEmpty().trim()
                val hasCfAuth = cookies.contains("CF_Authorization=")
                val returnedToHub = loadedHost == hubHost &&
                    !loadedPath.contains("/cdn-cgi/access") &&
                    !loadedPath.contains("/login")

                if (hasCfAuth && returnedToHub) {
                    finishWithCookie(cookies)
                } else if (sawExternalAuth && returnedToHub && cookies.isNotEmpty()) {
                    finishWithCookie(cookies)
                }
            }
        }

        root.addView(topBar)
        root.addView(progressBar)
        root.addView(webView)
        setContentView(root)

        val target = "${hubOrigin.trimEnd('/')}/dashboard"
        webView.loadUrl(target)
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
