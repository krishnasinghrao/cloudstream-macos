package com.lagradost.macos

import android.webkit.JavascriptInterface
import android.webkit.ValueCallback
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.*

/**
 * An extension's android.webkit.WebView is a handle onto a WebKit
 * session in the app. Here the "app" is a coroutine serving the same pending
 * and complete calls the routes expose; the WebView is the real class.
 */
class WebViewSessionTest {
    private val app = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val commands = CopyOnWriteArrayList<WebViewCommandDto>()

    @BeforeTest fun before() {
        ExtensionTestSupport.resetHome()
        com.lagradost.macos.worker.WorkerPool.resetForTest()
        ExtensionTestSupport.allowUnsandboxedWorkers()
        WebViewSessionBridge.clearForTest()
        WebViewSessions.transport = { request -> WebViewSessionBridge.handle("owner-a", request) }
        app.launch {
            while (isActive) {
                for (command in PendingSignal.awaitNonEmpty(1_000) { WebViewSessionBridge.pending() }) {
                    commands += command
                    when (command.op) {
                        "load" -> {
                            WebViewSessionBridge.complete(WebViewResultDto(command.commandId))
                            WebViewSessionBridge.event(WebViewEventDto(command.session, WebViewEvent("finished", url = command.url)))
                            // The page calls the interface the extension registered, and one it did not.
                            WebViewSessionBridge.event(WebViewEventDto(command.session, WebViewEvent("call", name = "Bridge", method = "deliver", args = listOf("token-42"))))
                            assertFalse(WebViewSessionBridge.event(WebViewEventDto(command.session, WebViewEvent("call", name = "Other", method = "deliver"))))
                        }
                        "eval" -> WebViewSessionBridge.complete(WebViewResultDto(command.commandId, result = "\"" + command.script!!.reversed() + "\""))
                        else -> WebViewSessionBridge.complete(WebViewResultDto(command.commandId))
                    }
                }
            }
        }
    }

    @AfterTest fun after() {
        com.lagradost.macos.worker.WorkerPool.resetForTest()
        ExtensionTestSupport.resetHome()
        app.cancel()
        WebViewSessions.transport = null
        WebViewSessionBridge.clearForTest()
    }

    class Bridge {
        val received = CopyOnWriteArrayList<String>()
        @JavascriptInterface fun deliver(value: String) { received += value }
        fun notExposed(value: String) { received += "leak:$value" }
    }

    @Test fun `a WebView loads, reports the page, evaluates scripts and receives interface calls`() {
        val view = WebView(null)
        val finished = CountDownLatch(1)
        val bridge = Bridge()
        view.addJavascriptInterface(bridge, "Bridge")
        view.setWebViewClient(object : WebViewClient() {
            override fun onPageFinished(view: WebView?, url: String?) { if (url == "https://site.example/page") finished.countDown() }
        })
        view.loadUrl("https://site.example/page")
        assertTrue(finished.await(10, TimeUnit.SECONDS), "onPageFinished arrived")

        val result = CountDownLatch(1)
        var value: String? = null
        var thread: Thread? = null
        view.evaluateJavascript("abc", ValueCallback { value = it; thread = Thread.currentThread(); result.countDown() })
        assertTrue(result.await(10, TimeUnit.SECONDS))
        assertEquals("\"cba\"", value, "the JSON-encoded result, as Android reports it")
        assertSame(android.os.Looper.getMainLooper().getThread(), thread, "callbacks run on the main looper")
        runBlocking { repeat(50) { if (bridge.received.isEmpty()) delay(100) } }
        assertEquals(listOf("token-42"), bridge.received, "only the registered @JavascriptInterface method is reached")

        view.destroy()
        runBlocking { repeat(50) { if (WebViewSessionBridge.sessionCount() > 0 || commands.none { it.op == "destroy" }) delay(100) } }
        assertEquals(0, WebViewSessionBridge.sessionCount())
        assertTrue(commands.any { it.op == "destroy" }, "the app is told to drop the view")
    }

    @Test fun `sessions belong to their installation and are bounded`() = runBlocking<Unit> {
        val id = java.util.UUID.randomUUID().toString()
        WebViewSessionBridge.handle("owner-a", WebViewRequest(id, "load", url = "https://a.example/"))
        assertFalse(WebViewSessionBridge.handle("owner-b", WebViewRequest(id, "eval", script = "1")).alive, "another installation cannot use it")
        assertFalse(WebViewSessionBridge.handle("owner-b", WebViewRequest(id, "load", url = "https://b.example/")).alive)
        delay(100) // The app's events for the first page have come.
        repeat(WebViewSessionBridge.MAX_SESSIONS_PER_INSTALLATION - 1) {
            WebViewSessionBridge.handle("owner-a", WebViewRequest(java.util.UUID.randomUUID().toString(), "load", url = "https://a.example/"))
        }
        val fifth = java.util.UUID.randomUUID().toString()
        assertTrue(WebViewSessionBridge.handle("owner-a", WebViewRequest(fifth, "load", url = "https://a.example/")).alive)
        assertFalse(WebViewSessionBridge.handle("owner-a", WebViewRequest(id, "eval", script = "1")).alive, "the page left alone for longest gave way")
        assertTrue(WebViewSessionBridge.handle("owner-a", WebViewRequest(fifth, "eval", script = "1")).alive)
        assertEquals(WebViewSessionBridge.MAX_SESSIONS_PER_INSTALLATION, WebViewSessionBridge.sessionCount())
        assertFailsWith<IllegalArgumentException> {
            WebViewSessionBridge.handle("owner-c", WebViewRequest(java.util.UUID.randomUUID().toString(), "load", url = "file:///etc/hosts"))
        }
        WebViewSessionBridge.release("owner-a")
        assertEquals(0, WebViewSessionBridge.sessionCount())
    }

    @Test fun `an old worker process ending leaves its successor's sessions, and both count towards the installation's limit`() = runBlocking<Unit> {
        suspend fun load(owner: String, id: String = java.util.UUID.randomUUID().toString()) =
            WebViewSessionBridge.handle(owner, WebViewRequest(id, "load", url = "https://a.example/")).alive
        suspend fun alive(owner: String, id: String) = WebViewSessionBridge.handle(owner, WebViewRequest(id, "eval", script = "1")).alive
        val successor = java.util.UUID.randomUUID().toString()
        assertTrue(load("owner-a:1"))
        assertTrue(load("owner-a:2", successor))
        repeat(WebViewSessionBridge.MAX_SESSIONS_PER_INSTALLATION - 2) { assertTrue(load("owner-a:2")) }
        assertTrue(load("owner-b:1"), "another installation has its own limit")
        assertFalse(alive("owner-a:1", successor), "nor does a process reach another's")
        WebViewSessionBridge.release("owner-a:1")
        assertTrue(alive("owner-a:2", successor))
        assertEquals(WebViewSessionBridge.MAX_SESSIONS_PER_INSTALLATION, WebViewSessionBridge.sessionCount(), "only the old process's session is gone")
        delay(100)
        repeat(4) { assertTrue(load("owner-a:3")) }
        assertEquals(WebViewSessionBridge.MAX_SESSIONS_PER_INSTALLATION + 1, WebViewSessionBridge.sessionCount(), "a restart brings no further sessions")
        assertFalse(alive("owner-a:2", successor))
    }

    @Test fun `a page's requests, cookies and headers reach the extension and the app`() {
        val view = WebView(null)
        val asked = CopyOnWriteArrayList<String>()
        val loaded = CopyOnWriteArrayList<String>()
        val finished = CountDownLatch(1)
        view.setWebViewClient(object : WebViewClient() {
            @Suppress("unused") fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): Any? { asked += request!!.getUrl().toString(); return null }
            override fun onLoadResource(view: WebView?, url: String?) { loaded += url.orEmpty() }
            override fun onPageFinished(view: WebView?, url: String?) { finished.countDown() }
        })
        view.loadUrl("https://site.example/page", mapOf("Referer" to "https://home.example/", "Host" to "other.example"))
        assertTrue(finished.await(10, TimeUnit.SECONDS))
        val load = commands.first { it.op == "load" }
        assertEquals(mapOf("Referer" to "https://home.example/"), load.headers)
        assertTrue("\"headers\":{}" in com.lagradost.macos.worker.FrameCodec.json.encodeToString(WebViewCommandDto.serializer(), load.copy(headers = emptyMap())))

        assertTrue(WebViewSessionBridge.event(WebViewEventDto(load.session, WebViewEvent("request", url = "https://cdn.example/v.m3u8", method = "GET"))))
        assertFalse(WebViewSessionBridge.event(WebViewEventDto(load.session, WebViewEvent("request", url = "file:///etc/hosts"))))
        assertTrue(WebViewSessionBridge.event(WebViewEventDto(load.session, WebViewEvent("finished", url = "https://site.example/page",
            cookies = mapOf("site.example" to "a=1; b=2")))))
        runBlocking { repeat(50) { if (android.webkit.CookieManager.getInstance().getCookie("https://site.example/x") == null || loaded.isEmpty()) delay(100) } }
        assertEquals(listOf("https://cdn.example/v.m3u8"), asked)
        assertEquals(listOf("https://cdn.example/v.m3u8"), loaded)
        assertEquals("a=1; b=2", android.webkit.CookieManager.getInstance().getCookie("https://site.example/x"))
        assertNull(android.webkit.CookieManager.getInstance().getCookie("https://elsewhere.example/"))
    }

    @Test fun `a flood of requests leaves room for the page's end`() = runBlocking<Unit> {
        val id = java.util.UUID.randomUUID().toString()
        WebViewSessionBridge.handle("owner-a", WebViewRequest(id, "load", url = "https://a.example/"))
        repeat(1_000) { assertTrue(WebViewSessionBridge.event(WebViewEventDto(id, WebViewEvent("request", url = "https://a.example/$it")))) }
        assertTrue(WebViewSessionBridge.event(WebViewEventDto(id, WebViewEvent("finished", url = "https://a.example/end"))))
        val seen = mutableListOf<WebViewEvent>()
        while (seen.none { it.url == "https://a.example/end" }) seen += WebViewSessionBridge.handle("owner-a", WebViewRequest(id, "poll")).events
    }

    @Test fun `a page that can't be opened is reported as failed and finished`() {
        WebViewSessions.transport = { WebViewResponse(alive = false) }
        val heard = CopyOnWriteArrayList<String>()
        val finished = CountDownLatch(1)
        val view = WebView(null)
        view.setWebViewClient(object : WebViewClient() {
            @Deprecated("as in Android") override fun onReceivedError(view: WebView?, errorCode: Int, description: String?, failingUrl: String?) { heard += "error $failingUrl" }
            override fun onPageFinished(view: WebView?, url: String?) { heard += "finished $url"; finished.countDown() }
        })
        view.loadUrl("https://site.example/page")
        assertTrue(finished.await(10, TimeUnit.SECONDS))
        assertEquals(listOf("error https://site.example/page", "finished https://site.example/page"), heard)
    }

    @Test fun `destroy is handed out once, and confirming it is no error`() = runBlocking<Unit> {
        app.cancel()
        val id = java.util.UUID.randomUUID().toString()
        val loading = launch(Dispatchers.IO) { WebViewSessionBridge.handle("owner-a", WebViewRequest(id, "load", url = "https://a.example/")) }
        while (WebViewSessionBridge.pending().onEach { WebViewSessionBridge.complete(WebViewResultDto(it.commandId)) }.isEmpty()) delay(10)
        loading.join()
        WebViewSessionBridge.release("owner-a")
        val destroy = WebViewSessionBridge.pending().single()
        assertEquals("destroy", destroy.op)
        assertEquals(emptyList(), WebViewSessionBridge.pending())
        assertTrue(WebViewSessionBridge.complete(WebViewResultDto(destroy.commandId)))
    }

    /** End to end: a Kotlin-compiled extension's WebView, in its own worker, served by the "app". */
    @Test fun `an extension's WebView runs through its worker, the engine and the app`() = runBlocking<Unit> {
        app.cancel() // this test's app answers for the fixture's page
        val served = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val loads = java.util.concurrent.atomic.AtomicInteger()
        served.launch {
            while (isActive) {
                for (command in PendingSignal.awaitNonEmpty(1_000) { WebViewSessionBridge.pending() }) when (command.op) {
                    "load" -> {
                        loads.incrementAndGet()
                        assertEquals(listOf("Decryptor"), command.interfaces)
                        WebViewSessionBridge.complete(WebViewResultDto(command.commandId))
                        WebViewSessionBridge.event(WebViewEventDto(command.session, WebViewEvent("call", name = "Decryptor", method = "deliver", args = listOf("decrypt.invalid"))))
                        WebViewSessionBridge.event(WebViewEventDto(command.session, WebViewEvent("finished", url = command.baseUrl)))
                    }
                    "eval" -> WebViewSessionBridge.complete(WebViewResultDto(command.commandId, result = "\"plain:" + command.script + "\""))
                    else -> WebViewSessionBridge.complete(WebViewResultDto(command.commandId))
                }
            }
        }
        try {
            WebViewSessions.transport = null // the worker carries its own transport
            val repo = SignedCatalogFixture("https://decrypt.invalid/repo.json")
            val fetcher = repo.publish(mapOf("AndroidWebView" to ExtensionTestSupport.extension("android-webview")), revision = 1)
            val manager = ExtensionTestSupport.use(InstallationManager(com.lagradost.macos.worker.WorkerExtensionRuntime(com.lagradost.macos.worker.WorkerLauncher(sandboxed = false)), fetcher))
            val record = manager.install(repo.url, "AndroidWebView")
            val provider = assertIs<com.lagradost.macos.worker.RemoteProvider>(PluginBridge.loadedInstallation(record.id)!!.providers.single())
            val result = ProviderExecutor.searchOne(provider, "x")
            assertNull(result.error, result.error)
            assertEquals("decrypt.invalid|\"plain:decrypt('x')\"", result.results.single().name)
            // Each of its searches loads one page: the worker answers none from a memory of its own.
            assertNull(ProviderExecutor.searchOne(provider, "x", fresh = true).error)
            assertEquals(2, loads.get(), "a new search asks the extension again")
            com.lagradost.macos.worker.WorkerPool.resetForTest()
            assertEquals(0, WebViewSessionBridge.sessionCount(), "its sessions end with the worker")
        } finally { served.cancel() }
    }

    @Test fun `without a host, evaluateJavascript fails by name instead of inventing a result`() {
        WebViewSessions.transport = null
        val failure = assertFailsWith<UnsupportedOperationException> { WebView(null).evaluateJavascript("1", null) }
        assertEquals(WebView.UNAVAILABLE, failure.message)
    }
}
