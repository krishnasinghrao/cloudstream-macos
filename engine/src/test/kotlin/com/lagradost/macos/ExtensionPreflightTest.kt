package com.lagradost.macos

import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.objectweb.asm.ClassWriter
import org.objectweb.asm.Opcodes
import java.io.ByteArrayOutputStream
import java.nio.file.Files
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.test.*

class ExtensionPreflightTest {
    @BeforeTest fun before() {
        ExtensionTestSupport.resetHome()
        RateLimiter.resetForTest()
        DaemonLock.resetForTest()
        runBlocking { ExtensionTestSupport.use(InstallationManager(FakeRuntime(), SignedCatalogFixture("https://preflight.invalid/repo.json").publish(emptyMap(), 1))) }
    }

    @AfterTest fun after() {
        DaemonLock.resetForTest()
        ExtensionTestSupport.resetHome()
    }

    private fun classBytes(name: String, superName: String, vararg uses: String, instantiateWebView: Boolean = false): ByteArray {
        val writer = ClassWriter(ClassWriter.COMPUTE_MAXS)
        writer.visit(Opcodes.V1_8, Opcodes.ACC_PUBLIC, name, null, superName, null)
        val method = writer.visitMethod(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, "probe", "(Ljava/lang/Object;)V", null, null)
        method.visitCode()
        for (type in uses) {
            method.visitVarInsn(Opcodes.ALOAD, 0)
            method.visitTypeInsn(Opcodes.CHECKCAST, type)
            method.visitInsn(Opcodes.POP)
        }
        if (instantiateWebView) {
            method.visitTypeInsn(Opcodes.NEW, "android/webkit/WebView")
            method.visitInsn(Opcodes.POP)
        }
        method.visitInsn(Opcodes.RETURN)
        method.visitMaxs(0, 0)
        method.visitEnd()
        writer.visitEnd()
        return writer.toByteArray()
    }

    private fun jar(classes: Map<String, ByteArray>): ByteArray = ByteArrayOutputStream().also { out ->
        ZipOutputStream(out).use { zip ->
            classes.forEach { (name, bytes) ->
                zip.putNextEntry(ZipEntry("$name.class"))
                zip.write(bytes)
                zip.closeEntry()
            }
        }
    }.toByteArray()

    private fun zipEntries(entries: Map<String, ByteArray>): ByteArray = ByteArrayOutputStream().also { out ->
        ZipOutputStream(out).use { zip ->
            entries.forEach { (name, bytes) ->
                zip.putNextEntry(ZipEntry(name))
                zip.write(bytes)
                zip.closeEntry()
            }
        }
    }.toByteArray()

    @Test fun `inspects bundled self-test cs3 without executing extension code`() {
        val bytes = requireNotNull(javaClass.getResourceAsStream("/self-test/runtime.cs3")) { "Missing runtime.cs3" }.readBytes()
        val report = ExtensionPreflight.inspectBytes(bytes)
        assertEquals(RuntimeProfile.VERSION, report.runtimeProfile)
        assertEquals(ArtifactDigest.sha256(bytes), report.sha256)
        assertEquals(bytes.size.toLong(), report.fileSizeBytes)
        assertTrue(report.dexCount >= 1)
        assertFalse(report.pluginClassName.isNullOrBlank())
        assertEquals(0, report.missingHostClassCount)
        assertEquals(0, report.missingStartupCount)
        assertEquals(0, report.missingProviderCount)
        assertNull(report.impossibleReason)
        assertEquals("compatible", report.verdict)
    }

    @Test fun `classifies missing classes, android graphics, requiresResources, and WebView`() {
        val bytes = jar(mapOf(
            "ext/Entry" to classBytes("ext/Entry", "java/lang/Object", "android/app/MissingStartup"),
            "ext/Api" to classBytes("ext/Api", "com/lagradost/cloudstream3/MainAPI", "android/graphics/BitmapMissing", instantiateWebView = true),
            "ext/Other" to classBytes("ext/Other", "java/lang/Object", "android/widget/MissingWidget"),
        ))
        val report = ExtensionPreflight.inspectTranslated(
            jars = listOf(bytes),
            manifest = ExtensionPreflight.ManifestInfo(
                name = "Sample",
                pluginClassName = "ext.Entry",
                requiresResources = true,
            ),
            sha256 = "0".repeat(64),
            fileSizeBytes = 100,
            dexCount = 1,
            hasResourceTable = false,
            hasAndroidUi = true,
            oversized = listOf(TranslationGuard.Oversized("ext/Api", "huge", "()V", 10_000, 500, 2)),
        )
        assertEquals("risky", report.verdict)
        assertEquals(3, report.missingHostClassCount)
        assertEquals(0, report.missingHostMemberCount)
        assertEquals(1, report.missingStartupCount)
        assertEquals(1, report.missingProviderCount)
        assertEquals(1, report.missingOtherCount)
        assertEquals(listOf("android/graphics/BitmapMissing"), report.androidGraphicsRefs)
        assertTrue(report.usesWebView)
        assertTrue(report.hasAndroidUi)
        assertTrue(report.requiresResources)
        assertFalse(report.hasResourceTable)
        assertEquals(1, report.oversizedMethodCount)
        assertTrue(report.warnings.any { it.contains("requiresResources=true") })
        assertTrue(report.warnings.any { it.contains("android.graphics.*") })
        assertTrue(report.warnings.any { it.contains("WebView") })
        assertTrue(report.warnings.any { it.contains("oversized") })
    }

    @Test fun `flags impossible APK-loading APIs as incompatible`() {
        val bytes = jar(mapOf(
            "ext/Entry" to classBytes("ext/Entry", "java/lang/Object", "dalvik/system/DexClassLoader"),
        ))
        val report = ExtensionPreflight.inspectTranslated(
            jars = listOf(bytes),
            manifest = ExtensionPreflight.ManifestInfo(pluginClassName = "ext.Entry"),
            sha256 = "a".repeat(64),
            fileSizeBytes = 42,
            dexCount = 1,
        )
        assertEquals("incompatible", report.verdict)
        assertNotNull(report.impossibleReason)
    }

    @Test fun `rejects invalid paths, symlinks, malformed archives, and oversized files`() {
        assertFailsWith<IllegalArgumentException> { ExtensionPreflight.inspectFile("relative/ext.cs3") }
        assertFailsWith<IllegalArgumentException> { ExtensionPreflight.inspectFile("/tmp/not-an-extension.zip") }

        val dir = Files.createTempDirectory("cs-preflight-test-")
        try {
            val real = dir.resolve("real.cs3").apply { Files.write(this, byteArrayOf(1, 2, 3)) }
            val link = dir.resolve("link.cs3")
            Files.createSymbolicLink(link, real)
            assertFailsWith<IllegalArgumentException> { ExtensionPreflight.inspectFile(link.toString()) }

            val missingManifest = zipEntries(mapOf("classes.dex" to byteArrayOf(1)))
            assertFailsWith<IllegalArgumentException> { ExtensionPreflight.inspectBytes(missingManifest) }

            val missingDex = zipEntries(mapOf("manifest.json" to """{"pluginClassName":"ext.Entry"}""".toByteArray()))
            assertFailsWith<IllegalArgumentException> { ExtensionPreflight.inspectBytes(missingDex) }

            val traversalAsset = zipEntries(mapOf(
                "manifest.json" to """{"pluginClassName":"ext.Entry"}""".toByteArray(),
                "classes.dex" to byteArrayOf(1),
                "assets/../evil" to byteArrayOf(2),
            ))
            assertFailsWith<IllegalArgumentException> { ExtensionPreflight.inspectBytes(traversalAsset) }

            val tooLarge = ByteArray(RepositoryTransport.MAX_ARTIFACT_BYTES + 1)
            assertFailsWith<IllegalArgumentException> { ExtensionPreflight.inspectBytes(tooLarge) }
        } finally {
            dir.toFile().deleteRecursively()
        }
    }

    @Test fun `workers limits and preflight routes enforce auth, lock, and path checks`() = RouteHarness().use { http ->
        assertEquals(401, http.get("/workers/limits", auth = false).status)
        assertEquals(401, http.post("/extensions/preflight", """{"path":"/tmp/x.cs3"}""", auth = false).status)

        val limits = http.get("/workers/limits")
        assertEquals(200, limits.status, limits.body)
        val limitsObj = limits.json.jsonObject
        assertTrue(limitsObj.getValue("maxRunning").jsonPrimitive.int >= 4)
        assertTrue(limitsObj.getValue("overflow").jsonPrimitive.int >= 2)
        assertEquals(0, limitsObj.getValue("runningWorkers").jsonPrimitive.int)

        val badPath = http.post("/extensions/preflight", """{"path":"relative.cs3"}""")
        assertEquals(400, badPath.status, badPath.body)
        assertEquals("invalid_request", badPath.json.jsonObject.getValue("code").jsonPrimitive.content)

        val bytes = requireNotNull(javaClass.getResourceAsStream("/self-test/runtime.cs3")).readBytes()
        val tempFile = Files.createTempFile("cs-route-preflight-", ".cs3")
        try {
            Files.write(tempFile, bytes)
            val escaped = tempFile.toAbsolutePath().toString().replace("\\", "\\\\").replace("\"", "\\\"")
            val ok = http.post("/extensions/preflight", """{"path":"$escaped"}""")
            assertEquals(200, ok.status, ok.body)
            val obj = ok.json.jsonObject
            assertEquals("compatible", obj.getValue("verdict").jsonPrimitive.content)
            assertEquals(RuntimeProfile.VERSION, obj.getValue("runtimeProfile").jsonPrimitive.content)
            assertEquals(ArtifactDigest.sha256(bytes), obj.getValue("sha256").jsonPrimitive.content)

            DaemonLock.setLocked(true)
            assertEquals(423, http.get("/workers/limits").status)
            assertEquals(423, http.post("/extensions/preflight", """{"path":"$escaped"}""").status)
        } finally {
            DaemonLock.resetForTest()
            Files.deleteIfExists(tempFile)
        }
    }
}
