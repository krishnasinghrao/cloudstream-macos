package android.webkit

import android.content.Context
import kotlinx.coroutines.launch
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/*
 * Android's embedded browser types, as extensions link against them.
 *
 * Extensions use a WebView in two ways: as UI (settings and challenge dialogs,
 * never shown on macOS) and as a hidden JavaScript engine for decrypting
 * sources. No browser runs inside an extension worker: a WebView here is a
 * handle onto an isolated WebKit view in the Mac app (WebViewSessionBridge).
 * Loading, evaluateJavascript, page events, the addresses a page asks for, its
 * cookies and JavaScript-interface calls work through it; nothing is rendered
 * or shown. Without the app (or in a
 * runtime with no host), evaluateJavascript fails with a named error and no
 * result is ever fabricated.
 */

/** Receives an asynchronous value, as Android's ValueCallback. */
fun interface ValueCallback<T> {
    fun onReceiveValue(value: T)
}

/** Marks methods exposed to page scripts on Android. No page script runs here. */
@Retention(AnnotationRetention.RUNTIME)
@Target(AnnotationTarget.FUNCTION)
annotation class JavascriptInterface

open class WebSettings internal constructor() {
    private var userAgent: String = com.lagradost.cloudstream3.USER_AGENT

    open fun setJavaScriptEnabled(flag: Boolean) {}
    open fun setDomStorageEnabled(flag: Boolean) {}
    open fun setDatabaseEnabled(flag: Boolean) {}
    open fun setAllowFileAccess(allow: Boolean) {}
    open fun setAllowContentAccess(allow: Boolean) {}
    open fun setBlockNetworkImage(flag: Boolean) {}
    open fun setLoadsImagesAutomatically(flag: Boolean) {}
    open fun setMediaPlaybackRequiresUserGesture(require: Boolean) {}
    open fun setJavaScriptCanOpenWindowsAutomatically(flag: Boolean) {}
    open fun setSupportMultipleWindows(support: Boolean) {}
    open fun setSupportZoom(support: Boolean) {}
    open fun setUseWideViewPort(use: Boolean) {}
    open fun setLoadWithOverviewMode(overview: Boolean) {}
    open fun setCacheMode(mode: Int) {}
    open fun setMixedContentMode(mode: Int) {}
    open fun setUserAgentString(ua: String?) { userAgent = ua ?: com.lagradost.cloudstream3.USER_AGENT }
    open fun getUserAgentString(): String = userAgent

    companion object {
        /** What a new WebView sends: the same as [getUserAgentString] before anything sets it. */
        @JvmStatic fun getDefaultUserAgent(@Suppress("UNUSED_PARAMETER") context: Context?): String = com.lagradost.cloudstream3.USER_AGENT
    }
}

open class WebViewClient {
    open fun onPageFinished(view: WebView?, url: String?) {}
    open fun onLoadResource(view: WebView?, url: String?) {}
    @Deprecated("Android deprecated the String overload") open fun shouldOverrideUrlLoading(view: WebView?, url: String?): Boolean = false
    open fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean = false
    @Deprecated("Android deprecated this overload") open fun onReceivedError(view: WebView?, errorCode: Int, description: String?, failingUrl: String?) {}
}

open class WebChromeClient {
    open fun onProgressChanged(view: WebView?, newProgress: Int) {}
    open fun onReceivedTitle(view: WebView?, title: String?) {}
}

interface WebResourceRequest {
    fun getUrl(): android.net.Uri
    fun isForMainFrame(): Boolean
    fun hasGesture(): Boolean
    fun getMethod(): String
    fun getRequestHeaders(): Map<String, String>
}

open class WebView(context: Context?) : android.view.ViewGroup(context) {
    private val settings = WebSettings()
    private val session = java.util.UUID.randomUUID().toString()
    private val interfaces = java.util.concurrent.ConcurrentHashMap<String, Any>()
    @Volatile private var client: WebViewClient? = null
    @Volatile private var destroyed = false
    private val polling = java.util.concurrent.atomic.AtomicBoolean(false)
    private val scope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + kotlinx.coroutines.Dispatchers.IO)
    /** Operations run one at a time, in the order the extension issued them, as on Android's UI thread. */
    private val operations = kotlinx.coroutines.channels.Channel<suspend (suspend (com.lagradost.macos.WebViewRequest) -> com.lagradost.macos.WebViewResponse) -> Unit>(
        kotlinx.coroutines.channels.Channel.UNLIMITED)
    private val main by lazy { android.os.Handler(android.os.Looper.getMainLooper()) }

    init {
        scope.launch {
            for (operation in operations) {
                val transport = com.lagradost.macos.WebViewSessions.transport ?: continue
                try { operation(transport) } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                catch (failure: Exception) { System.err.println("WebView: ${failure.javaClass.simpleName}: ${failure.message?.take(200)}") }
            }
        }
    }

    /** The address asked for last; Android gives the page's own, which can differ after a redirect. */
    @Volatile private var address: String? = null
    @Volatile private var loading = false
    private var lastLoad: (() -> Unit)? = null

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {}
    open fun getSettings(): WebSettings = settings
    open fun getUrl(): String? = address
    open fun getOriginalUrl(): String? = address
    /** The page's title isn't known here; Android too returns null until the page has given one. */
    open fun getTitle(): String? = null
    open fun getProgress(): Int = if (loading) 10 else 100
    open fun reload() { lastLoad?.invoke() }
    /** Only one page is kept, so there is none to go back or forward to. */
    open fun canGoBack(): Boolean = false
    open fun canGoForward(): Boolean = false
    open fun goBack() {}
    open fun goForward() {}
    open fun setWebViewClient(client: WebViewClient) { this.client = client }
    open fun setWebChromeClient(client: WebChromeClient?) {}
    open fun addJavascriptInterface(obj: Any, name: String) { interfaces[name] = obj }
    open fun removeJavascriptInterface(name: String) { interfaces.remove(name) }
    open fun loadUrl(url: String) = load(url = url)
    open fun loadUrl(url: String, additionalHttpHeaders: Map<String, String>) =
        load(url = url, headers = buildMap {
            // An extension's map may hold null, whatever its type says.
            for ((name, value) in additionalHttpHeaders as Map<*, *>) if (name is String && value is String) put(name, value)
        })
    open fun loadData(data: String, mimeType: String?, encoding: String?) = load(html = data)
    open fun loadDataWithBaseURL(baseUrl: String?, data: String, mimeType: String?, encoding: String?, historyUrl: String?) =
        load(html = data, baseUrl = baseUrl)
    open fun stopLoading() {}
    /** Android pauses drawing and animations with these, never scripts: nothing is drawn here. */
    open fun onPause() {}
    open fun onResume() {}
    open fun clearCache(includeDiskFiles: Boolean) {}
    open fun clearHistory() {}

    open fun destroy() {
        if (destroyed) return
        destroyed = true
        operations.trySend { transport ->
            transport(com.lagradost.macos.WebViewRequest(session, "destroy"))
            scope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
        }
    }

    private fun load(url: String? = null, html: String? = null, baseUrl: String? = null, headers: Map<String, String> = emptyMap()) {
        if (destroyed) return
        address = url ?: baseUrl ?: "about:blank"
        loading = true
        lastLoad = { load(url, html, baseUrl, headers) }
        val started = address
        operations.trySend { transport ->
            val opened = try {
                transport(com.lagradost.macos.WebViewRequest(session, "load", url = url, headers = headers, html = html, baseUrl = baseUrl,
                    userAgent = settings.getUserAgentString(), interfaces = interfaces.keys.toList())).alive
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled } catch (failure: Exception) {
                System.err.println("WebView: load failed: ${failure.message?.take(200)}")
                false
            }
            if (opened) {
                client?.let { c -> main.post { c.hook("onPageStarted", this, started, null) } }
                if (polling.compareAndSet(false, true)) scope.launch { poll(transport) }
            } else {
                // No page came: say so as Android does, or the extension waits out its own limit.
                loading = false
                client?.let { c -> main.post {
                    c.onReceivedError(this, ERROR_UNKNOWN, "No page could be opened", started)
                    c.onPageFinished(this, started)
                } }
            }
        }
    }

    /**
     * Runs [script] in the page. The result reaches [resultCallback] on the main looper as its JSON
     * encoding, as on Android. Without a host browser (no Mac app serving this engine) it fails by name.
     */
    open fun evaluateJavascript(script: String, resultCallback: ValueCallback<String>?) {
        if (com.lagradost.macos.WebViewSessions.transport == null) throw UnsupportedOperationException(UNAVAILABLE)
        if (destroyed) return
        operations.trySend { transport ->
            val result = try {
                transport(com.lagradost.macos.WebViewRequest(session, "eval", script = script)).result ?: "null"
            } catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled } catch (failure: Exception) {
                System.err.println("WebView: evaluateJavascript failed: ${failure.message?.take(200)}")
                "null" // Android reports null when a script throws
            }
            resultCallback?.let { callback -> main.post { callback.onReceiveValue(result) } }
        }
    }

    /** Delivers page events for as long as the session lives. */
    private suspend fun poll(transport: suspend (com.lagradost.macos.WebViewRequest) -> com.lagradost.macos.WebViewResponse) {
        while (!destroyed) {
            val response = try { transport(com.lagradost.macos.WebViewRequest(session, "poll")) }
                catch (cancelled: kotlinx.coroutines.CancellationException) { throw cancelled }
                catch (_: Exception) { kotlinx.coroutines.delay(2_000); continue }
            for (event in response.events) when (event.kind) {
                "finished" -> {
                    loading = false
                    event.url?.let { address = it }
                    CookieManager.pageCookies(event.cookies)
                    client?.let { c -> main.post { c.onPageFinished(this, event.url) } }
                }
                "request" -> client?.let { c ->
                    main.post { c.onLoadResource(this, event.url) }
                    // Off the main looper, as on Android. What it answers can't replace the page's own request.
                    val request = PageRequest(event.url.orEmpty(), event.method ?: "GET", address)
                    c.hook("shouldInterceptRequest", this, request) || c.hook("shouldInterceptRequest", this, event.url)
                }
                "call" -> invoke(event)
            }
            if (!response.alive) { polling.set(false); return }
        }
    }

    /**
     * Calls the extension's override of a [WebViewClient] method that names a
     * type this engine doesn't have (`Bitmap`, `WebResourceResponse`), so it
     * can't be declared there. False when the class has none for [arguments].
     */
    private fun WebViewClient.hook(name: String, vararg arguments: Any?): Boolean = try {
        val method = javaClass.methods.firstOrNull { method ->
            method.name == name && method.parameterCount == arguments.size &&
                method.parameterTypes.indices.all { arguments[it] == null || method.parameterTypes[it].isInstance(arguments[it]) }
        }
        method?.let { it.isAccessible = true; it.invoke(this, *arguments) }
        method != null
    } catch (failure: Exception) {
        System.err.println("WebView: $name failed: ${(failure.cause ?: failure).javaClass.simpleName}")
        true
    } catch (failure: LinkageError) {
        System.err.println("WebView: $name failed: ${failure.javaClass.simpleName}")
        true
    }

    /** A request the page made, with what is known of it: WebKit doesn't show the app its headers. */
    private class PageRequest(private val address: String, private val verb: String, private val page: String?) : WebResourceRequest {
        override fun getUrl(): android.net.Uri = android.net.Uri.parse(address)
        override fun isForMainFrame(): Boolean = address == page
        override fun hasGesture(): Boolean = false
        override fun getMethod(): String = verb
        override fun getRequestHeaders(): Map<String, String> = if (page == null) emptyMap() else mapOf("Referer" to page)
    }

    /** Calls a method the page invoked. Only methods annotated [JavascriptInterface] are reachable, as on Android. */
    private fun invoke(event: com.lagradost.macos.WebViewEvent) {
        val target = interfaces[event.name] ?: return
        val method = target.javaClass.methods.firstOrNull {
            it.name == event.method && it.parameterCount == event.args.size && it.isAnnotationPresent(JavascriptInterface::class.java)
        } ?: return
        val arguments: List<Any> = method.parameterTypes.mapIndexed { index, type ->
            val raw = event.args[index]
            when (type) {
                String::class.java, Any::class.java, CharSequence::class.java -> raw
                Int::class.javaPrimitiveType, Int::class.javaObjectType -> raw.toDoubleOrNull()?.toInt() ?: return
                Long::class.javaPrimitiveType, Long::class.javaObjectType -> raw.toDoubleOrNull()?.toLong() ?: return
                Double::class.javaPrimitiveType, Double::class.javaObjectType -> raw.toDoubleOrNull() ?: return
                Float::class.javaPrimitiveType, Float::class.javaObjectType -> raw.toFloatOrNull() ?: return
                Boolean::class.javaPrimitiveType, Boolean::class.javaObjectType -> raw == "true"
                else -> return
            }
        }
        try { method.isAccessible = true; method.invoke(target, *arguments.toTypedArray()) }
        catch (failure: Exception) { System.err.println("WebView: interface call failed: ${failure.javaClass.simpleName}") }
    }

    companion object {
        private const val ERROR_UNKNOWN = -1 // WebViewClient.ERROR_UNKNOWN
        const val UNAVAILABLE = "android.webkit.WebView cannot run JavaScript here: no browser is serving this engine."
    }
}

/** Android's cookie store for WebViews: what this extension's pages held when they last finished. Setting one has no effect. */
open class CookieManager private constructor() {
    open fun setAcceptCookie(accept: Boolean) {}
    open fun setAcceptThirdPartyCookies(webview: WebView?, accept: Boolean) {}
    open fun getCookie(url: String?): String? {
        val host = url?.let { it.toHttpUrlOrNull() ?: "https://$it".toHttpUrlOrNull() }?.host ?: return null
        return synchronized(cookies) { cookies[host] } ?: com.lagradost.macos.SolveBridge.cookieHeaderFor("https://$host/")
    }
    open fun setCookie(url: String?, value: String?) {}
    open fun setCookie(url: String?, value: String?, callback: ValueCallback<Boolean>?) { callback?.onReceiveValue(false) }
    open fun acceptCookie(): Boolean = false
    open fun removeSessionCookies(callback: ValueCallback<Boolean>?) { callback?.onReceiveValue(false) }
    open fun removeAllCookies(callback: ValueCallback<Boolean>?) { callback?.onReceiveValue(false) }
    open fun flush() {}

    companion object {
        private val instance = CookieManager()
        /** By host, the last pages' only. */
        private val cookies = object : LinkedHashMap<String, String>() {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?): Boolean = size > 256
        }
        internal fun pageCookies(byHost: Map<String, String>) = synchronized(cookies) { cookies.putAll(byHost) }
        @JvmStatic fun getInstance(): CookieManager = instance
    }
}

open class WebStorage private constructor() {
    open fun deleteAllData() {}
    open fun deleteOrigin(origin: String?) {}

    companion object {
        private val instance = WebStorage()
        @JvmStatic fun getInstance(): WebStorage = instance
    }
}
