package si.insightflo.peers_bridge_mobile

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowInsets
import android.webkit.CookieManager
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import org.json.JSONObject

/**
 * Full-screen authenticated media player / viewer for peers-bridge Android app.
 *
 * Syncs the hub's Cloudflare Access `Cookie` into Android's [CookieManager]
 * before loading `<video>`, `<audio>`, or `<img>`, so media attachments play
 * smoothly right inside the app even behind Cloudflare Access or proxy auth.
 */
class MediaViewerActivity : Activity() {
    companion object {
        const val EXTRA_URL = "url"
        const val EXTRA_DOWNLOAD_URL = "download_url"
        const val EXTRA_TITLE = "title"
        const val EXTRA_KIND = "kind" // "video" | "audio" | "image" | "file"
        const val EXTRA_COOKIE = "cookie"
        const val EXTRA_AUTH_TOKEN = "auth_token"
        const val EXTRA_USER_AGENT = "user_agent"
        const val EXTRA_CF_CLIENT_ID = "cf_client_id"
        const val EXTRA_CF_CLIENT_SECRET = "cf_client_secret"
    }

    private var webView: WebView? = null

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)

        val mediaUrl = intent.getStringExtra(EXTRA_URL).orEmpty().trim()
        val downloadUrl = intent.getStringExtra(EXTRA_DOWNLOAD_URL).orEmpty().trim().ifEmpty { mediaUrl }
        val title = intent.getStringExtra(EXTRA_TITLE).orEmpty().ifEmpty { "미디어 보기" }
        val kind = intent.getStringExtra(EXTRA_KIND).orEmpty().ifEmpty { "video" }
        val cookie = intent.getStringExtra(EXTRA_COOKIE).orEmpty().trim()
        val authToken = intent.getStringExtra(EXTRA_AUTH_TOKEN).orEmpty().trim()
        val userAgent = intent.getStringExtra(EXTRA_USER_AGENT).orEmpty().trim()
        val cfClientId = intent.getStringExtra(EXTRA_CF_CLIENT_ID).orEmpty().trim()
        val cfClientSecret = intent.getStringExtra(EXTRA_CF_CLIENT_SECRET).orEmpty().trim()

        if (mediaUrl.isEmpty()) {
            finish()
            return
        }

        // Sync Cloudflare Access / session cookies into WebView CookieManager for the hub origin.
        val uri = Uri.parse(mediaUrl)
        val origin = "${uri.scheme ?: "https"}://${uri.authority.orEmpty()}"
        if (cookie.isNotEmpty() && origin.isNotEmpty()) {
            val cm = CookieManager.getInstance()
            cm.setAcceptCookie(true)
            for (part in cookie.split(";")) {
                val trimmed = part.trim()
                if (trimmed.contains("=")) {
                    cm.setCookie(origin, "$trimmed; Path=/; Secure")
                }
            }
            cm.flush()
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#0A0F18"))
            fitsSystemWindows = true
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT,
            )
            setOnApplyWindowInsetsListener { view, insets ->
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val bars = insets.getInsets(
                        WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
                    )
                    view.setPadding(bars.left, bars.top, bars.right, bars.bottom)
                } else {
                    @Suppress("DEPRECATION")
                    view.setPadding(
                        insets.systemWindowInsetLeft,
                        insets.systemWindowInsetTop,
                        insets.systemWindowInsetRight,
                        insets.systemWindowInsetBottom,
                    )
                }
                insets
            }
        }

        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setBackgroundColor(Color.parseColor("#0B101A"))
            setPadding(24, 20, 24, 20)
        }

        val closeBtn = Button(this).apply {
            text = "닫기"
            setTextColor(Color.parseColor("#E8EEF8"))
            setBackgroundColor(Color.TRANSPARENT)
            setOnClickListener { finish() }
        }

        val titleView = TextView(this).apply {
            text = title
            setTextColor(Color.parseColor("#E8EEF8"))
            textSize = 15f
            maxLines = 1
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                setMargins(12, 0, 12, 0)
            }
        }

        val saveBtn = Button(this).apply {
            text = "저장"
            setTextColor(Color.parseColor("#2DD4BF"))
            setBackgroundColor(Color.TRANSPARENT)
            setOnClickListener {
                enqueueDownload(downloadUrl, title, cookie, authToken, cfClientId, cfClientSecret, userAgent)
            }
        }

        topBar.addView(closeBtn)
        topBar.addView(titleView)
        topBar.addView(saveBtn)
        root.addView(topBar)

        val wv = WebView(this).apply {
            setBackgroundColor(Color.parseColor("#0A0F18"))
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.mediaPlaybackRequiresUserGesture = false
            settings.builtInZoomControls = (kind == "image")
            settings.displayZoomControls = false
            settings.loadWithOverviewMode = true
            settings.useWideViewPort = true
            if (userAgent.isNotEmpty()) {
                settings.userAgentString = userAgent
            }
            webChromeClient = WebChromeClient()
            webViewClient = WebViewClient()
            setDownloadListener { dlUrl, _, _, mime, _ ->
                enqueueDownload(dlUrl.ifBlank { downloadUrl }, title, cookie, authToken, cfClientId, cfClientSecret, userAgent, mime)
            }
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                0,
                1f,
            )
        }
        CookieManager.getInstance().setAcceptThirdPartyCookies(wv, true)
        webView = wv
        root.addView(wv)
        setContentView(root)
        root.requestApplyInsets()

        val safeSrc = JSONObject.quote(mediaUrl)
        val safeTitle = JSONObject.quote(title)
        val html = when (kind) {
            "video" -> """
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
  html,body{margin:0;height:100%;background:#0a0f18;display:flex;align-items:center;justify-content:center;color:#e8eef8;font-family:sans-serif}
  video{width:100%;max-height:100vh;background:#000;outline:none}
  .err{display:none;padding:20px;text-align:center;color:#fb7185;font-size:14px}
</style>
</head>
<body>
  <video id="v" controls autoplay playsinline preload="auto"></video>
  <div id="e" class="err">영상을 재생하지 못했습니다. 우측 상단 '저장' 버튼을 눌러 기기에 저장해 보세요.</div>
  <script>
    const v = document.getElementById('v');
    v.src = $safeSrc;
    v.onerror = () => { v.style.display='none'; document.getElementById('e').style.display='block'; };
  </script>
</body>
</html>
""".trimIndent()
            "audio" -> """
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
  html,body{margin:0;height:100%;background:#0a0f18;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:16px;color:#e8eef8;font-family:sans-serif;padding:24px;box-sizing:border-box}
  audio{width:100%;max-width:420px}
</style>
</head>
<body>
  <div id="t"></div>
  <audio id="a" controls autoplay></audio>
  <script>
    document.getElementById('t').textContent = $safeTitle;
    document.getElementById('a').src = $safeSrc;
  </script>
</body>
</html>
""".trimIndent()
            "image" -> """
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=5,user-scalable=yes">
<style>
  html,body{margin:0;min-height:100%;background:#0a0f18;display:flex;align-items:center;justify-content:center}
  img{max-width:100vw;max-height:100vh;object-fit:contain}
</style>
</head>
<body>
  <img id="im" alt="">
  <script>
    const im = document.getElementById('im');
    im.src = $safeSrc;
    im.alt = $safeTitle;
  </script>
</body>
</html>
""".trimIndent()
            else -> ""
        }

        if (html.isNotEmpty()) {
            wv.loadDataWithBaseURL("$origin/", html, "text/html", "utf-8", null)
        } else {
            val extraHeaders = mutableMapOf<String, String>()
            if (cfClientId.isNotEmpty()) extraHeaders["CF-Access-Client-Id"] = cfClientId
            if (cfClientSecret.isNotEmpty()) extraHeaders["CF-Access-Client-Secret"] = cfClientSecret
            wv.loadUrl(mediaUrl, extraHeaders)
        }
    }

    private fun enqueueDownload(
        url: String,
        filename: String,
        cookie: String,
        authToken: String,
        cfClientId: String,
        cfClientSecret: String,
        userAgent: String,
        mimeType: String = "",
    ) {
        Toast.makeText(this, "다운로드 중: $filename", Toast.LENGTH_SHORT).show()
        AttachmentDownloader.downloadAsync(
            context = this,
            url = url,
            filename = filename,
            mimeType = mimeType,
            cookie = cookie,
            authToken = authToken,
            cfClientId = cfClientId,
            cfClientSecret = cfClientSecret,
            userAgent = userAgent,
        ) { res ->
            if (res.ok) {
                Toast.makeText(this, "저장 완료 (Downloads): ${res.filename}", Toast.LENGTH_LONG).show()
            } else {
                Toast.makeText(this, "다운로드 실패: ${res.error}", Toast.LENGTH_LONG).show()
            }
        }
    }

    override fun onDestroy() {
        webView?.let {
            try {
                it.stopLoading()
                it.destroy()
            } catch (_: Throwable) {
            }
        }
        webView = null
        super.onDestroy()
    }
}
