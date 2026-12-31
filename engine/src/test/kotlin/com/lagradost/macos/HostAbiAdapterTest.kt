package com.lagradost.macos

import com.lagradost.macos.worker.RemoteProvider
import com.lagradost.macos.worker.WorkerExtensionRuntime
import com.lagradost.macos.worker.WorkerLauncher
import com.lagradost.macos.worker.WorkerPool
import kotlinx.coroutines.runBlocking
import org.objectweb.asm.*
import kotlin.test.*

class HostAbiAdapterTest {
    @BeforeTest fun before() { WorkerPool.resetForTest(); ExtensionTestSupport.resetHome(); ExtensionTestSupport.allowUnsandboxedWorkers() }
    @AfterTest fun after() { WorkerPool.resetForTest(); ExtensionTestSupport.resetHome() }

    @Test fun `Android Kotlin Result and worker bootstrap run through provider stages`() = runBlocking<Unit> {
        val fixture = SignedCatalogFixture("https://kotlin-abi.invalid/repo.json")
        val fetcher = fixture.publish(mapOf("KotlinAbi" to ExtensionTestSupport.extension("kotlin-abi")), revision = 1)
        val manager = ExtensionTestSupport.use(InstallationManager(WorkerExtensionRuntime(WorkerLauncher(sandboxed = false)), fetcher))
        val record = manager.install(fixture.url, "KotlinAbi")
        val provider = assertIs<RemoteProvider>(PluginBridge.loadedInstallation(record.id)!!.providers.single())
        val search = ProviderExecutor.searchOne(provider, "query")
        assertNull(search.error)
        assertEquals("Kotlin:query", search.results.single().name)
        val details = assertNotNull(ProviderExecutor.loadDetails(provider, "https://fixture.invalid/title"))
        assertEquals("Kotlin title", details.name)
        val links = ProviderExecutor.loadLinks(provider, "fixture")
        assertEquals("https://fixture.invalid/video.m3u8", links.links.single().url)
    }

    @Test fun `mapping requires exact descriptor and static kind and preserves ordinary underscores`() {
        val writer = ClassWriter(0)
        writer.visit(Opcodes.V11, Opcodes.ACC_PUBLIC, "fixture/ReferenceOnly", null, "java/lang/Object", null)
        writer.visitMethod(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, "references", "()V", null, null).apply {
            visitMethodInsn(Opcodes.INVOKESTATIC, "kotlin/Result", "constructor_impl", "(Ljava/lang/Object;)Ljava/lang/Object;", false)
            visitMethodInsn(Opcodes.INVOKESTATIC, "kotlin/Result", "constructor_impl", "(I)I", false)
            visitMethodInsn(Opcodes.INVOKEVIRTUAL, "kotlin/Result", "constructor_impl", "(Ljava/lang/Object;)Ljava/lang/Object;", false)
            visitMethodInsn(Opcodes.INVOKESTATIC, "fixture/Custom", "ordinary_underscore", "()V", false)
            visitEnd()
        }
        writer.visitEnd()
        val names = mutableListOf<String>()
        ClassReader(HostAbiAdapter.adaptClass(writer.toByteArray())).accept(object : ClassVisitor(Opcodes.ASM9) {
            override fun visitMethod(a: Int, n: String, d: String, s: String?, e: Array<out String>?): MethodVisitor =
                object : MethodVisitor(Opcodes.ASM9) {
                    override fun visitMethodInsn(op: Int, o: String, n: String, d: String, iface: Boolean) { names.add(n) }
                }
        }, 0)
        assertEquals(listOf("constructor-impl", "constructor_impl", "constructor_impl", "ordinary_underscore"), names)
    }

    /** An extension compiled with the Compose compiler reads its host superclass's stability mask. */
    @Test fun `a Compose stability read of a host class without one becomes zero`() {
        val plugin = "com/lagradost/cloudstream3/plugins/Plugin"
        val writer = ClassWriter(ClassWriter.COMPUTE_MAXS)
        writer.visit(Opcodes.V11, Opcodes.ACC_PUBLIC, "fixture/ComposePlugin", null, plugin, null)
        writer.visitField(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC or Opcodes.ACC_FINAL, "\$stable", "I", null, null).visitEnd()
        writer.visitMethod(Opcodes.ACC_PUBLIC, "<init>", "()V", null, null).apply {
            visitVarInsn(Opcodes.ALOAD, 0)
            visitMethodInsn(Opcodes.INVOKESPECIAL, plugin, "<init>", "()V", false)
            visitInsn(Opcodes.RETURN); visitMaxs(0, 0); visitEnd()
        }
        // What the Compose compiler emits: this class's mask folds in its superclass's.
        writer.visitMethod(Opcodes.ACC_STATIC, "<clinit>", "()V", null, null).apply {
            visitFieldInsn(Opcodes.GETSTATIC, plugin, "\$stable", "I")
            visitFieldInsn(Opcodes.PUTSTATIC, "fixture/ComposePlugin", "\$stable", "I")
            visitInsn(Opcodes.RETURN); visitMaxs(0, 0); visitEnd()
        }
        writer.visitMethod(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, "others", "()I", null, null).apply {
            // Not a host class, and not the stability field: both left alone.
            visitFieldInsn(Opcodes.GETSTATIC, "fixture/ComposePlugin", "\$stable", "I")
            visitFieldInsn(Opcodes.GETSTATIC, "java/lang/Integer", "MAX_VALUE", "I")
            visitInsn(Opcodes.IADD)
            visitInsn(Opcodes.IRETURN); visitMaxs(0, 0); visitEnd()
        }
        writer.visitEnd()
        val original = writer.toByteArray()
        val loader = object : ClassLoader(javaClass.classLoader) {
            fun define(bytes: ByteArray): Class<*> = defineClass("fixture.ComposePlugin", bytes, 0, bytes.size)
        }
        val unadapted = assertFailsWith<NoSuchFieldError> {
            Class.forName("fixture.ComposePlugin", true, object : ClassLoader(javaClass.classLoader) {
                override fun findClass(name: String): Class<*> = defineClass(name, original, 0, original.size)
            })
        }
        assertTrue("\$stable" in unadapted.message.orEmpty())
        val adapted = HostAbiAdapter.adaptClass(original)
        val reads = mutableListOf<String>()
        ClassReader(adapted).accept(object : ClassVisitor(Opcodes.ASM9) {
            override fun visitMethod(a: Int, n: String, d: String, s: String?, e: Array<out String>?): MethodVisitor =
                object : MethodVisitor(Opcodes.ASM9) {
                    override fun visitFieldInsn(op: Int, o: String, n: String, d: String) { if (op == Opcodes.GETSTATIC) reads.add("$o.$n") }
                }
        }, 0)
        assertEquals(listOf("fixture/ComposePlugin.\$stable", "java/lang/Integer.MAX_VALUE"), reads)
        val type = loader.define(adapted)
        assertEquals(0, type.getField("\$stable").getInt(null))
        assertIs<com.lagradost.cloudstream3.plugins.Plugin>(type.getDeclaredConstructor().newInstance())
    }

    /** What an extension's own class does with Java's ciphers and patterns, after the adaptation. */
    private fun adapted(): Class<*> {
        val writer = ClassWriter(ClassWriter.COMPUTE_MAXS)
        writer.visit(Opcodes.V11, Opcodes.ACC_PUBLIC, "fixture/Reader", null, "java/lang/Object", null)
        fun method(name: String, descriptor: String, body: MethodVisitor.() -> Unit) =
            writer.visitMethod(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, name, descriptor, null, null).run {
                visitCode(); body(); visitInsn(Opcodes.ARETURN); visitMaxs(0, 0); visitEnd()
            }
        fun regex(options: String?) = method("regex", "(Ljava/lang/String;${options.orEmpty()})Lkotlin/text/Regex;") {
            visitTypeInsn(Opcodes.NEW, "kotlin/text/Regex"); visitInsn(Opcodes.DUP); visitVarInsn(Opcodes.ALOAD, 0)
            if (options != null) visitVarInsn(Opcodes.ALOAD, 1)
            visitMethodInsn(Opcodes.INVOKESPECIAL, "kotlin/text/Regex", "<init>", "(Ljava/lang/String;${options.orEmpty()})V", false)
        }
        regex(null); regex("Lkotlin/text/RegexOption;"); regex("Ljava/util/Set;")
        method("cipher", "(Ljava/lang/String;)Ljavax/crypto/Cipher;") {
            visitVarInsn(Opcodes.ALOAD, 0)
            visitMethodInsn(Opcodes.INVOKESTATIC, "javax/crypto/Cipher", "getInstance", "(Ljava/lang/String;)Ljavax/crypto/Cipher;", false)
        }
        method("cipher", "(Ljava/lang/String;Ljava/lang/String;)Ljavax/crypto/Cipher;") {
            visitVarInsn(Opcodes.ALOAD, 0); visitVarInsn(Opcodes.ALOAD, 1)
            visitMethodInsn(Opcodes.INVOKESTATIC, "javax/crypto/Cipher", "getInstance", "(Ljava/lang/String;Ljava/lang/String;)Ljavax/crypto/Cipher;", false)
        }
        method("pattern", "(Ljava/lang/String;)Ljava/util/regex/Pattern;") {
            visitVarInsn(Opcodes.ALOAD, 0)
            visitMethodInsn(Opcodes.INVOKESTATIC, "java/util/regex/Pattern", "compile", "(Ljava/lang/String;)Ljava/util/regex/Pattern;", false)
        }
        method("literal", "(Ljava/lang/String;)Ljava/util/regex/Pattern;") {
            visitVarInsn(Opcodes.ALOAD, 0); visitIntInsn(Opcodes.BIPUSH, java.util.regex.Pattern.LITERAL)
            visitMethodInsn(Opcodes.INVOKESTATIC, "java/util/regex/Pattern", "compile", "(Ljava/lang/String;I)Ljava/util/regex/Pattern;", false)
        }
        writer.visitEnd()
        val bytes = HostAbiAdapter.adaptClass(writer.toByteArray())
        return object : ClassLoader(javaClass.classLoader) {
            fun define(): Class<*> = defineClass("fixture.Reader", bytes, 0, bytes.size)
        }.define()
    }

    @Test fun `an extension decrypts with the name Android uses for the padding`() {
        val type = adapted()
        val key = javax.crypto.spec.SecretKeySpec(ByteArray(16) { it.toByte() }, "AES")
        val iv = javax.crypto.spec.IvParameterSpec(ByteArray(16))
        fun cipher(mode: Int) = (type.getMethod("cipher", String::class.java).invoke(null, "AES/CBC/PKCS7Padding") as javax.crypto.Cipher).apply { init(mode, key, iv) }
        val secret = cipher(javax.crypto.Cipher.ENCRYPT_MODE).doFinal("a source".toByteArray())
        assertEquals("a source", String(cipher(javax.crypto.Cipher.DECRYPT_MODE).doFinal(secret)))
        assertNotNull(type.getMethod("cipher", String::class.java, String::class.java).invoke(null, "AES/ECB/PKCS7Padding", "BC"))
    }

    @Test fun `an extension's patterns know every script as on Android`() {
        val type = adapted()
        fun regex(text: String) = type.getMethod("regex", String::class.java).invoke(null, text) as Regex
        fun regex(text: String, option: RegexOption) = type.getMethod("regex", String::class.java, RegexOption::class.java).invoke(null, text, option) as Regex
        fun regex(text: String, options: Set<RegexOption>) = type.getMethod("regex", String::class.java, Set::class.java).invoke(null, text, options) as Regex
        fun pattern(text: String) = type.getMethod("pattern", String::class.java).invoke(null, text) as java.util.regex.Pattern

        val title = "\u0627\u0644\u062D\u0644\u0642\u0629 3 \u0130stanbul"
        assertEquals(title, regex("[^\\w\\s]").replace("$title!", ""))
        assertEquals(title, pattern("[^\\w\\s]").matcher("$title!").replaceAll(""))
        assertEquals("3", regex("season\\s*(\\d+)", RegexOption.IGNORE_CASE).find("Season\u00A03")?.groupValues?.get(1))
        assertTrue(regex("\\d+", setOf(RegexOption.MULTILINE)).matches("\u0663"))
        assertTrue(regex("\\p{Arabic}+").containsMatchIn(title))
        assertTrue(pattern("[\\p{Han}\\p{L}]+").matcher("\u6F22").matches())

        assertTrue(regex("a\\w", RegexOption.LITERAL).matches("a\\w"), "taken as it is written")
        assertTrue(regex("a\\w", setOf(RegexOption.LITERAL)).matches("a\\w"))
        assertTrue((type.getMethod("literal", String::class.java).invoke(null, "a\\w") as java.util.regex.Pattern).matcher("a\\w").matches())
    }
}
