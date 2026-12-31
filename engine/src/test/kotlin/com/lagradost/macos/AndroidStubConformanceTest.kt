package com.lagradost.macos

import android.content.Context
import android.net.Uri
import android.util.Base64
import java.io.File
import kotlin.test.*

/** Android API contracts the stubs must honor. */
class AndroidStubConformanceTest {
    @BeforeTest fun before() = ExtensionTestSupport.resetHome()

    @Test fun `pair exposes public final fields like Android`() {
        val field = android.util.Pair::class.java.getField("first")
        assertTrue(java.lang.reflect.Modifier.isPublic(field.modifiers) && java.lang.reflect.Modifier.isFinal(field.modifiers))
        assertEquals("a", android.util.Pair("a", "b").first)
    }

    @Test fun `uri query parameters decode and encoding matches Android`() {
        val uri = Uri.parse("https://h.invalid/p?q=a%2Fb&s=x+y&e=")
        assertEquals("a/b", uri.getQueryParameter("q"))
        assertEquals("x y", uri.getQueryParameter("s"))
        assertEquals("", uri.getQueryParameter("e"))
        assertEquals("a%20b%2Fc%26d", Uri.encode("a b/c&d"))
        assertEquals("a/b", Uri.encode("a/b", "/"))
        assertEquals("a+b c", Uri.decode("a+b%20c"))
        val built = Uri.parse("https://h.invalid/p").buildUpon().appendQueryParameter("q", "a&admin=1").build()
        assertEquals("https://h.invalid/p?q=a%26admin%3D1", built.toString())
        assertEquals("a&admin=1", built.getQueryParameter("q"))
        assertEquals(listOf("q"), built.getQueryParameterNames().toList())
    }

    @Test fun `adding a parameter keeps the rest of the address as written`() {
        fun added(address: String) = Uri.parse(address).buildUpon().appendQueryParameter("dl", "1").build().toString()
        assertEquals("https://cdn.example/My%20Show/ep%5B1%5D.mp4?token=a%2Bb&dl=1",
            added("https://cdn.example/My%20Show/ep%5B1%5D.mp4?token=a%2Bb"))
        assertEquals("https://cdn.example/v/abc:def,1/x=1/?dl=1", added("https://cdn.example/v/abc:def,1/x=1/"))
        assertEquals("https://cdn.example/a?flag&e=1==&dl=1#part%202", added("https://cdn.example/a?flag&e=1==#part%202"))
        // Text given to the builder is still encoded.
        assertEquals("https://h.invalid/a%20b#c%20d", Uri.parse("https://h.invalid").buildUpon().path("/a b").fragment("c d").build().toString())
    }

    @Test fun `uri path and fragment are decoded, and available as written`() {
        val uri = Uri.parse("https://h.invalid/a%2Fb/c%20d?q=a%2Fb#x%20y")
        assertEquals("/a/b/c d", uri.getPath())
        assertEquals(listOf("a/b", "c d"), uri.getPathSegments())
        assertEquals("c d", uri.getLastPathSegment())
        assertEquals("x y", uri.getFragment())
        assertEquals("/a%2Fb/c%20d", uri.getEncodedPath())
        assertEquals("q=a%2Fb", uri.getEncodedQuery())
        assertEquals("x%20y", uri.getEncodedFragment())
    }

    /** A scraped URL that ends in a line break keeps its scheme and host, as on Android. */
    @Test fun `uri keeps scheme and host when the string has a line break`() {
        for (end in listOf("\n", "\r\n")) {
            val uri = Uri.parse("https://example.com/watch?id=1$end")
            assertEquals("https", uri.getScheme(), "ending ${end.length}")
            assertEquals("example.com", uri.getHost())
            assertEquals("/watch", uri.getPath())
            assertEquals("1$end", uri.getQueryParameter("id"))
        }
        val broken = Uri.parse("https://example.com/a\nb")
        assertEquals("example.com", broken.getHost())
        assertEquals("/a\nb", broken.getPath())
    }

    @Test fun `base64 wraps like Android default and decodes wrapped input`() {
        val data = ByteArray(100) { it.toByte() }
        val wrapped = Base64.encodeToString(data, Base64.DEFAULT)
        assertTrue(wrapped.lines().first().length == 76 && wrapped.endsWith("\n"))
        assertFalse(Base64.encodeToString(data, Base64.NO_WRAP).contains("\n"))
        assertTrue(Base64.encodeToString(data, Base64.CRLF).contains("\r\n"))
        assertContentEquals(data, Base64.decode(wrapped, Base64.DEFAULT))
        assertContentEquals(data, Base64.decode(Base64.encodeToString(data, Base64.NO_PADDING or Base64.NO_WRAP), Base64.DEFAULT))
        assertContentEquals(data, Base64.decode(Base64.encodeToString(data, Base64.URL_SAFE or Base64.NO_WRAP), Base64.URL_SAFE))
        assertFailsWith<IllegalArgumentException> { Base64.decode("*not base64*", Base64.DEFAULT) }
        assertEquals("ABC", String(Base64.decode("QUJD\"", Base64.DEFAULT)), "stray characters are skipped")
        assertEquals("ABC", String(Base64.decode("\u00a0Q.U-J_D", Base64.DEFAULT)), "also those of the other alphabet")
        assertEquals("", Base64.encodeToString(ByteArray(0), Base64.DEFAULT))
    }

    @Test fun `context storage follows the configured data root and is namespaced`() {
        val a = Context(File(CloudDirs.extensionDataDir, "a"))
        val b = Context(File(CloudDirs.extensionDataDir, "b"))
        assertTrue(a.getFilesDir().path.startsWith(CloudDirs.home.path))
        assertTrue(Context().getCacheDir().path.startsWith(CloudDirs.home.path), "host context also respects cs.cloudstream.home")
        a.getSharedPreferences("prefs", Context.MODE_PRIVATE).edit().putString("k", "a").commit()
        assertNull(b.getSharedPreferences("prefs", Context.MODE_PRIVATE).getString("k", null))
        assertFailsWith<IllegalArgumentException> { a.getDir("../escape", 0) }
    }

    @Test fun `shared preferences follow Android editor semantics and persist`() {
        val dir = File(CloudDirs.extensionDataDir, "prefs-test")
        val prefs = Context(dir).getSharedPreferences("s", 0)
        var notified = 0
        val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, _ -> notified++ }
        prefs.registerOnSharedPreferenceChangeListener(listener)
        assertTrue(prefs.edit().putString("s", "v").putInt("i", 3).putBoolean("b", true).putStringSet("set", mutableSetOf("x")).commit())
        assertEquals("v", prefs.getString("s", null)); assertEquals(3, prefs.getInt("i", 0))
        assertEquals<Set<String>?>(setOf("x"), prefs.getStringSet("set", null))
        prefs.edit().remove("s").apply()
        assertFalse(prefs.contains("s"))
        prefs.edit().clear().putLong("l", 9).commit()
        assertEquals(setOf("l"), prefs.getAll().keys)
        assertTrue(notified > 0)
        val file = File(dir, "shared_prefs/s.json")
        assertTrue(file.isFile)
        assertTrue(file.readText().contains("\"l\""))
    }

    @Test fun `default preferences are the extension's own file under Android's default name`() {
        val context = Context(File(CloudDirs.extensionDataDir, "default-prefs"))
        val prefs = android.preference.PreferenceManager.getDefaultSharedPreferences(context)
        prefs.edit().putString("server", "two").commit()
        assertEquals("two", androidx.preference.PreferenceManager.getDefaultSharedPreferences(context).getString("server", null))
        assertEquals("two", context.getSharedPreferences("com.lagradost.cloudstream3_preferences", Context.MODE_PRIVATE).getString("server", null))
        assertNull(android.preference.PreferenceManager.getDefaultSharedPreferences(Context(File(CloudDirs.extensionDataDir, "other")))
            .getString("server", null), "namespaced per extension")
    }

    @Test fun `intents keep their values and starting an activity is a recorded no-op`() {
        val intent = android.content.Intent(android.content.Intent.ACTION_VIEW, Uri.parse("https://site.invalid/title"))
            .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK).putExtra("n", 3).putExtra("s", "v")
        assertEquals(android.content.Intent.ACTION_VIEW, intent.getAction())
        assertEquals("https://site.invalid/title", intent.getDataString())
        assertEquals(3, intent.getIntExtra("n", 0)); assertEquals("v", intent.getStringExtra("s"))
        assertEquals(android.content.Intent.FLAG_ACTIVITY_NEW_TASK, intent.getFlags())
        val chooser = android.content.Intent.createChooser(intent, "Open with")
        assertEquals(android.content.Intent.ACTION_CHOOSER, chooser.getAction())
        Context(File(CloudDirs.extensionDataDir, "intent")).startActivity(intent) // must not throw
        android.widget.Toast.makeText(null, "Saved", android.widget.Toast.LENGTH_SHORT).show()
    }

    @Test fun `launch options parse strictly and fail closed`() {
        assertEquals(LaunchOptions(), LaunchOptions.parse(null))
        val parsed = LaunchOptions.parse("""{"safeMode":true,"policy":{"allowCommunityTier":false,"managed":true}}""")
        assertTrue(parsed.safeMode)
        assertFalse(parsed.policy.allowCommunityTier)
        val invalid = LaunchOptions.parse("{not json")
        assertTrue(invalid.safeMode && !invalid.policy.allowCommunityTier && invalid.policy.allowedRepositories!!.isEmpty())
        val policy = ExtensionPolicy(allowedRepositories = listOf("https://a.invalid/repo.json"), allowUserRepositories = false)
        assertTrue(policy.repositoryAllowed("https://a.invalid/repo.json"))
        assertFalse(policy.repositoryAllowed("https://b.invalid/repo.json"))
        assertFailsWith<PolicyException> { policy.requireRepository("https://b.invalid/repo.json", userInitiated = true) }
    }

    @Test fun `the Android version is there and names the API the host types follow`() {
        // Extensions read these as static fields of the nested classes.
        assertEquals(35, android.os.Build.VERSION::class.java.getField("SDK_INT").getInt(null))
        assertEquals("15", android.os.Build.VERSION::class.java.getField("RELEASE").get(null))
        assertEquals("android.os.Build\$VERSION", android.os.Build.VERSION::class.java.name)
        assertEquals(26, android.os.Build.VERSION_CODES::class.java.getField("O").getInt(null))
        assertTrue(CompatibilityAssessment.hostProvides("android/os/Build\$VERSION"))
    }

    /** A missing one stops an extension with NoSuchFieldError while it loads: many describe the device to themselves then. */
    @Test fun `every field Android's Build declares can be read`() {
        val build = android.os.Build::class.java
        for (name in listOf("BOARD", "BOOTLOADER", "BRAND", "CPU_ABI", "CPU_ABI2", "DEVICE", "DISPLAY", "FINGERPRINT", "HARDWARE",
            "HOST", "ID", "MANUFACTURER", "MODEL", "ODM_SKU", "PRODUCT", "RADIO", "SERIAL", "SKU", "SOC_MANUFACTURER", "SOC_MODEL",
            "TAGS", "TYPE", "UNKNOWN", "USER")) {
            val field = build.getField(name)
            assertTrue(java.lang.reflect.Modifier.isStatic(field.modifiers), name)
            assertEquals(String::class.java, field.type, name)
            assertNotNull(field.get(null), name)
        }
        assertEquals(Long::class.javaPrimitiveType, build.getField("TIME").type)
        for (name in listOf("SUPPORTED_ABIS", "SUPPORTED_32_BIT_ABIS", "SUPPORTED_64_BIT_ABIS")) {
            assertEquals(Array<String>::class.java, build.getField(name).type, name)
        }
        assertEquals("unknown", build.getMethod("getSerial").invoke(null))
    }

    @Test fun `extensions that ask whether this is a TV learn that it isn't`() {
        val service = Context().getSystemService("uimode") as android.app.UiModeManager
        assertEquals(1, service.getCurrentModeType())
    }

    @Test fun `colors are the numbers Android computes`() {
        val color = android.graphics.Color::class.java
        assertEquals(0xFF336699.toInt(), color.getMethod("parseColor", String::class.java).invoke(null, "#336699"))
        assertEquals(0x80336699.toInt(), android.graphics.Color.parseColor("#80336699"))
        assertEquals(android.graphics.Color.CYAN, android.graphics.Color.parseColor("Aqua"))
        assertEquals(0xFF010203.toInt(), android.graphics.Color.rgb(1, 2, 3))
        assertEquals(android.graphics.Color.WHITE, android.graphics.Color.argb(1f, 1f, 1f, 1f))
        assertEquals(0x80, android.graphics.Color.alpha(0x80336699.toInt()))
        assertEquals(listOf(0x33, 0x66, 0x99), 0x80336699.toInt().let {
            listOf(android.graphics.Color.red(it), android.graphics.Color.green(it), android.graphics.Color.blue(it))
        })
        for (malformed in listOf("", "#12345", "#zz3366", "no such color")) {
            assertFailsWith<IllegalArgumentException>(malformed) { android.graphics.Color.parseColor(malformed) }
        }
    }

    @Test fun `the browser's own user agent is there before any page`() {
        val agent = android.webkit.WebSettings::class.java.getMethod("getDefaultUserAgent", Context::class.java).invoke(null, Context())
        assertEquals(android.webkit.WebView(Context()).getSettings().getUserAgentString(), agent)
    }

    /** #69: UI and package types that popular extensions reach while loading or searching. */
    @Test fun `typefaces keep family and style like Android`() {
        assertEquals(android.graphics.Typeface.NORMAL, android.graphics.Typeface.DEFAULT.getStyle())
        assertTrue(android.graphics.Typeface.DEFAULT_BOLD.isBold())
        val boldItalic = android.graphics.Typeface.create(android.graphics.Typeface.SERIF, android.graphics.Typeface.BOLD_ITALIC)
        assertTrue(boldItalic.isBold() && boldItalic.isItalic())
        assertEquals(android.graphics.Typeface.create("serif", android.graphics.Typeface.BOLD_ITALIC), boldItalic)
        assertSame(android.graphics.Typeface.DEFAULT_BOLD, android.graphics.Typeface.defaultFromStyle(android.graphics.Typeface.BOLD))
        assertTrue(android.graphics.Typeface.create(null as android.graphics.Typeface?, 700, true).let { it.isBold() && it.isItalic() })
        assertEquals(android.graphics.Typeface.NORMAL, android.graphics.Typeface.createFromAsset(null, "fonts/missing.ttf").getStyle())
        // Static fields, as extensions read them, by JVM descriptor.
        val field = android.graphics.Typeface::class.java.getField("MONOSPACE")
        assertTrue(java.lang.reflect.Modifier.isStatic(field.modifiers) && java.lang.reflect.Modifier.isFinal(field.modifiers))
    }

    @Test fun `view groups keep their children in order and refuse what Android refuses`() {
        val group = object : android.view.ViewGroup(null) {
            override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {}
        }
        val first = android.widget.TextView(null)
        val second = android.view.View(null)
        group.addView(first)
        group.addView(second, 0, android.view.ViewGroup.MarginLayoutParams(android.view.ViewGroup.LayoutParams.MATCH_PARENT,
            android.view.ViewGroup.LayoutParams.WRAP_CONTENT).apply { setMargins(1, 2, 3, 4) })
        assertEquals(2, group.getChildCount())
        assertSame(second, group.getChildAt(0))
        assertNull(group.getChildAt(5))
        assertEquals(1, group.indexOfChild(first))
        val params = second.getLayoutParams() as android.view.ViewGroup.MarginLayoutParams
        assertEquals(android.view.ViewGroup.LayoutParams.MATCH_PARENT, params.width)
        assertEquals(4, android.view.ViewGroup.MarginLayoutParams(params).bottomMargin)
        assertFailsWith<IllegalArgumentException> { group.addView(null) }
        assertFailsWith<IllegalStateException> { group.addView(first) }
        assertFailsWith<IndexOutOfBoundsException> { group.addView(android.view.View(null), 9) }
        val appended = android.view.View(null)
        group.addView(appended, -5)
        assertSame(appended, group.getChildAt(2), "any negative index appends, as on Android")
        group.removeView(appended)
        assertFailsWith<IllegalArgumentException> { first.setLayoutParams(null) }
        group.removeView(second)
        assertSame(first, group.getChildAt(0))
        group.removeAllViews()
        assertEquals(0, group.getChildCount())
    }

    @Test fun `text views keep what they are given`() {
        val text = android.widget.TextView(Context(File(CloudDirs.extensionDataDir, "text-view")))
        assertEquals("", text.getText().toString())
        text.setText("Server")
        text.setHint(null as CharSequence?)
        text.setTypeface(null, android.graphics.Typeface.BOLD)
        text.setTextSize(18f)
        text.setSingleLine()
        text.setPadding(1, 2, 3, 4)
        assertEquals("Server", text.getText().toString())
        assertNull(text.getHint())
        assertTrue(text.getTypeface().isBold())
        assertEquals(18f, text.getTextSize())
        assertEquals(1, text.getMaxLines())
        assertEquals(4, text.getPaddingBottom())
        text.setText(null as CharSequence?)
        assertEquals("", text.getText().toString())
    }

    @Test fun `package manager knows only the host package`() {
        val context = Context(File(CloudDirs.extensionDataDir, "package-manager"))
        val packages = context.getPackageManager()
        val own = packages.getPackageInfo(context.getPackageName(), 0)
        assertEquals(context.getPackageName(), own.packageName)
        assertFalse(own.versionName.isNullOrBlank())
        assertEquals(context.getApplicationInfo().dataDir, own.applicationInfo?.dataDir)
        assertEquals(context.getApplicationInfo().dataDir, packages.getApplicationInfo(context.getPackageName(), 0).dataDir)
        assertFailsWith<android.content.pm.PackageManager.NameNotFoundException> { packages.getPackageInfo("org.videolan.vlc", 0) }
        assertFailsWith<android.content.pm.PackageManager.NameNotFoundException> { packages.getApplicationInfo("org.videolan.vlc", 0) }
        // Android's checked exception type, so `catch (NameNotFoundException e)` and `catch (AndroidException e)` both work.
        assertTrue(android.util.AndroidException::class.java.isAssignableFrom(android.content.pm.PackageManager.NameNotFoundException::class.java))
        assertNull(packages.getLaunchIntentForPackage("org.videolan.vlc"))
        assertFalse(packages.hasSystemFeature(android.content.pm.PackageManager.FEATURE_LEANBACK))
        assertEquals(listOf(context.getPackageName()), packages.getInstalledPackages(0).map { it.packageName })
        assertEquals(android.content.pm.PackageManager.PERMISSION_DENIED, packages.checkPermission("android.permission.INTERNET", "org.videolan.vlc"))
        assertEquals(context.getPackageName(), android.content.ContextWrapper(context).getPackageManager().getPackageInfo(context.getPackageName(), 0).packageName)
    }

    @Test fun `uri tells a host from a path the way Android does`() {
        val relative = Uri.parse("//cdn.example/x.mp4")
        assertEquals("cdn.example", relative.getHost())
        assertEquals("/x.mp4", relative.getPath())
        assertNull(relative.getScheme())
        assertEquals("//cdn.example/x.mp4?q=1", relative.buildUpon().appendQueryParameter("q", "1").build().toString())

        val path = Uri.parse("watch/12")
        assertNull(path.getHost())
        assertNull(path.getAuthority())
        assertEquals("watch/12", path.getPath())
        assertEquals("fallback", path.getHost() ?: "fallback")
        assertSame(path, path.normalizeScheme())

        assertEquals("", Uri.parse("?q=1").getPath())
        assertEquals("1", Uri.parse("?q=1").getQueryParameter("q"))
        assertEquals("", Uri.parse("#part").getPath())

        val opaque = Uri.parse("mailto:a@b.example")
        assertNull(opaque.getHost())
        assertEquals("mailto:a@b.example", opaque.buildUpon().build().toString())
        assertEquals("a@b.example", opaque.getSchemeSpecificPart())
        assertEquals("//x.example/a b", Uri.parse("https://x.example/a%20b#c").getSchemeSpecificPart())
        assertEquals("https://x.example/a", Uri.parse("HTTPS://x.example/a").normalizeScheme().toString())
        assertEquals("/tmp/a", Uri.parse("file:///tmp/a").buildUpon().build().getPath())
    }

    @Test fun `uri reads an empty address, a user name and an IPv6 host`() {
        val empty = Uri.parse("")
        assertNull(empty.getScheme())
        assertNull(empty.getHost())
        assertEquals("", empty.getPath())
        assertEquals("", empty.toString())

        val login = Uri.parse("https://user:pass@host.example:8080/a")
        assertEquals("host.example", login.getHost())
        assertEquals(8080, login.getPort())
        assertEquals("user:pass@host.example:8080", login.getAuthority())
        for ((address, host, port) in listOf(Triple("http://[::1]/a", "[::1]", -1), Triple("http://[::1]:81/a", "[::1]", 81), Triple("http://h.example:/a", "h.example", -1))) {
            assertEquals(host, Uri.parse(address).getHost(), address)
            assertEquals(port, Uri.parse(address).getPort(), address)
        }
    }

    @Test fun `a path given to the uri builder never joins the host name`() {
        fun built(path: String) = Uri.Builder().scheme("https").authority("x.com").path(path).build()
        assertEquals("https://x.com/a/b", built("a/b").toString())
        assertEquals("https://x.com/a/b", built("/a/b").toString())
        assertEquals("https://x.com", built("").toString())
        assertEquals("x.com", built("a/b").getHost())
    }

    @Test fun `a kept preferences editor starts empty after each commit`() {
        val prefs = Context(File(CloudDirs.extensionDataDir, "kept-editor")).getSharedPreferences("s", 0)
        val kept = prefs.edit()
        kept.putString("token", "old").apply()
        prefs.edit().putString("token", "new").apply()
        kept.putString("other", "x").apply()
        assertEquals("new", prefs.getString("token", null))
        kept.clear().apply()
        prefs.edit().putString("token", "newer").apply()
        kept.putString("other", "y").apply()
        assertEquals("newer", prefs.getString("token", null))
        assertEquals("y", prefs.getString("other", null))
    }

    @Test fun `a setting that can't be written stays readable, and only commit says so`() {
        val dir = File(CloudDirs.extensionDataDir, "full-disk")
        val prefs = Context(dir).getSharedPreferences("s", 0)
        assertTrue(prefs.edit().putString("a", "1").commit())
        val folder = File(dir, "shared_prefs")
        assertTrue(folder.deleteRecursively())
        folder.writeText("in the way")
        prefs.edit().putString("b", "2").apply()
        assertEquals("2", prefs.getString("b", null))
        assertFalse(prefs.edit().putString("c", "3").commit())
        assertEquals("3", prefs.getString("c", null), "as on Android, until the process ends")
    }

    @Test fun `the device id is random, kept, and another one for each extension`() {
        fun id(extension: String) = android.provider.Settings.Secure.getString(
            Context(File(CloudDirs.extensionDataDir, extension)).getContentResolver(), android.provider.Settings.Secure.ANDROID_ID)
        val first = assertNotNull(id("one"))
        assertTrue(first.matches(Regex("[0-9a-f]{16}")), first)
        assertEquals(first, id("one"))
        assertNotEquals(first, id("two"))
        assertNull(android.provider.Settings.Secure.getString(Context().getContentResolver(), "bluetooth_name"))
        assertEquals(3, android.provider.Settings.Global.getInt(null, "airplane_mode_on", 3))
    }

    @Test fun `a content resolver opens files and has no other content`() {
        val context = Context(File(CloudDirs.extensionDataDir, "resolver"))
        val file = File(context.getFilesDir(), "a b.txt")
        val resolver = context.getContentResolver()
        resolver.openOutputStream(Uri.parse("file://${file.path.replace(" ", "%20")}"))!!.use { it.write("hello".toByteArray()) }
        assertEquals("hello", file.readText())
        assertFailsWith<java.io.FileNotFoundException> { resolver.openInputStream(Uri.parse("content://media/external/video/1")) }
    }

    @Test fun `an LruCache drops what was used longest ago`() {
        val dropped = mutableListOf<String>()
        val cache = object : android.util.LruCache<String, String>(5) {
            override fun sizeOf(key: String, value: String) = value.length
            override fun entryRemoved(evicted: Boolean, key: String, oldValue: String, newValue: String?) { dropped += "$key:$evicted" }
            override fun create(key: String) = if (key == "made") "m" else null
        }
        cache.put("a", "11"); cache.put("b", "22"); assertEquals("11", cache.get("a"))
        cache.put("c", "33")
        assertNull(cache.get("b"))
        assertEquals(listOf("b:true"), dropped)
        assertEquals("m", cache.get("made"))
        assertEquals(5, cache.size())
        cache.put("a", "1"); assertEquals("a:false", dropped.last())
        cache.evictAll()
        assertEquals(0, cache.size())
        assertFailsWith<IllegalArgumentException> { android.util.LruCache<String, String>(0) }
    }

    @Test fun `an atomic file keeps the old content until a write is finished`() {
        val file = File(CloudDirs.extensionDataDir, "atomic/state.json")
        val atomic = android.util.AtomicFile(file)
        atomic.finishWrite(atomic.startWrite().also { it.write("one".toByteArray()) })
        atomic.failWrite(atomic.startWrite().also { it.write("two".toByteArray()) })
        assertEquals("one", String(atomic.readFully()))
    }

    @Test fun `work given to a view or an activity runs on the main looper`() {
        val main = android.os.Looper.getMainLooper()
        val seen = java.util.concurrent.LinkedBlockingQueue<Boolean>()
        val report = Runnable { seen += android.os.Looper.myLooper() === main }
        android.view.View(null).postDelayed(report, 1)
        android.app.Activity().runOnUiThread(report)
        repeat(2) { assertEquals(true, seen.poll(5, java.util.concurrent.TimeUnit.SECONDS)) }
        val page: android.view.View = android.webkit.WebView(null)
        assertNull((page as android.webkit.WebView).getUrl())
    }

    @Test fun `HTML becomes the text Android makes of it`() {
        fun text(html: String, flags: Int = 0) = android.text.Html.fromHtml(html, flags).toString()
        assertEquals("One & two\nthree\n\nFour\n\n", text("<p>One &amp;  <b>two</b><br>\n three</p><p>Four</p>"))
        assertEquals("One\nTwo\n", text("<p>One</p><p>Two</p>", android.text.Html.FROM_HTML_MODE_COMPACT))
        assertEquals("plain", text(" plain"))
        assertEquals("", text(""))
        assertEquals("&lt;a&gt; &amp; &#233;", android.text.Html.escapeHtml("<a> & \u00e9"))
        val built = android.text.SpannableStringBuilder("ab").append("cd").insert(0, "x").delete(1, 2)
        built.setSpan(Any(), 0, 1, 33)
        assertEquals("xbcd", built.toString())
        assertEquals(4, built.length)
        assertEquals(0, built.getSpans(0, 4, Any::class.java).size)
    }

    @Test fun `the device is an ordinary one that is online and can play everything`() {
        val context = Context()
        assertTrue(context.getResources().getDisplayMetrics().density > 0f)
        assertEquals(1, context.getResources().getConfiguration().uiMode)
        val connections = assertNotNull(context.getSystemService(android.net.ConnectivityManager::class.java))
        val network = assertNotNull(connections.getNetworkCapabilities(connections.getActiveNetwork()))
        assertTrue(network.hasCapability(12) && network.hasTransport(1) && !network.hasTransport(4))
        val types = android.media.MediaCodecList(0).getCodecInfos().flatMap { it.getSupportedTypes().toList() }
        assertTrue("video/hevc" in types && "video/av01" in types)
        assertNull(context.getPackageManager().getPackageArchiveInfo("/tmp/x.apk", 0))
        assertEquals("CloudStream", context.getApplicationInfo().loadLabel(context.getPackageManager()))
        assertEquals(android.content.pm.PackageManager.PERMISSION_DENIED, context.checkSelfPermission("android.permission.CAMERA"))
        assertTrue(android.os.StatFs(CloudDirs.home.path).getAvailableBytes() > 0)
    }
}
