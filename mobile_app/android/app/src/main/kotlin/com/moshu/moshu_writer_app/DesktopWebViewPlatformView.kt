package com.moshu.moshu_writer_app

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.view.View
import android.webkit.CookieManager
import android.webkit.DownloadListener
import android.webkit.URLUtil
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toast
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLDecoder
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

class DesktopWebViewFactory(
    private val activity: MainActivity,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val params = args as? Map<*, *>
        val url = params?.get("url")?.toString().orEmpty()
        return DesktopWebViewPlatformView(activity, context, url)
    }
}

@SuppressLint("SetJavaScriptEnabled")
class DesktopWebViewPlatformView(
    private val activity: MainActivity,
    context: Context,
    initialUrl: String,
) : PlatformView {
    private val webView: WebView = WebView(context)

    init {
        val cookieManager = CookieManager.getInstance()
        cookieManager.setAcceptCookie(true)
        try {
            cookieManager.setAcceptThirdPartyCookies(webView, true)
        } catch (_: Exception) {
        }

        webView.setBackgroundColor(Color.parseColor("#F9F9F8"))

        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            allowFileAccess = true
            allowContentAccess = true
            useWideViewPort = true
            loadWithOverviewMode = true
            builtInZoomControls = false
            displayZoomControls = false
            setSupportZoom(false)
            textZoom = 100
            cacheMode = WebSettings.LOAD_DEFAULT
            mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            javaScriptCanOpenWindowsAutomatically = true
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                try {
                    isAlgorithmicDarkeningAllowed = false
                } catch (_: Exception) {
                }
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                try {
                    @Suppress("DEPRECATION")
                    forceDark = WebSettings.FORCE_DARK_OFF
                } catch (_: Exception) {
                }
            }
        }

        webView.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                val uri = request?.url ?: return false
                val host = uri.host.orEmpty().lowercase()
                val loopback = "127." + "0.0.1"
                if (host == loopback || host == "localhost") {
                    return false
                }
                val target = uri.toString()
                if (target.startsWith("http://") || target.startsWith("https://")) {
                    try {
                        val intent = Intent(Intent.ACTION_VIEW, uri).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        activity.startActivity(intent)
                        return true
                    } catch (_: Exception) {
                    }
                }
                return false
            }
        }

        webView.webChromeClient = object : WebChromeClient() {
            override fun onShowFileChooser(
                webView: WebView?,
                filePathCallback: ValueCallback<Array<Uri>>,
                fileChooserParams: FileChooserParams?,
            ): Boolean {
                return activity.launchFileChooser(filePathCallback, fileChooserParams)
            }
        }

        webView.setDownloadListener(DownloadListener { url, _, contentDisposition, mimeType, _ ->
            if (url.isNullOrBlank()) return@DownloadListener
            val guessedName = try {
                val utf8M = Regex("filename\\*=UTF-8''([^;\\n]+)", RegexOption.IGNORE_CASE).find(contentDisposition.orEmpty())
                if (utf8M != null) {
                    URLDecoder.decode(utf8M.groupValues[1].trim(), "UTF-8")
                } else {
                    URLUtil.guessFileName(url, contentDisposition, mimeType)
                }
            } catch (_: Exception) {
                "export.txt"
            }
            if (url.startsWith("http://127.0.0.1") || url.startsWith("http://localhost")) {
                Thread {
                    try {
                        val conn = URL(url).openConnection() as HttpURLConnection
                        conn.connectTimeout = 10000
                        conn.readTimeout = 30000
                        val bytes = conn.inputStream.use { it.readBytes() }
                        conn.disconnect()
                        activity.saveBytesToPublicDownloads(
                            filename = guessedName,
                            bytes = bytes,
                            mimeType = if (!mimeType.isNullOrBlank()) mimeType else activity.guessMimeType(guessedName),
                            showToast = true,
                        )
                    } catch (e: Exception) {
                        activity.runOnUiThread {
                            Toast.makeText(activity.applicationContext, "文件保存失败：${e.message}", Toast.LENGTH_LONG).show()
                        }
                    }
                }.start()
            }
        })

        if (initialUrl.isNotEmpty()) {
            webView.loadUrl(initialUrl)
        }
    }

    override fun getView(): View = webView

    override fun dispose() {
        try {
            webView.stopLoading()
            webView.loadUrl("about:blank")
            webView.removeAllViews()
            webView.destroy()
        } catch (_: Exception) {
        }
    }
}
