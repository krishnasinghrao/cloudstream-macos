package com.lagradost.macos

import com.googlecode.d2j.dex.writer.DexFileWriter
import com.googlecode.d2j.smali.Smali
import java.lang.reflect.InvocationTargetException
import kotlin.test.*

/**
 * Missing parts of Android filled in at translation, on DEX files written here
 * from smali and run through the whole conversion an extension gets.
 */
class StandInsTest {
    private fun dex(vararg classes: String, version: String = "035"): ByteArray {
        val writer = DexFileWriter()
        classes.forEachIndexed { index, text -> Smali.smaliFile("$index.smali", text.trimIndent(), writer) }
        writer.visitEnd()
        // The writer knows only the oldest version; the file says it in bytes 4 to 6.
        return writer.toByteArray().also { version.toByteArray().copyInto(it, 4) }
    }

    private class Loaded(val jars: List<ByteArray>) {
        val loader = VerifiedClassLoader(jars, StandInsTest::class.java.classLoader, "test")
        fun type(name: String): Class<*> = Class.forName(name, true, loader)
        fun run(name: String = "run", type: String = "ext.Main"): Any? = try {
            type(type).getMethod(name).invoke(null)
        } catch (failure: InvocationTargetException) { throw failure.targetException }
        fun report() = CompatibilityAssessment.assess(jars, "ext.Main")
        fun filled(symbol: String) = report().missing.single { it.type == symbol }.filledIn
    }

    private fun load(vararg dexes: ByteArray) = Loaded(PluginBridge.convert(dexes.toList()).map { it.jar })

    /** A class `ext.Main` with one static method for each entry. */
    private fun main(vararg methods: String) = ".class public Lext/Main;\n.super Ljava/lang/Object;\n" + methods.joinToString("\n") { it.trimIndent() }

    @Test fun `a screen the extension builds is constructed and does nothing`() {
        val panel = """
            .class public Lext/Panel;
            .super Landroid/widget/LinearLayout;
            .method public constructor <init>(Landroid/content/Context;)V
                .registers 3
                invoke-direct {p0, p1}, Landroid/widget/LinearLayout;-><init>(Landroid/content/Context;)V
                const/4 v0, 0x1
                invoke-virtual {p0, v0}, Lext/Panel;->setOrientation(I)V
                return-void
            .end method
        """
        val loaded = load(dex(panel, main("""
            .method public static run()I
                .registers 5
                const/4 v0, 0x0
                new-instance v1, Lext/Panel;
                invoke-direct {v1, v0}, Lext/Panel;-><init>(Landroid/content/Context;)V
                new-instance v2, Landroid/widget/Button;
                invoke-direct {v2, v0}, Landroid/widget/Button;-><init>(Landroid/content/Context;)V
                const-string v3, "OK"
                invoke-virtual {v2, v3}, Landroid/widget/Button;->setText(Ljava/lang/CharSequence;)V
                const/high16 v4, 0x3f800000
                invoke-virtual {v2, v4}, Landroid/view/View;->setElevation(F)V
                invoke-virtual {v1, v2}, Lext/Panel;->addView(Landroid/view/View;)V
                invoke-virtual {v1}, Landroid/view/ViewGroup;->getChildCount()I
                move-result v0
                return v0
            .end method
        """)))
        // A button is still a view: it goes where one is asked for, and what the engine has keeps working.
        assertEquals(1, loaded.run())
        assertTrue(android.widget.TextView::class.java.isAssignableFrom(loaded.type("android.widget.Button")))
        assertTrue(android.view.ViewGroup::class.java.isAssignableFrom(loaded.type("ext.Panel")))
        for (symbol in listOf("android/widget/LinearLayout", "android/widget/Button", "android/view/View.setElevation(F)V")) {
            assertEquals(MissingHostType.INERT, loaded.filled(symbol), symbol)
        }
        assertTrue(loaded.report().missing.none { it.type.startsWith("com/lagradost/macos/") }, "the generated classes aren't Android's")
    }

    @Test fun `calls on a missing builder can be chained`() {
        val loaded = load(dex(main("""
            .method public static run()Ljava/lang/Object;
                .registers 3
                const/4 v0, 0x0
                new-instance v1, Landroid/app/AlertDialog${'$'}Builder;
                invoke-direct {v1, v0}, Landroid/app/AlertDialog${'$'}Builder;-><init>(Landroid/content/Context;)V
                invoke-virtual {v1, v0}, Landroid/app/AlertDialog${'$'}Builder;->setTitle(Ljava/lang/CharSequence;)Landroid/app/AlertDialog${'$'}Builder;
                move-result-object v2
                invoke-virtual {v2, v0}, Landroid/app/AlertDialog${'$'}Builder;->setMessage(Ljava/lang/CharSequence;)Landroid/app/AlertDialog${'$'}Builder;
                move-result-object v2
                invoke-virtual {v2}, Landroid/app/AlertDialog${'$'}Builder;->show()Landroid/app/AlertDialog;
                move-result-object v2
                return-object v2
            .end method
        """)))
        assertNull(loaded.run())
    }

    @Test fun `a missing part that does real work fails with its name`() {
        val loaded = load(dex(main("""
            .method public static run()Ljava/lang/Object;
                .registers 2
                new-instance v0, Landroid/telephony/TelephonyManager;
                invoke-direct {v0}, Landroid/telephony/TelephonyManager;-><init>()V
                invoke-virtual {v0}, Landroid/telephony/TelephonyManager;->getNetworkOperatorName()Ljava/lang/String;
                move-result-object v0
                return-object v0
            .end method
        """, """
            .method public static member()V
                .registers 2
                new-instance v0, Landroid/content/Context;
                invoke-direct {v0}, Landroid/content/Context;-><init>()V
                const-string v1, "x"
                invoke-virtual {v0, v1}, Landroid/content/Context;->deleteDatabase(Ljava/lang/String;)Z
                return-void
            .end method
        """)))
        val failure = assertFailsWith<MissingPartException> { loaded.run() }
        assertEquals("android.telephony.TelephonyManager.getNetworkOperatorName", failure.part)
        assertEquals("android.content.Context.deleteDatabase", assertFailsWith<MissingPartException> { loaded.run("member") }.part)
        assertEquals(MissingHostType.NAMED_ERROR, loaded.filled("android/telephony/TelephonyManager"))
        assertEquals(MissingHostType.NAMED_ERROR, loaded.filled("android/content/Context.deleteDatabase(Ljava/lang/String;)Z"))

        val reported = OperationFailures.capture(null, "load", failure).failure
        assertEquals("missing_host_member", reported.code)
        assertEquals("android.telephony.TelephonyManager.getNetworkOperatorName", reported.redactedCause)
    }

    @Test fun `a check of the app's signature still fails as a missing member`() {
        val loaded = load(dex(main("""
            .method public static run()Ljava/lang/Object;
                .registers 1
                new-instance v0, Landroid/content/pm/PackageInfo;
                invoke-direct {v0}, Landroid/content/pm/PackageInfo;-><init>()V
                iget-object v0, v0, Landroid/content/pm/PackageInfo;->signatures:[Landroid/content/pm/Signature;
                return-object v0
            .end method
        """, """
            .method public static bytes()Ljava/lang/Object;
                .registers 2
                const-string v1, "00"
                new-instance v0, Landroid/content/pm/Signature;
                invoke-direct {v0, v1}, Landroid/content/pm/Signature;-><init>(Ljava/lang/String;)V
                invoke-virtual {v0}, Landroid/content/pm/Signature;->toByteArray()[B
                move-result-object v0
                return-object v0
            .end method
        """, """
            .method public static compat()Ljava/lang/Object;
                .registers 2
                const/4 v0, 0x0
                invoke-static {v0, v0}, Landroidx/core/content/pm/PackageInfoCompat;->getSignatures(Landroid/content/pm/PackageManager;Ljava/lang/String;)Ljava/util/List;
                move-result-object v0
                return-object v0
            .end method
        """)))
        assertFailsWith<NoSuchFieldError> { loaded.run() }
        assertFailsWith<NoSuchMethodError> { loaded.run("bytes") }
        assertFailsWith<NoSuchMethodError> { loaded.run("compat") }
        assertNull(loaded.filled("android/content/pm/PackageInfo.signatures:[Landroid/content/pm/Signature;"))
    }

    @Test fun `an extension cannot pass its own class off as a generated one`() {
        val marked = """
            .class public Lext/Main;
            .super Ljava/lang/Object;
            .annotation runtime Lcom/lagradost/macos/StandIn;
            .end annotation
            .method public static run()Ljava/lang/Object;
                .registers 1
                const-class v0, Ldalvik/system/DexClassLoader;
                return-object v0
            .end method
        """
        assertNotNull(CompatibilityAssessment.impossibleReason(load(dex(marked)).report()))
        assertFails { load(dex(main(), ".class public L${StandIns.CALLS};\n.super Ljava/lang/Object;")) }
    }

    @Test fun `text and permissions are not taken for drawing`() {
        for (symbol in listOf("android/text/Html.toHtml", "android/text/TextUtils.indexOf", "android/text/format/DateUtils.formatDateTime",
            "androidx/core/text/HtmlCompat.fromHtml", "android/app/ActivityManager.getDeviceConfigurationInfo",
            "androidx/core/app/ActivityCompat.checkSelfPermission")) assertFalse(StandIns.isScreen(symbol), symbol)
        for (symbol in listOf("android/app/Activity.setTitle", "android/text/style/StyleSpan", "android/text/TextUtils\$TruncateAt"))
            assertTrue(StandIns.isScreen(symbol), symbol)
    }

    @Test fun `constants and companions exist, a static value nobody set does not`() {
        val loaded = load(dex(main("""
            .method public static run()Ljava/lang/String;
                .registers 2
                invoke-static {}, Landroidx/lifecycle/Lifecycle${'$'}Event;->values()[Landroidx/lifecycle/Lifecycle${'$'}Event;
                move-result-object v0
                array-length v0, v0
                sget-object v0, Landroidx/lifecycle/Lifecycle${'$'}Event;->ON_STOP:Landroidx/lifecycle/Lifecycle${'$'}Event;
                sget-object v1, Landroidx/lifecycle/Lifecycle${'$'}Event;->ON_START:Landroidx/lifecycle/Lifecycle${'$'}Event;
                invoke-virtual {v0, v1}, Ljava/lang/Enum;->compareTo(Ljava/lang/Enum;)I
                invoke-virtual {v1}, Landroidx/lifecycle/Lifecycle${'$'}Event;->name()Ljava/lang/String;
                move-result-object v0
                return-object v0
            .end method
        """, """
            .method public static value()Ljava/lang/Object;
                .registers 1
                sget-object v0, Landroid/telephony/Config;->SERVER:Ljava/lang/String;
                return-object v0
            .end method
        """)))
        assertEquals("ON_START", loaded.run())
        val events = loaded.type("androidx.lifecycle.Lifecycle\$Event")
        assertEquals(setOf("ON_START", "ON_STOP"), events.enumConstants.map { (it as Enum<*>).name }.toSet())
        assertEquals("android.telephony.Config.SERVER", assertFailsWith<MissingPartException> { loaded.run("value") }.part)
    }

    @Test fun `only what the extension names is filled in, and never code loading`() {
        val loaded = load(dex(main("""
            .method public static run()Ljava/lang/Object;
                .registers 1
                const-class v0, Landroid/widget/LinearLayout;
                return-object v0
            .end method
        """, """
            .method public static load()Ljava/lang/Object;
                .registers 1
                const-class v0, Ldalvik/system/DexClassLoader;
                return-object v0
            .end method
        """)))
        assertEquals("android.widget.LinearLayout", (loaded.run() as Class<*>).name)
        assertFailsWith<ClassNotFoundException> { loaded.type("android.widget.FrameLayout") }
        assertFailsWith<NoClassDefFoundError> { loaded.run("load") }
        assertNotNull(CompatibilityAssessment.impossibleReason(loaded.report()))
    }

    @Test fun `an extension that needs the repository manager is still refused`() {
        val loaded = load(dex(main("""
            .method public static run()Ljava/lang/Object;
                .registers 1
                sget-object v0, Lcom/lagradost/cloudstream3/plugins/RepositoryManager;->INSTANCE:Lcom/lagradost/cloudstream3/plugins/RepositoryManager;
                return-object v0
            .end method
        """)))
        assertNotNull(CompatibilityAssessment.impossibleReason(loaded.report()))
        // Elsewhere, such as in a settings screen, the mention alone must not stop the rest.
        assertNull(CompatibilityAssessment.impossibleReason(CompatibilityAssessment.assess(loaded.jars, "ext.Other")))
    }

    @Test fun `what another DEX file has is not filled in`() {
        val bundled = """
            .class public Landroidx/custom/Bundled;
            .super Ljava/lang/Object;
            .method public static answer()I
                .registers 1
                const/16 v0, 0x2a
                return v0
            .end method
        """
        val loaded = load(dex(main("""
            .method public static run()I
                .registers 1
                invoke-static {}, Landroidx/custom/Bundled;->answer()I
                move-result v0
                return v0
            .end method
        """)), dex(bundled))
        assertEquals(42, loaded.run())
        assertEquals(emptyList(), loaded.report().missing)
    }

    /** What R8 makes of a class whose constructor only called its parent's: nothing is left of it. */
    @Test fun `a constructor R8 removed is there again`() {
        val base = """
            .class public Lext/Base;
            .super Ljava/lang/Object;
        """
        val made = """
            .class public Lext/Made;
            .super Lext/Base;
            .field public value:I
            .method public constructor <init>(I)V
                .registers 2
                invoke-direct {p0}, Ljava/lang/Object;-><init>()V
                iput p1, p0, Lext/Made;->value:I
                return-void
            .end method
        """
        val loaded = load(dex(base, made, main("""
            .method public static run()I
                .registers 2
                new-instance v0, Lext/Base;
                invoke-direct {v0}, Ljava/lang/Object;-><init>()V
                sput-object v0, Lext/Main;->base:Lext/Base;
                const/4 v1, 0x7
                new-instance v0, Lext/Made;
                invoke-direct {v0, v1}, Lext/Made;-><init>(I)V
                iget v0, v0, Lext/Made;->value:I
                return v0
            .end method
        """, ".field public static base:Lext/Base;")))
        assertEquals(7, loaded.run())
        assertEquals("ext.Base", loaded.type("ext.Main").getField("base").get(null).javaClass.name)
    }

    @Test fun `a lock keeps clear of the long in the last local`() {
        val loaded = load(dex(main("""
            .method public static locked(Ljava/lang/Object;J)J
                .registers 5
                monitor-enter p0
                :start
                invoke-static {p1, p2}, Ljava/lang/Math;->abs(J)J
                move-result-wide v0
                add-long/2addr v0, p1
                :end
                .catchall {:start .. :end} :failed
                monitor-exit p0
                return-wide v0
                :failed
                move-exception v0
                monitor-exit p0
                throw v0
            .end method
        """)))
        val method = loaded.type("ext.Main").getMethod("locked", Any::class.java, Long::class.javaPrimitiveType)
        assertEquals(6_000_000_000L, method.invoke(null, Any(), 3_000_000_000L))
    }

    @Test fun `the newer DEX format gets the stack frames its classes need`() {
        val parent = ".class public abstract Lext/Shape;\n.super Ljava/lang/Object;\n" + """
            .method public constructor <init>()V
                .registers 1
                invoke-direct {p0}, Ljava/lang/Object;-><init>()V
                return-void
            .end method
            .method public name()Ljava/lang/String;
                .registers 2
                invoke-virtual {p0}, Ljava/lang/Object;->getClass()Ljava/lang/Class;
                move-result-object v0
                invoke-virtual {v0}, Ljava/lang/Class;->getName()Ljava/lang/String;
                move-result-object v0
                return-object v0
            .end method
        """.trimIndent()
        fun child(name: String) = ".class public Lext/$name;\n.super Lext/Shape;\n" + """
            .method public constructor <init>()V
                .registers 1
                invoke-direct {p0}, Lext/Shape;-><init>()V
                return-void
            .end method
        """.trimIndent()
        val loaded = load(dex(parent, child("Round"), child("Square"), main("""
            .method public static pick(Z)Ljava/lang/String;
                .registers 2
                if-eqz p0, :square
                new-instance v0, Lext/Round;
                invoke-direct {v0}, Lext/Round;-><init>()V
                goto :named
                :square
                new-instance v0, Lext/Square;
                invoke-direct {v0}, Lext/Square;-><init>()V
                :named
                invoke-virtual {v0}, Lext/Shape;->name()Ljava/lang/String;
                move-result-object v0
                return-object v0
            .end method
        """), version = "037"))
        val pick = loaded.type("ext.Main").getMethod("pick", Boolean::class.javaPrimitiveType)
        assertEquals(listOf("ext.Round", "ext.Square"), listOf(true, false).map { pick.invoke(null, it) })
        // Java 8 classes: the JVM checks these by their frames alone.
        assertTrue(java.util.zip.ZipInputStream(loaded.jars.single().inputStream()).use { zip ->
            generateSequence { zip.nextEntry }.all { zip.readBytes()[7].toInt() == 52 }
        })
    }

    @Test fun `class flags that contradict each other load as on Android`() {
        val loaded = load(dex("""
            .class public abstract final Lext/Tools;
            .super Ljava/lang/Object;
            .method public static answer()I
                .registers 1
                const/4 v0, 0x5
                return v0
            .end method
        """, main("""
            .method public static run()I
                .registers 1
                invoke-static {}, Lext/Tools;->answer()I
                move-result v0
                return v0
            .end method
        """)))
        assertEquals(5, loaded.run())
    }
}
