package com.moshu.moshu_writer_app

import android.annotation.SuppressLint
import android.app.Activity
import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Base64
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toast
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import java.io.File
import java.util.ArrayDeque

class MainActivity : FlutterActivity() {
    private val externalUrlChannel = "com.moshu.writer/external_url"
    private val webViewFetchChannel = "com.moshu.writer/webview_fetch"
    private val desktopWebViewType = "com.moshu.writer/desktop_webview"
    private val mainHandler = Handler(Looper.getMainLooper())
    private val fileChooserRequestCode = 19042
    private var pendingFilePathCallback: ValueCallback<Array<Uri>>? = null

    private data class FetchJob(
        val url: String,
        val readyJs: String,
        val timeoutMs: Long,
        val userAgent: String,
        val result: MethodChannel.Result,
        val evalJs: String = "",
        val reuseWarmKey: String = "",
    )

    private val fetchQueue = ArrayDeque<FetchJob>()
    private var fetchRunning = false
    private var activeWebView: WebView? = null
    private val warmWebViews = HashMap<String, WebView>()
    private val warmWebViewUrls = HashMap<String, String>()
    private val warmWebViewUa = HashMap<String, String>()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Register embedded Desktop WebView PlatformView for Android large screens (>= 840dp)
        flutterEngine.platformViewsController.registry.registerViewFactory(
            desktopWebViewType,
            DesktopWebViewFactory(this)
        )

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, externalUrlChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "openUrl" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    if (url.startsWith("http://") || url.startsWith("https://")) {
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                "saveToDownloads" -> {
                    val rawName = call.argument<String>("filename")?.trim().orEmpty()
                    val content = call.argument<String>("content") ?: ""
                    val showToast = call.argument<Boolean>("showToast") ?: true
                    val safeName = rawName.replace(Regex("[\\\\/:*?\"<>|]+"), "_").ifEmpty { "export.txt" }
                    val mime = guessMimeType(safeName)
                    try {
                        deleteExistingPublicDownloadIfPresent(safeName)
                        val savedDisplayPath = saveBytesToPublicDownloads(safeName, content.toByteArray(Charsets.UTF_8), mime, showToast)
                        result.success(savedDisplayPath)
                    } catch (e: Exception) {
                        result.error("SAVE_FAILED", e.message ?: "Failed to save to Downloads", null)
                    }
                }
                "saveBytesToDownloads" -> {
                    val rawName = call.argument<String>("filename")?.trim().orEmpty()
                    val b64 = call.argument<String>("base64") ?: ""
                    val showToast = call.argument<Boolean>("showToast") ?: true
                    val safeName = rawName.replace(Regex("[\\\\/:*?\"<>|]+"), "_").ifEmpty { "export.bin" }
                    val mime = guessMimeType(safeName)
                    try {
                        val bytes = Base64.decode(b64, Base64.DEFAULT)
                        deleteExistingPublicDownloadIfPresent(safeName)
                        val savedDisplayPath = saveBytesToPublicDownloads(safeName, bytes, mime, showToast)
                        result.success(savedDisplayPath)
                    } catch (e: Exception) {
                        result.error("SAVE_FAILED", e.message ?: "Failed to save binary to Downloads", null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, webViewFetchChannel).setMethodCallHandler { call, result ->
            when (call.method) {
                "fetchDom" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    if (!url.startsWith("http://") && !url.startsWith("https://")) {
                        result.error("INVALID_URL", "URL must start with http/https", null)
                        return@setMethodCallHandler
                    }
                    val readyJs = call.argument<String>("readyJs")?.trim().orEmpty()
                    val timeoutMs = (call.argument<Int>("timeoutMs") ?: 18000).coerceIn(4000, 35000).toLong()
                    val userAgent = call.argument<String>("userAgent")?.trim().orEmpty()
                    mainHandler.post {
                        fetchQueue.addLast(FetchJob(url, readyJs, timeoutMs, userAgent, result))
                        pumpFetchQueue()
                    }
                }
                "evalInPage" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    val evalJs = call.argument<String>("js")?.trim().orEmpty()
                    val warmKey = call.argument<String>("warmKey")?.trim().orEmpty()
                    if (!url.startsWith("http://") && !url.startsWith("https://")) {
                        result.error("INVALID_URL", "URL must start with http/https", null)
                        return@setMethodCallHandler
                    }
                    if (evalJs.isEmpty()) {
                        result.error("EMPTY_JS", "js must not be empty", null)
                        return@setMethodCallHandler
                    }
                    val timeoutMs = (call.argument<Int>("timeoutMs") ?: 15000).coerceIn(4000, 35000).toLong()
                    val userAgent = call.argument<String>("userAgent")?.trim().orEmpty()
                    mainHandler.post {
                        fetchQueue.addLast(
                            FetchJob(
                                url = url,
                                readyJs = "",
                                timeoutMs = timeoutMs,
                                userAgent = userAgent,
                                result = result,
                                evalJs = evalJs,
                                reuseWarmKey = warmKey,
                            )
                        )
                        pumpFetchQueue()
                    }
                }
                "getCookies" -> {
                    val url = call.argument<String>("url")?.trim().orEmpty()
                    val cookie = try {
                        CookieManager.getInstance().getCookie(url).orEmpty()
                    } catch (_: Exception) {
                        ""
                    }
                    result.success(cookie)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun guessMimeType(filename: String): String {
        val low = filename.lowercase()
        return when {
            low.endsWith(".md") -> "text/markdown"
            low.endsWith(".txt") || low.endsWith(".log") -> "text/plain"
            low.endsWith(".json") -> "application/json"
            low.endsWith(".gz") -> "application/gzip"
            low.endsWith(".epub") -> "application/epub+zip"
            low.endsWith(".zip") -> "application/zip"
            else -> "application/octet-stream"
        }
    }

    private fun deleteExistingPublicDownloadIfPresent(safeName: String) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        val relDir = Environment.DIRECTORY_DOWNLOADS + "/墨枢作家助手"
        try {
            val resolver = applicationContext.contentResolver
            resolver.delete(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                "${MediaStore.Downloads.DISPLAY_NAME} = ? AND (${MediaStore.Downloads.RELATIVE_PATH} = ? OR ${MediaStore.Downloads.RELATIVE_PATH} = ?)",
                arrayOf(safeName, relDir, "$relDir/"),
            )
        } catch (_: Exception) {
        }
    }

    fun saveBytesToPublicDownloads(
        filename: String,
        bytes: ByteArray,
        mimeType: String = guessMimeType(filename),
        showToast: Boolean = true,
    ): String {
        val safeName = filename.replace(Regex("[\\\\/:*?\"<>|]+"), "_").trim().ifEmpty { "export.txt" }
        val displayPath: String = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val relDir = Environment.DIRECTORY_DOWNLOADS + "/墨枢作家助手"
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, safeName)
                put(MediaStore.Downloads.MIME_TYPE, mimeType)
                put(MediaStore.Downloads.RELATIVE_PATH, relDir)
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val resolver = applicationContext.contentResolver
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert returned null")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    out.write(bytes)
                    out.flush()
                } ?: throw IllegalStateException("Cannot open MediaStore output stream")
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            } catch (e: Exception) {
                try {
                    resolver.delete(uri, null, null)
                } catch (_: Exception) {
                }
                throw e
            }
            var actualName = safeName
            try {
                resolver.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        val n = c.getString(0)
                        if (!n.isNullOrBlank()) actualName = n
                    }
                }
            } catch (_: Exception) {
            }
            "内部存储/$relDir/$actualName"
        } else {
            @Suppress("DEPRECATION")
            val dlRoot = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            val subDir = File(dlRoot, "墨枢作家助手")
            if (!subDir.exists()) subDir.mkdirs()
            val outFile = File(subDir, safeName)
            outFile.writeBytes(bytes)
            outFile.absolutePath
        }
        if (showToast) {
            mainHandler.post {
                try {
                    Toast.makeText(applicationContext, "已保存至：$displayPath", Toast.LENGTH_LONG).show()
                } catch (_: Exception) {
                }
            }
        }
        return displayPath
    }

    fun launchFileChooser(
        filePathCallback: ValueCallback<Array<Uri>>,
        fileChooserParams: WebChromeClient.FileChooserParams?,
    ): Boolean {
        try {
            pendingFilePathCallback?.onReceiveValue(null)
        } catch (_: Exception) {
        }
        pendingFilePathCallback = filePathCallback
        return try {
            val intent = fileChooserParams?.createIntent() ?: Intent(Intent.ACTION_GET_CONTENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "*/*"
            }
            startActivityForResult(intent, fileChooserRequestCode)
            true
        } catch (_: Exception) {
            pendingFilePathCallback = null
            false
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == fileChooserRequestCode) {
            val cb = pendingFilePathCallback
            pendingFilePathCallback = null
            if (cb != null) {
                val results: Array<Uri>? = when {
                    resultCode != Activity.RESULT_OK || data == null -> null
                    data.clipData != null -> {
                        val clip = data.clipData!!
                        Array(clip.itemCount) { i -> clip.getItemAt(i).uri }
                    }
                    data.data != null -> arrayOf(data.data!!)
                    else -> null
                }
                cb.onReceiveValue(results)
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onDestroy() {
        try {
            pendingFilePathCallback?.onReceiveValue(null)
            pendingFilePathCallback = null
            activeWebView?.let { wv ->
                (wv.parent as? ViewGroup)?.removeView(wv)
                wv.stopLoading()
                wv.destroy()
            }
            activeWebView = null
            for (wv in warmWebViews.values) {
                try {
                    (wv.parent as? ViewGroup)?.removeView(wv)
                    wv.stopLoading()
                    wv.destroy()
                } catch (_: Exception) {
                }
            }
            warmWebViews.clear()
            warmWebViewUrls.clear()
            warmWebViewUa.clear()
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    private fun pumpFetchQueue() {
        if (fetchRunning) return
        val job = fetchQueue.pollFirst() ?: return
        fetchRunning = true
        if (job.evalJs.isNotEmpty()) {
            executeEvalInPageJob(job)
        } else {
            executeFetchJob(job)
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun executeEvalInPageJob(job: FetchJob) {
        if (isFinishing || isDestroyed) {
            job.result.error("ACTIVITY_DESTROYED", "Activity is not available", null)
            fetchRunning = false
            pumpFetchQueue()
            return
        }

        val warmKey = job.reuseWarmKey.ifEmpty { "default_eval" }
        var settled = false
        var pollRunnable: Runnable? = null
        var timeoutRunnable: Runnable? = null

        val cookieManager = CookieManager.getInstance()
        cookieManager.setAcceptCookie(true)

        val existingWv = warmWebViews[warmKey]
        val existingUrl = warmWebViewUrls[warmKey].orEmpty()
        val targetOriginPrefix = try {
            val u = Uri.parse(job.url)
            "${u.scheme}://${u.host}"
        } catch (_: Exception) {
            job.url
        }
        val canReuse = existingWv != null && existingUrl.startsWith(targetOriginPrefix)

        val webView: WebView = if (canReuse) {
            existingWv!!
        } else {
            if (existingWv != null) {
                try {
                    (existingWv.parent as? ViewGroup)?.removeView(existingWv)
                    existingWv.stopLoading()
                    existingWv.destroy()
                } catch (_: Exception) {
                }
                warmWebViews.remove(warmKey)
                warmWebViewUrls.remove(warmKey)
                warmWebViewUa.remove(warmKey)
            }
            val created = try {
                WebView(this@MainActivity)
            } catch (e: Exception) {
                job.result.error("WEBVIEW_INIT_FAILED", e.message ?: "WebView init failed", null)
                fetchRunning = false
                pumpFetchQueue()
                return
            }
            val rootView = window?.decorView?.findViewById<ViewGroup>(android.R.id.content)
            try {
                created.visibility = View.INVISIBLE
                created.alpha = 0.0f
                rootView?.addView(created, ViewGroup.LayoutParams(1, 1))
            } catch (_: Exception) {
            }
            try {
                cookieManager.setAcceptThirdPartyCookies(created, true)
            } catch (_: Exception) {
            }
            var effUa = ""
            created.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                databaseEnabled = true
                loadsImagesAutomatically = false
                blockNetworkImage = true
                cacheMode = WebSettings.LOAD_DEFAULT
                mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
                val nativeUa = userAgentString.orEmpty()
                val chromeVer = Regex("Chrome/([0-9.]+)").find(nativeUa)?.groupValues?.getOrNull(1) ?: "136.0.0.0"
                effUa = when {
                    job.userAgent.equals("mobile", ignoreCase = true) || job.userAgent.isEmpty() -> nativeUa
                    job.userAgent.equals("desktop", ignoreCase = true) ->
                        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/$chromeVer Safari/537.36"
                    else -> job.userAgent
                }
                if (effUa.isNotEmpty() && effUa != nativeUa) {
                    userAgentString = effUa
                }
            }
            warmWebViews[warmKey] = created
            warmWebViewUa[warmKey] = effUa
            created
        }

        val effectiveUa = warmWebViewUa[warmKey].orEmpty()

        fun decodeJsString(raw: String?): String {
            if (raw.isNullOrEmpty() || raw == "null") return ""
            return try {
                JSONArray("[$raw]").getString(0)
            } catch (_: Exception) {
                raw.trim('"')
            }
        }

        fun finishEval(payloadStr: String, ok: Boolean) {
            if (settled) return
            settled = true
            pollRunnable?.let { mainHandler.removeCallbacks(it) }
            timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            val finalUrl = webView.url ?: job.url
            if (ok) {
                warmWebViewUrls[warmKey] = finalUrl
            }
            val cookie = try {
                cookieManager.flush()
                val c1 = cookieManager.getCookie(finalUrl).orEmpty()
                if (c1.isNotEmpty()) c1 else cookieManager.getCookie(job.url).orEmpty()
            } catch (_: Exception) {
                ""
            }
            job.result.success(
                mapOf(
                    "result" to payloadStr,
                    "cookie" to cookie,
                    "finalUrl" to finalUrl,
                    "userAgent" to effectiveUa,
                    "reused" to canReuse,
                )
            )
            fetchRunning = false
            pumpFetchQueue()
        }

        fun runAsyncScript() {
            if (settled) return
            val runId = "moshu_${System.currentTimeMillis()}"
            val runner = """
                (function() {
                  window.__moshuEvalRes = window.__moshuEvalRes || {};
                  window.__moshuEvalRes['$runId'] = { done: false, value: '' };
                  Promise.resolve()
                    .then(function() { return (${job.evalJs}); })
                    .then(function(val) {
                      window.__moshuEvalRes['$runId'] = {
                        done: true,
                        value: typeof val === 'string' ? val : JSON.stringify(val == null ? '' : val)
                      };
                    })
                    .catch(function(err) {
                      window.__moshuEvalRes['$runId'] = {
                        done: true,
                        value: JSON.stringify({ ok: false, error: String(err || 'js_error') })
                      };
                    });
                })();
            """.trimIndent()
            try {
                webView.evaluateJavascript(runner, null)
            } catch (e: Exception) {
                finishEval("{\"ok\":false,\"error\":\"eval_start_failed\"}", false)
                return
            }
            pollRunnable = object : Runnable {
                override fun run() {
                    if (settled) return
                    try {
                        webView.evaluateJavascript(
                            "(function(){var r=window.__moshuEvalRes&&window.__moshuEvalRes['$runId'];if(!r||!r.done)return '__PENDING__';delete window.__moshuEvalRes['$runId'];return String(r.value||'');})()"
                        ) { raw ->
                            if (settled) return@evaluateJavascript
                            val dec = decodeJsString(raw)
                            if (dec != "__PENDING__" && raw != null) {
                                finishEval(dec, true)
                            } else {
                                mainHandler.postDelayed(this, 100)
                            }
                        }
                    } catch (_: Exception) {
                        mainHandler.postDelayed(this, 140)
                    }
                }
            }
            mainHandler.postDelayed(pollRunnable!!, 120)
        }

        timeoutRunnable = Runnable {
            if (!settled) {
                finishEval("{\"ok\":false,\"error\":\"timeout\"}", false)
            }
        }
        mainHandler.postDelayed(timeoutRunnable!!, job.timeoutMs)

        if (canReuse) {
            runAsyncScript()
            return
        }

        var scriptStarted = false
        webView.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                if (!settled && !scriptStarted && url != null && url.startsWith("http")) {
                    scriptStarted = true
                    // Keep genuine Chromium subresource loading intact (never block mssdk/snssdk/CSS)
                    mainHandler.postDelayed({ runAsyncScript() }, 250)
                }
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?,
            ) {
                super.onReceivedError(view, request, error)
                if (request?.isForMainFrame == true && !settled) {
                    finishEval("{\"ok\":false,\"error\":\"page_load_error\"}", false)
                }
            }
        }
        webView.loadUrl(job.url)
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun executeFetchJob(job: FetchJob) {
        if (isFinishing || isDestroyed) {
            job.result.error("ACTIVITY_DESTROYED", "Activity is not available", null)
            fetchRunning = false
            pumpFetchQueue()
            return
        }

        var settled = false
        var pageFinished = false
        var pollRunnable: Runnable? = null
        var timeoutRunnable: Runnable? = null

        val webView = try {
            WebView(this@MainActivity)
        } catch (e: Exception) {
            job.result.error("WEBVIEW_INIT_FAILED", e.message ?: "WebView init failed", null)
            fetchRunning = false
            pumpFetchQueue()
            return
        }
        activeWebView = webView

        val rootView = window?.decorView?.findViewById<ViewGroup>(android.R.id.content)
        try {
            webView.visibility = View.INVISIBLE
            webView.alpha = 0.0f
            rootView?.addView(webView, ViewGroup.LayoutParams(1, 1))
        } catch (_: Exception) {
        }

        val cookieManager = CookieManager.getInstance()
        cookieManager.setAcceptCookie(true)
        try {
            cookieManager.setAcceptThirdPartyCookies(webView, true)
        } catch (_: Exception) {
        }

        var effectiveUa = ""
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            databaseEnabled = true
            loadsImagesAutomatically = false
            blockNetworkImage = true
            cacheMode = WebSettings.LOAD_DEFAULT
            mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            val nativeUa = userAgentString.orEmpty()
            val chromeVer = Regex("Chrome/([0-9.]+)").find(nativeUa)?.groupValues?.getOrNull(1) ?: "136.0.0.0"
            effectiveUa = when {
                job.userAgent.equals("mobile", ignoreCase = true) || job.userAgent.isEmpty() -> nativeUa
                job.userAgent.equals("desktop", ignoreCase = true) ->
                    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/$chromeVer Safari/537.36"
                job.userAgent.contains("Windows NT") ->
                    job.userAgent.replace(Regex("Chrome/[0-9.]+"), "Chrome/$chromeVer")
                else -> job.userAgent
            }
            if (effectiveUa.isNotEmpty() && effectiveUa != nativeUa) {
                userAgentString = effectiveUa
            }
        }

        fun decodeJsString(raw: String?): String {
            if (raw.isNullOrEmpty() || raw == "null") return ""
            return try {
                JSONArray("[$raw]").getString(0)
            } catch (_: Exception) {
                raw.trim('"')
            }
        }

        fun finishWithDom() {
            if (settled) return
            settled = true
            pollRunnable?.let { mainHandler.removeCallbacks(it) }
            timeoutRunnable?.let { mainHandler.removeCallbacks(it) }

            val finalUrl = webView.url ?: job.url
            try {
                webView.evaluateJavascript(
                    "(function(){try{return document.documentElement?document.documentElement.outerHTML:'';}catch(e){return '';}})()"
                ) { rawHtml ->
                    val html = decodeJsString(rawHtml)
                    val cookie = try {
                        cookieManager.flush()
                        val c1 = cookieManager.getCookie(finalUrl).orEmpty()
                        if (c1.isNotEmpty()) c1 else cookieManager.getCookie(job.url).orEmpty()
                    } catch (_: Exception) {
                        ""
                    }
                    cleanupWebView(webView)
                    job.result.success(
                        mapOf(
                            "html" to html,
                            "cookie" to cookie,
                            "finalUrl" to finalUrl,
                            "userAgent" to effectiveUa,
                        )
                    )
                    fetchRunning = false
                    pumpFetchQueue()
                }
            } catch (e: Exception) {
                cleanupWebView(webView)
                job.result.error("EVAL_ERROR", e.message ?: "JS eval failed", null)
                fetchRunning = false
                pumpFetchQueue()
            }
        }

        pollRunnable = object : Runnable {
            override fun run() {
                if (settled) return
                if (job.readyJs.isEmpty()) {
                    if (pageFinished) {
                        finishWithDom()
                        return
                    }
                    mainHandler.postDelayed(this, 350)
                    return
                }
                val wrapped = "(function(){try{return Boolean(${job.readyJs});}catch(e){return false;}})()"
                try {
                    webView.evaluateJavascript(wrapped) { res ->
                        if (settled) return@evaluateJavascript
                        if (res == "true") {
                            mainHandler.postDelayed({ finishWithDom() }, 80)
                        } else {
                            mainHandler.postDelayed(this, 180)
                        }
                    }
                } catch (_: Exception) {
                    mainHandler.postDelayed(this, 220)
                }
            }
        }

        timeoutRunnable = Runnable {
            if (!settled) {
                finishWithDom()
            }
        }

        webView.webViewClient = object : WebViewClient() {
            override fun onPageFinished(view: WebView?, url: String?) {
                super.onPageFinished(view, url)
                pageFinished = true
                if (!settled) {
                    if (job.readyJs.isEmpty()) {
                        mainHandler.postDelayed({ finishWithDom() }, 350)
                    } else {
                        pollRunnable?.let {
                            mainHandler.removeCallbacks(it)
                            mainHandler.postDelayed(it, 80)
                        }
                    }
                }
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?,
            ) {
                super.onReceivedError(view, request, error)
                if (request?.isForMainFrame == true && !settled) {
                    mainHandler.postDelayed({ finishWithDom() }, 250)
                }
            }
        }

        mainHandler.postDelayed(timeoutRunnable!!, job.timeoutMs)
        mainHandler.postDelayed(pollRunnable!!, 250)
        webView.loadUrl(job.url)
    }

    private fun cleanupWebView(webView: WebView) {
        try {
            webView.stopLoading()
            webView.loadUrl("about:blank")
            (webView.parent as? ViewGroup)?.removeView(webView)
            webView.removeAllViews()
            webView.destroy()
        } catch (_: Exception) {
        }
        if (activeWebView === webView) {
            activeWebView = null
        }
    }
}
