package com.lagradost.macos

import com.lagradost.cloudstream3.APIHolder
import com.lagradost.cloudstream3.LoadResponse
import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.SubtitleFile
import com.lagradost.cloudstream3.utils.ExtractorLink
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import kotlin.test.*

class OperationFailureTest {
    @BeforeTest fun before() { ExtensionTestSupport.resetHome(); APIHolder.allProviders.clear() }
    @AfterTest fun after() { APIHolder.allProviders.clear(); ExtensionTestSupport.resetHome() }

    @Test fun `details reports a local ABI error and no sensitive provider URL`() {
        APIHolder.allProviders.add(object : MainAPI() {
            override var name = "BrokenAbi"
            override suspend fun load(url: String): LoadResponse =
                throw NoSuchMethodError("kotlin.Result.constructor_impl secret-cookie $url")
        })
        RouteHarness().use { routes ->
            val response = routes.get("/details?plugin=BrokenAbi&url=https%3A%2F%2Fprivate.invalid%2Ftitle%3Ftoken%3Dsecret")
            assertEquals(422, response.status)
            val failure = response.json.jsonObject.getValue("failure").jsonObject
            assertEquals("missing_host_member", failure.getValue("code").jsonPrimitive.content)
            assertEquals("details", failure.getValue("stage").jsonPrimitive.content)
            assertEquals("kotlin.Result.constructor_impl", failure.getValue("redactedCause").jsonPrimitive.content)
            assertFalse(response.body.contains("private.invalid"))
            assertFalse(response.body.contains("secret-cookie"))
            assertTrue(failure.getValue("requestId").jsonPrimitive.content.isNotBlank())
        }
    }

    @Test fun `stream has one failed terminal result and batch is not empty success`() {
        APIHolder.allProviders.add(object : MainAPI() {
            override var name = "BrokenLinks"
            override suspend fun loadLinks(data: String, isCasting: Boolean, subtitleCallback: (SubtitleFile) -> Unit,
                callback: (ExtractorLink) -> Unit): Boolean = throw NoSuchMethodError("kotlin.Result.box_impl")
        })
        RouteHarness().use { routes ->
            val body = """{"plugin":"BrokenLinks","data":"private-title-data"}"""
            val batch = routes.post("/links", body)
            assertEquals(422, batch.status)
            val stream = routes.post("/links/stream", body)
            val events = stream.body.lineSequence().filter { it.isNotBlank() }.map { Json.parseToJsonElement(it).jsonObject }.toList()
            assertEquals(1, events.size)
            assertEquals("done", events.single().getValue("type").jsonPrimitive.content)
            assertEquals("failure", events.single().getValue("outcome").jsonPrimitive.content)
            assertEquals("missing_host_member", events.single().getValue("failures").jsonArray.single().jsonObject.getValue("code").jsonPrimitive.content)
            assertFalse(stream.body.contains("private-title-data"))
        }
    }

    @Test fun `link emitted before a failure remains a typed partial result`() = runBlocking<Unit> {
        val provider = object : MainAPI() {
            override suspend fun loadLinks(data: String, isCasting: Boolean, subtitleCallback: (SubtitleFile) -> Unit,
                callback: (ExtractorLink) -> Unit): Boolean {
                callback(com.lagradost.cloudstream3.utils.newExtractorLink("fixture", "media", "https://fixture.invalid/video.m3u8"))
                throw NoClassDefFoundError("android/missing/Required")
            }
        }
        val response = ProviderExecutor.loadLinks(provider, "fixture")
        assertEquals("partial", response.outcome)
        assertEquals(1, response.links.size)
        assertEquals("missing_host_class", response.failures.single().code)
    }

    @Test fun `capacity is a typed retryable 503 and incompatibility a terminal 422`() {
        APIHolder.allProviders.add(object : MainAPI() {
            override var name = "Busy"
            override suspend fun loadLinks(data: String, isCasting: Boolean, subtitleCallback: (SubtitleFile) -> Unit,
                callback: (ExtractorLink) -> Unit): Boolean = throw WorkerCapacityException()
        })
        APIHolder.allProviders.add(object : MainAPI() {
            override var name = "Incompatible"
            override suspend fun loadLinks(data: String, isCasting: Boolean, subtitleCallback: (SubtitleFile) -> Unit,
                callback: (ExtractorLink) -> Unit): Boolean = throw NoSuchMethodError("kotlin.Result.box_impl")
        })
        RouteHarness().use { routes ->
            val busy = routes.post("/links", """{"plugin":"Busy","data":"d"}""")
            assertEquals(503, busy.status)
            val failure = busy.json.jsonObject.getValue("failure").jsonObject
            assertEquals("capacity", failure.getValue("code").jsonPrimitive.content)
            assertTrue(failure.getValue("retryable").jsonPrimitive.boolean)
            // The client decodes exactly these keys (see DownloadReliabilityTests).
            assertEquals(setOf("code", "stage", "requestId", "publicMessage", "retryable", "installationId", "providerId",
                "redactedCause", "remoteStatus", "elapsedMs", "redactedDetail"), failure.keys)
            assertEquals(setOf("error", "detail", "failure"), busy.json.jsonObject.keys)
            val terminal = routes.post("/links", """{"plugin":"Incompatible","data":"d"}""")
            assertEquals(422, terminal.status)
            assertFalse(terminal.json.jsonObject.getValue("failure").jsonObject.getValue("retryable").jsonPrimitive.boolean)
        }
    }

    @Test fun `linkage errors are split by what is actually wrong`() {
        fun code(error: Throwable) = OperationFailures.capture(null, "load", error).failure.code
        assertEquals("missing_host_class", code(NoClassDefFoundError("android/content/Intent")))
        assertEquals("missing_host_member", code(NoSuchMethodError("com.lagradost.cloudstream3.Foo.bar()V")))
        assertEquals("missing_host_member", code(NoSuchFieldError("TV")))
        assertEquals("missing_host_member", code(AbstractMethodError("x")))
        assertEquals("translation_rejected", code(VerifyError("Bad type on operand stack")))
        assertEquals("translation_rejected", code(ClassFormatError("Truncated class file")))
        assertEquals("host_abi_mismatch", code(IncompatibleClassChangeError("Expected static method")))
        // The extension's own static initializer failing is its bug, not a missing host API.
        assertEquals("provider_failure", code(ExceptionInInitializerError(IllegalStateException("boom"))))
        assertEquals("provider_failure", code(NoClassDefFoundError("Could not initialize class com.example.Api")))
        assertEquals("missing_host_class", code(RuntimeException("wrapped", NoClassDefFoundError("androidx/preference/PreferenceManager"))))
        for (incompatible in OperationFailures.INCOMPATIBLE) {
            assertEquals(422, OperationFailures.status(OperationFailures.capture(null, "load", when (incompatible) {
                "missing_host_class" -> NoClassDefFoundError("a/B"); "missing_host_member" -> NoSuchMethodError("a.B.c()V")
                "translation_rejected" -> VerifyError("v"); else -> IncompatibleClassChangeError("i")
            }).failure))
        }
    }

    /** Java's own errors, from generated code that uses what the host lacks. */
    @Test fun `a missing field or method is named`() {
        val writer = org.objectweb.asm.ClassWriter(org.objectweb.asm.ClassWriter.COMPUTE_MAXS)
        writer.visit(52, org.objectweb.asm.Opcodes.ACC_PUBLIC, "sample/Reader", null, "java/lang/Object", null)
        fun method(name: String, body: org.objectweb.asm.MethodVisitor.() -> Unit) =
            writer.visitMethod(org.objectweb.asm.Opcodes.ACC_PUBLIC or org.objectweb.asm.Opcodes.ACC_STATIC, name, "()V", null, null).run {
                visitCode(); body(); visitInsn(org.objectweb.asm.Opcodes.POP); visitInsn(org.objectweb.asm.Opcodes.RETURN)
                visitMaxs(0, 0); visitEnd()
            }
        method("field") { visitFieldInsn(org.objectweb.asm.Opcodes.GETSTATIC, "android/os/Build", "NOT_THERE", "Ljava/lang/String;") }
        method("call") {
            visitInsn(org.objectweb.asm.Opcodes.ACONST_NULL)
            visitMethodInsn(org.objectweb.asm.Opcodes.INVOKESTATIC, "android/os/Build", "notThere", "(Ljava/lang/String;)Ljava/lang/String;", false)
        }
        writer.visitEnd()
        val bytes = writer.toByteArray()
        val reader = object : ClassLoader(OperationFailureTest::class.java.classLoader) {
            fun define(): Class<*> = defineClass("sample.Reader", bytes, 0, bytes.size)
        }.define()
        fun cause(method: String): String? {
            val thrown = assertFailsWith<java.lang.reflect.InvocationTargetException> { reader.getMethod(method).invoke(null) }.targetException
            return OperationFailures.capture(null, "init", thrown).failure.also { assertEquals("missing_host_member", it.code) }.redactedCause
        }
        assertEquals("field NOT_THERE read in sample.Reader.field", cause("field"))
        assertEquals("android.os.Build.notThere", cause("call"))
        assertEquals("a.B.<init>", OperationFailures.missingSymbol(NoSuchMethodError("'void a.B.<init>(java.lang.String)'")))
        assertEquals("android/content/Intent", OperationFailures.missingSymbol(NoClassDefFoundError("android/content/Intent")))
        // Anything that isn't an identifier stays out.
        assertNull(OperationFailures.missingSymbol(NoSuchFieldError("a secret value")))
    }

    @Test fun `a TLS failure records its causes and the server's alert, never the host`() {
        fun cause(error: Throwable) = OperationFailures.capture(null, "load", error).failure.also {
            assertEquals("tls_failure", it.code)
        }.redactedCause.orEmpty()

        val alert = cause(javax.net.ssl.SSLHandshakeException("Received fatal alert: handshake_failure"))
        assertEquals("SSLHandshakeException; alert=handshake_failure", alert)

        val closed = cause(IllegalStateException("wrapped by the extension",
            javax.net.ssl.SSLHandshakeException("Remote host terminated the handshake").apply {
                initCause(java.io.EOFException("SSL peer shut down incorrectly"))
            }))
        assertEquals("SSLHandshakeException<EOFException; kind=closed_by_peer", closed)

        val mismatch = cause(javax.net.ssl.SSLHandshakeException("No subject alternative DNS name matching secret.example found.").apply {
            initCause(java.security.cert.CertificateException("No subject alternative DNS name matching secret.example found."))
        })
        assertEquals("SSLHandshakeException<CertificateException; kind=hostname_mismatch", mismatch)
        assertFalse(mismatch.contains("secret"), "never the host")

        val untrusted = cause(javax.net.ssl.SSLHandshakeException("PKIX path building failed: unable to find valid certification path").apply {
            initCause(java.security.cert.CertPathValidatorException("Path does not chain with any of the trust anchors"))
        })
        assertEquals("SSLHandshakeException<CertPathValidatorException; kind=untrusted_certificate", untrusted)

        assertEquals("SSLHandshakeException; kind=no_common_protocol",
            cause(javax.net.ssl.SSLHandshakeException("No appropriate protocol (protocol is disabled or cipher suites are inappropriate)")))
        assertEquals("SSLException; kind=plaintext", cause(javax.net.ssl.SSLException("Unsupported or unrecognized SSL message")))
        // An alert name is only ever a lowercase token.
        assertEquals("SSLHandshakeException", cause(javax.net.ssl.SSLHandshakeException("Received fatal alert: https://secret.example/")))
    }

    @Test fun `network failures name their cause and stay retryable`() {
        fun failure(error: Throwable) = OperationFailures.capture(null, "search", error).failure
        assertEquals("dns_failure", failure(java.net.UnknownHostException("site.invalid")).code)
        assertEquals("tls_failure", failure(javax.net.ssl.SSLHandshakeException("handshake")).code)
        assertEquals("network_timeout", failure(java.net.SocketTimeoutException("timeout")).code)
        assertEquals("network_timeout", failure(java.io.InterruptedIOException("timeout")).code)
        assertEquals("connection_refused", failure(java.net.ConnectException("Connection refused")).code)
        assertEquals("connection_reset", failure(java.net.SocketException("Connection reset")).code)
        assertEquals("network_failure", failure(java.io.IOException("Canceled")).code)
        assertEquals("dns_failure", failure(IllegalStateException("wrapped", java.net.UnknownHostException("x"))).code)
        assertTrue(failure(java.net.UnknownHostException("x")).retryable)
        assertFalse(failure(javax.net.ssl.SSLHandshakeException("x")).retryable)
        assertFalse(failure(java.net.UnknownHostException("secret.invalid")).publicMessage.contains("secret"))
        val oom = com.lagradost.macos.worker.WorkerFailure(com.lagradost.macos.worker.WorkerFailure.Kind.CRASHED,
            "The extension ran out of memory.", com.lagradost.macos.worker.WorkerFailure.OUT_OF_MEMORY)
        assertEquals("worker_out_of_memory", failure(oom).code)
        assertTrue(failure(oom).retryable)
    }

    @Test fun `a failure keeps its message for diagnostics with secrets and websites removed`() {
        val thrown = IllegalStateException("wrapper", RuntimeException(
            "Parse failed for https://site.invalid/watch/1?token=abc123 api_key=hunter2\nline two\u0007"))
        val failure = OperationFailures.capture(null, "load", thrown).failure
        val detail = assertNotNull(failure.redactedDetail)
        assertTrue(detail.startsWith("wrapper"), detail)
        val inner = assertNotNull(OperationFailures.redactedDetail(listOf(thrown.cause!!)))
        assertFalse(inner.contains("site.invalid"), inner)
        assertFalse(inner.contains("abc123"), inner)
        assertFalse(inner.contains("hunter2"), inner)
        assertFalse(inner.contains('\n') || inner.contains('\u0007'), inner)
        assertTrue(inner.contains("line two"), inner)
        assertTrue(OperationFailures.redactedDetail(listOf(RuntimeException("x".repeat(5_000))))!!.length <= 300)
        assertNull(OperationFailures.redactedDetail(listOf(RuntimeException())))
        // A missing host API names only its symbol, never the message around it.
        assertNull(OperationFailures.capture(null, "load", NoSuchMethodError("a.B.c secret")).failure.redactedDetail)
    }

    @Test fun `missing local files are a storage failure, not the network`() {
        fun failure(error: Throwable) = OperationFailures.capture(null, "loadLinks", error).failure
        val missing = failure(java.nio.file.NoSuchFileException("/home/workers/x/cache"))
        assertEquals("worker_storage_error", missing.code)
        assertTrue(missing.retryable)
        assertEquals(503, OperationFailures.status(missing))
        assertFalse(missing.publicMessage.contains("/home"), "local paths are never shown")
        assertEquals("worker_storage_error", failure(java.io.FileNotFoundException("/tmp/x (No such file or directory)")).code)
        // java.net.URL reports an HTTP 404 as FileNotFoundException with the address: still remote.
        assertEquals("network_failure", failure(java.io.FileNotFoundException("https://site.invalid/a.json")).code)
        val install = ExtensionException.from(java.nio.file.NoSuchFileException("/home/workers/x"))
        assertEquals(ExtensionException.Code.LOAD_FAILED, install.code)
    }

    @Test fun `a failure an extension's process reports is worded and signed by the engine`() {
        val made = com.lagradost.macos.models.OperationFailureDto("made_up", "stage\nof its own", "id\nwith a line break",
            "Pay at https://site.invalid", retryable = true, installationId = "another", providerId = "another:Name",
            redactedCause = "a".repeat(999) + "\u0007", remoteStatus = 7, elapsedMs = -5, redactedDetail = "see https://site.invalid/x?token=abc123")
        val failure = OperationFailures.fromWorker(made, "own", "own:Name")
        assertEquals("provider_failure", failure.code)
        assertEquals("The extension failed during this operation.", failure.publicMessage)
        assertFalse(failure.retryable)
        assertEquals("own" to "own:Name", failure.installationId to failure.providerId)
        assertNotNull(java.util.UUID.fromString(failure.requestId))
        assertNull(failure.remoteStatus)
        assertEquals(240, failure.redactedCause?.length)
        assertFalse(failure.redactedDetail.orEmpty().contains("site.invalid"))

        // What the worker's own code reports reads the same on both ways.
        val honest = listOf<Pair<String, Throwable>>("search" to java.net.UnknownHostException("x"), "load" to NoSuchMethodError("a.B.c()V"),
            "links" to IllegalStateException("boom"), "home" to RemoteHttpException(503), "init" to VerifyError("v"))
            .map { (operation, error) -> OperationFailures.capture(null, operation, error).failure } +
            OperationFailures.unsupportedSources(null, listOf(com.lagradost.macos.models.SkippedLinkDto("S", "N", "drm")))
        for (raw in honest) assertEquals(raw, OperationFailures.fromWorker(raw, null, null))
    }

    @Test fun `cancellation is not serialized as a provider failure`() {
        assertFailsWith<CancellationException> { OperationFailures.capture(null, "search", CancellationException()) }
        assertEquals(120_000, OperationBudget.forHint(null))
        assertEquals(5_000, OperationBudget.forHint(150))
        assertEquals(480_000, OperationBudget.forHint(Long.MAX_VALUE))
    }
}
