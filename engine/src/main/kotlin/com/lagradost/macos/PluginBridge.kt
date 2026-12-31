package com.lagradost.macos

import com.lagradost.cloudstream3.APIHolder
import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.plugins.BasePlugin
import com.lagradost.cloudstream3.plugins.PluginRegistrationTarget
import com.lagradost.cloudstream3.utils.ExtractorApi
import com.lagradost.cloudstream3.utils.extractorApis
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.ByteArrayInputStream
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.util.Collections
import java.util.IdentityHashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.ZipInputStream

/** Plugin callbacks may report features the macOS host does not implement. */
interface UnsupportedFeatureSink {
    fun unsupported(feature: String)
}

/**
 * Extension runtime (Architecture.md §3.2):
 *
 * committed receipt → verified source bytes → translation (cache keyed by source
 * digest + translation profile, reused only when its digest matches the
 * receipt) → [VerifiedClassLoader] over in-memory verified bytes → staged
 * registration → atomic publication of a generation.
 *
 * Exception barriers contain ordinary failures; hard resource and privilege
 * isolation belongs to the worker boundary (docs/adr).
 */
object PluginBridge {
    /** Bump whenever dex2jar options, the translator or the android.* stub ABI change. */
    const val TRANSLATION_PROFILE = "d2j-2.4/reuse-topo-sync-nodebug/stubs-7/host-abi-3/repro-1/guard-3/frames-1/standins-1"
    private const val RETIRE_DRAIN_MS = 30_000L

    private val json = Json { ignoreUnknownKeys = true }
    private val translationLocks = ConcurrentHashMap<String, Any>()

    class LoadedPlugin internal constructor(
        val installationId: String,
        val generation: String,
        val sourceHash: String,
        val manifestName: String?,
        val plugin: BasePlugin,
        val providers: List<MainAPI>,
        val extractors: List<ExtractorApi>,
        val jarHashes: List<String>,
        val unsupportedFeatures: List<String>,
        /** Static host-compatibility evidence; null for worker-hosted stubs. */
        val compatibility: CapabilityReport? = null,
        /** The extension's own preferences; null for worker-hosted stubs, whose worker holds it. */
        internal val preferences: ExtensionPreferenceStore? = null,
    ) {
        internal val activeCalls = AtomicInteger(0)
        /** Set before draining; leases taken after it are refused. */
        @Volatile internal var retired = false
        val extractorCount: Int get() = extractors.size
    }

    class UnsupportedExtensionException(message: String, cause: Throwable? = null) : IllegalStateException(message, cause)

    /** installation ID → published generation. */
    private val loaded = ConcurrentHashMap<String, LoadedPlugin>()
    private val owners: MutableMap<Any, LoadedPlugin> = Collections.synchronizedMap(IdentityHashMap())
    /** Providers/extractors of retired generations (weak: lets them be collected). Stale references are refused. */
    private val retiredApis: MutableSet<Any> = Collections.synchronizedSet(Collections.newSetFromMap(java.util.WeakHashMap()))

    internal fun prepare(record: DaemonState.InstalledExtension, cs3File: File, reuseTranslation: Boolean): LoadedPlugin {
        DaemonState.requireHealthy()
        val path = cs3File.toPath()
        require(Files.isRegularFile(path, NOFOLLOW_LINKS)) { "Extension source is missing" }
        require(Files.size(path) <= RepositoryTransport.MAX_ARTIFACT_BYTES) { "Extension source exceeds size limit" }
        val source = Files.readAllBytes(path)
        require(ArtifactDigest.sha256(source) == record.artifactHash) { "Artifact differs from installation receipt" }

        var pluginClassName: String? = null
        var manifestName: String? = null
        var requiresResources = false
        val dexEntries = sortedMapOf<Int, ByteArray>()
        var resourceTable: ByteArray? = null
        val assets = HashMap<String, ByteArray>()
        var hasAndroidUi = false
        var expanded = 0L
        ZipInputStream(ByteArrayInputStream(source)).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val name = entry.name
                val dexIndex = DEX_NAME.matchEntire(name)?.groupValues?.get(1)?.let { if (it.isEmpty()) 1 else it.toInt() }
                if (name.startsWith("res/layout") || name.startsWith("res/drawable")) hasAndroidUi = true
                val asset = name.removePrefix("assets/").takeIf { name.startsWith("assets/") && !entry.isDirectory && it.isNotEmpty() }
                if (name != "manifest.json" && name != "resources.arsc" && asset == null && dexIndex == null) continue
                val bytes = zip.readNBytes(MAX_ENTRY_BYTES + 1)
                require(bytes.size <= MAX_ENTRY_BYTES) { "Archive entry exceeds size limit" }
                expanded += bytes.size
                require(expanded <= MAX_EXPANDED_BYTES) { "Archive expands beyond size limit" }
                if (name == "manifest.json") {
                    val manifest = json.parseToJsonElement(bytes.toString(Charsets.UTF_8)).jsonObject
                    pluginClassName = manifest["pluginClassName"]?.jsonPrimitive?.content
                    manifestName = manifest["name"]?.jsonPrimitive?.content
                    requiresResources = manifest["requiresResources"]?.jsonPrimitive?.booleanOrNull == true
                } else if (name == "resources.arsc") {
                    resourceTable = bytes
                } else if (asset != null) {
                    require(asset.split('/').none { it == ".." || it.isEmpty() } && assets.size < MAX_ASSETS) { "Invalid or too many assets" }
                    assets[asset] = bytes
                } else if (dexIndex != null) {
                    require(dexEntries.put(dexIndex, bytes) == null) { "Duplicate DEX entry" }
                }
            }
        }
        require(!pluginClassName.isNullOrBlank()) { "Missing plugin class in manifest" }
        // Android builds an AssetManager over the artifact and sets plugin.resources before load.
        val resources = if (requiresResources || resourceTable != null || assets.isNotEmpty()) {
            val table = resourceTable?.let { bytes ->
                try { ResourceTable.parse(bytes) } catch (failure: IllegalArgumentException) {
                    throw UnsupportedExtensionException("This extension's Android resources are malformed: ${failure.message}")
                }
            }
            android.content.res.Resources(table, android.content.res.AssetManager(assets))
        } else null
        require(dexEntries.isNotEmpty() && dexEntries.keys.toList() == (1..dexEntries.size).toList()) { "Incomplete DEX set" }

        // Methods too large to translate within a worker's memory become throwing stubs (TranslationGuard).
        val translations = translate(record.artifactHash, dexEntries.values.toList(),
            record.jarHashes.takeIf { reuseTranslation && it.size == dexEntries.size })
        val jars = translations.map { it.bytes }
        val oversized = translations.map { it.oversized }
        val jarHashes = jars.map(ArtifactDigest::sha256)
        // Before any extension code runs: record host types it references that
        // this engine lacks. The receipt already holds that answer for these
        // exact JARs under this runtime profile (every one matched its recorded
        // digest), so a worker start doesn't walk every class again for it.
        val known = record.compatibility?.takeIf {
            it.profile == RuntimeProfile.VERSION && translations.all(Translation::reused)
        }
        val compatibility = known ?: runCatching { CompatibilityAssessment.assess(jars, pluginClassName) }.getOrNull()
        compatibility?.let(CompatibilityAssessment::impossibleReason)?.let { throw UnsupportedExtensionException(it) }
        val loader = VerifiedClassLoader(jars, PluginBridge::class.java.classLoader, record.id)

        val context = resources?.let { android.content.Context(ExtensionStorage.directory(record.id), it) }
            ?: android.content.Context(ExtensionStorage.directory(record.id))
        ProviderRuntimeBootstrap.initialize(context)

        val instance = loader.loadClass(pluginClassName).getDeclaredConstructor().newInstance()
        require(instance is BasePlugin) { "Plugin entry class does not implement BasePlugin" }
        instance.filename = cs3File.absolutePath
        if (instance is com.lagradost.cloudstream3.plugins.Plugin) instance.resources = resources
        val registration = StagedRegistration(record.id)
        instance.registrationTarget = registration
        try {
            if (instance is com.lagradost.cloudstream3.plugins.Plugin) instance.load(context)
            else {
                val withContext = instance.javaClass.methods.firstOrNull {
                    it.name == "load" && it.parameterCount == 1 && it.parameterTypes[0].name == "android.content.Context"
                }
                if (withContext != null) withContext.invoke(instance, context) else instance.load()
            }
            runCatching { com.lagradost.cloudstream3.MainActivity.afterPluginsLoadedEvent(true) }
            registration.seal(LATE_REGISTRATION_MS)
        } catch (failure: Exception) {
            if (needsScreen(failure)) throw UnsupportedExtensionException(OperationFailures.NEEDS_SCREEN_MESSAGE, failure)
            throw failure
        } finally { registration.seal() }
        ProviderOverrides.apply(registration.providers)
        return LoadedPlugin(record.id, record.generation, record.artifactHash, manifestName, instance,
            registration.providers.toList(), registration.extractors.toList(), jarHashes,
            registration.unsupported.toList() + oversized.flatten().take(16).map { it.label + TOO_LARGE } +
                listOfNotNull("Android settings screens".takeIf { hasAndroidUi },
                    // Workers serve WebViews through the app's WebKit; an
                    // engine without that host (in-process development) cannot.
                    "Sources that run JavaScript in an Android WebView".takeIf {
                        WebViewSessions.transport == null &&
                            runCatching { CompatibilityAssessment.constructs(jars, "android/webkit/WebView") }.getOrDefault(false)
                    }), compatibility,
            // Settings the extension keeps in SharedPreferences, read from its code without running it.
            ExtensionPreferenceStore(context, ExtensionStorage.directory(record.id),
                runCatching { PreferenceSchemaScanner.scan(jars) }.getOrDefault(PreferenceSchema())))
    }

    private const val TOO_LARGE = " (too large to translate)"
    /** How long an extension that has registered nothing yet may take, such as one that fetches its list of sites first. */
    private const val LATE_REGISTRATION_MS = 3_000L
    private const val REGISTRATION_PAUSE_MS = 200L

    /** Whether [failure] is the extension taking the context it was given for the app's screen, which is what Android passes. */
    internal fun needsScreen(failure: Throwable): Boolean = generateSequence(failure) { it.cause }.take(8).any { cause ->
        cause is ClassCastException && Regex("""cannot be cast to class (androidx?|com\.lagradost\.cloudstream3)\.[\w.]*Activity\b""").containsMatchIn(cause.message.orEmpty())
    }

    /** Of an extension's [unsupportedFeatures], the methods left out for their size, as `Class.method`. */
    internal fun partsTooLarge(unsupportedFeatures: List<String>): List<String> =
        unsupportedFeatures.filter { it.endsWith(TOO_LARGE) }.map { it.removeSuffix(TOO_LARGE) }

    /** One translated DEX: the JAR, the methods stubbed because they were too
     * large to translate, and whether the JAR was the cached one. */
    internal class Translation(val bytes: ByteArray, val oversized: List<TranslationGuard.Oversized>, val reused: Boolean)

    /** One DEX file, converted: a JAR that fits this host, and the methods in it that were too large. */
    internal class Converted(val jar: ByteArray, val oversized: List<TranslationGuard.Oversized>)

    /** Converts an extension's DEX files. They belong together: what one of
     * them lacks may be in another, and only what none has is filled in. */
    internal fun convert(dexes: Collection<ByteArray>): List<Converted> {
        val parents = TranslationGuard.parents(dexes)
        val oversized = mutableListOf<List<TranslationGuard.Oversized>>()
        val classes = dexes.map { dex ->
            val translated = TranslationGuard.translate(dex, parents)
            oversized += translated.untranslated
            HostAbiAdapter.adapt(translated.jar)
        }
        StandIns.fill(classes)
        return classes.mapIndexed { index, entries -> Converted(reproducibleJar(entries), oversized[index]) }
    }

    /** Returns JAR bytes. Cached files are reused only when every one's digest
     * equals the receipt's; otherwise all are rebuilt from the verified DEX
     * bytes. The scan for methods too large to translate runs only when
     * translating, or once for a cached JAR saved before its result was kept
     * beside it. */
    private fun translate(sourceHash: String, dexes: List<ByteArray>, expectedHashes: List<String>?): List<Translation> {
        val key = ArtifactDigest.sha256("$sourceHash:$TRANSLATION_PROFILE".toByteArray())
        val names = dexes.indices.map { if (it == 0) key else "${key}_${it + 1}" }
        val targets = names.map { File(CloudDirs.pluginCacheDir, "$it.jar").toPath() }
        // Named so the cache's clean-up keeps it with its JAR (ArtifactStore).
        val oversizedFiles = names.map { File(CloudDirs.pluginCacheDir, "${it}_oversized.json").toPath() }
        val lock = translationLocks.computeIfAbsent(key) { Any() }
        synchronized(lock) {
            if (expectedHashes != null && targets.all { Files.isRegularFile(it, NOFOLLOW_LINKS) && Files.size(it) <= MAX_EXPANDED_BYTES }) {
                val cached = targets.map(Files::readAllBytes)
                if (cached.map(ArtifactDigest::sha256) == expectedHashes) return cached.mapIndexed { index, jar ->
                    val oversized = readOversized(oversizedFiles[index])
                        ?: TranslationGuard.scan(dexes[index]).also { writeOversized(oversizedFiles[index], it) }
                    Translation(jar, oversized, reused = true)
                }
                DaemonLog.warn("plugin.jar_rebuilt", mapOf("artifact" to sourceHash))
            }
            AtomicFiles.privateDirectory(targets.first().parent)
            return convert(dexes).mapIndexed { index, converted ->
                require(converted.jar.isNotEmpty()) { "DEX translation produced no output" }
                val temp = Files.createTempFile(targets[index].parent, ".translate-", ".jar")
                try {
                    Files.write(temp, converted.jar)
                    Files.move(temp, targets[index], ATOMIC_MOVE, REPLACE_EXISTING)
                } finally {
                    Files.deleteIfExists(temp)
                }
                writeOversized(oversizedFiles[index], converted.oversized)
                Translation(converted.jar, converted.oversized, reused = false)
            }
        }
    }

    private val oversizedJson = kotlinx.serialization.json.Json { ignoreUnknownKeys = true }

    /** Kept beside a cached JAR; nil when missing or unreadable (the scan then runs again). */
    private fun readOversized(file: java.nio.file.Path): List<TranslationGuard.Oversized>? = runCatching {
        if (!Files.isRegularFile(file, NOFOLLOW_LINKS) || Files.size(file) > MAX_OVERSIZED_RECORD_BYTES) return null
        oversizedJson.decodeFromString(kotlinx.serialization.builtins.ListSerializer(OversizedRecord.serializer()),
            Files.readString(file)).map { it.toOversized() }
    }.getOrNull()

    private fun writeOversized(file: java.nio.file.Path, oversized: List<TranslationGuard.Oversized>) {
        runCatching {
            val text = oversizedJson.encodeToString(kotlinx.serialization.builtins.ListSerializer(OversizedRecord.serializer()),
                oversized.map(OversizedRecord::of))
            AtomicFiles.write(file, text.toByteArray(), durable = false)
        }
    }

    @kotlinx.serialization.Serializable
    private data class OversizedRecord(val owner: String, val name: String, val descriptor: String,
        val statements: Int, val registers: Int, val tryBlocks: Int = 0) {
        fun toOversized() = TranslationGuard.Oversized(owner, name, descriptor, statements, registers, tryBlocks)
        companion object {
            fun of(value: TranslationGuard.Oversized) =
                OversizedRecord(value.owner, value.name, value.descriptor, value.statements, value.registers, value.tryBlocks)
        }
    }

    /** Normalizes container noise (entry order, timestamps) in dex2jar output. The
     * class bytes themselves are not always reproducible (dex2jar is
     * nondeterministic for some methods), so integrity never relies on
     * reproducibility: the source is verified on every load and a cached JAR is
     * reused only when it matches the digest recorded for this receipt. */
    internal fun reproducibleJar(entries: Map<String, ByteArray>): ByteArray {
        require(entries.values.all { it.size <= MAX_EXPANDED_BYTES }) { "Translated class exceeds size limit" }
        val out = java.io.ByteArrayOutputStream()
        java.util.zip.ZipOutputStream(out).use { zip ->
            for ((name, body) in entries.toSortedMap()) {
                zip.putNextEntry(java.util.zip.ZipEntry(name).apply { time = FIXED_ENTRY_TIME })
                zip.write(body)
                zip.closeEntry()
            }
        }
        return out.toByteArray()
    }

    internal class StagedRegistration(val owner: String) : PluginRegistrationTarget, UnsupportedFeatureSink {
        val providers = mutableListOf<MainAPI>()
        val extractors = mutableListOf<ExtractorApi>()
        val unsupported = linkedSetOf<String>()
        private var sealed = false

        /**
         * Takes no more registrations. With none yet, first waits up to [waitMs]
         * for one, and then until no further one follows for a moment.
         */
        @Synchronized fun seal(waitMs: Long = 0) {
            if (providers.isEmpty() && extractors.isEmpty()) {
                val end = System.nanoTime() + waitMs * 1_000_000
                var count = 0
                while (true) {
                    val left = (end - System.nanoTime()) / 1_000_000
                    if (left <= 0) break
                    @Suppress("PLATFORM_CLASS_MAPPED_TO_KOTLIN")
                    (this as Object).wait(if (count == 0) left else minOf(left, REGISTRATION_PAUSE_MS))
                    val now = providers.size + extractors.size
                    if (now > 0 && now == count) break
                    count = now
                }
            }
            sealed = true
        }

        @Suppress("PLATFORM_CLASS_MAPPED_TO_KOTLIN")
        private fun registered() = (this as Object).notifyAll()

        @Synchronized override fun registerMainAPI(element: MainAPI) {
            check(!sealed && providers.size < 128) { "Registration is closed or exceeds provider limit" }
            element.sourcePlugin = owner
            providers.add(element)
            registered()
        }
        @Synchronized override fun registerExtractorAPI(element: ExtractorApi) {
            check(!sealed && extractors.size < 256) { "Registration is closed or exceeds extractor limit" }
            element.sourcePlugin = owner
            extractors.add(element)
            registered()
        }
        @Synchronized override fun unsupported(feature: String) {
            unsupported.add(feature)
        }
    }

    /** Publishes only host registry state; no plugin callback runs here.
     * Restores every registry if legacy mapping code throws.
     * Lock order: `APIHolder.allProviders`, then `extractorApis`, then
     * the library's API-map lock (inside `addPluginMapping`/`removePluginMapping`);
     * the library never takes them the other way round. */
    @OptIn(com.lagradost.cloudstream3.InternalAPI::class)
    internal fun publish(candidate: LoadedPlugin): LoadedPlugin? = ExtensionLifecycle.locked {
        APIHolder.allProviders.withLock {
            extractorApis.withLock {
                val old = loaded[candidate.installationId]
                val providersBefore = APIHolder.allProviders.toList()
                val extractorsBefore = extractorApis.toList()
                val mappingsBefore = APIHolder.apis
                val mapBefore = APIHolder.apiMap
                try {
                    candidate.providers.forEach { APIHolder.allProviders.add(it); APIHolder.addPluginMapping(it) }
                    candidate.extractors.forEach { extractorApis.add(it) }
                    old?.providers?.forEach { APIHolder.allProviders.remove(it); APIHolder.removePluginMapping(it) }
                    old?.extractors?.forEach { extractorApis.remove(it) }
                    loaded[candidate.installationId] = candidate
                    (candidate.providers + candidate.extractors).forEach { owners[it] = candidate }
                    old?.let { previous -> (previous.providers + previous.extractors).forEach { owners.remove(it) } }
                    ProviderExecutor.invalidateCaches(candidate.installationId)
                    old
                } catch (failure: Throwable) {
                    APIHolder.allProviders.clear(); APIHolder.allProviders.addAll(providersBefore)
                    extractorApis.clear(); extractorApis.addAll(extractorsBefore)
                    APIHolder.restorePluginMappings(mappingsBefore, mapBefore)
                    if (old != null) loaded[candidate.installationId] = old else loaded.remove(candidate.installationId)
                    (candidate.providers + candidate.extractors).forEach { owners.remove(it) }
                    old?.let { previous -> (previous.providers + previous.extractors).forEach { owners[it] = previous } }
                    throw failure
                }
            }
        }
    }

    /** Removes a generation from every registry. The caller retires it outside the lock. */
    internal fun detach(installationId: String): LoadedPlugin? = ExtensionLifecycle.locked {
        val descriptor = loaded.remove(installationId) ?: return@locked null
        APIHolder.allProviders.withLock {
            descriptor.providers.forEach { APIHolder.allProviders.remove(it); APIHolder.removePluginMapping(it) }
        }
        extractorApis.withLock { descriptor.extractors.forEach { extractorApis.remove(it) } }
        ProviderExecutor.invalidateCaches(installationId)
        descriptor
    }

    /** Drains in-flight calls (bounded), cancels host-owned jobs, then runs the
     * plugin's unload callback. Never blocks the caller. */
    internal fun retire(descriptor: LoadedPlugin) {
        descriptor.retired = true
        (descriptor.providers + descriptor.extractors).forEach { retiredApis.add(it) }
        VerifierJobs.cancelFor(descriptor.installationId, descriptor.generation)
        val thread = Thread({
            val deadline = System.currentTimeMillis() + RETIRE_DRAIN_MS
            while (descriptor.activeCalls.get() > 0 && System.currentTimeMillis() < deadline) Thread.sleep(50)
            if (descriptor.activeCalls.get() > 0) {
                DaemonLog.warn("plugin.retire_drain_timeout", mapOf("installation" to descriptor.installationId, "calls" to descriptor.activeCalls.get()))
            }
            try { descriptor.plugin.beforeUnload() } catch (failure: Throwable) {
                DaemonLog.warn("plugin.beforeUnload_failed", mapOf("installation" to descriptor.installationId, "error" to failure.javaClass.simpleName))
            }
            // Android callbacks the retired generation queued must not run its code later.
            runCatching { android.os.Looper.removeCallbacksFrom(descriptor.plugin.javaClass.classLoader) }
            (descriptor.providers + descriptor.extractors).forEach { owners.remove(it) }
        }, "retire-${descriptor.installationId.take(8)}")
        thread.isDaemon = true
        thread.start()
    }

    /** Discards a prepared generation that was never published. */
    internal fun discard(descriptor: LoadedPlugin) {
        try { descriptor.plugin.beforeUnload() } catch (_: Throwable) { }
    }

    /** Runs [block] holding a lease on the generation that owns [api], so its
     * retirement waits for the call to finish. */
    inline fun <T> withLease(api: Any?, block: () -> T): T {
        val owner = api?.let { ownerOf(it) }
        if (owner == null && api != null && isRetired(api)) throw IllegalStateException("This extension was just updated or removed; try again.")
        owner?.let { leaseAcquire(it) }
        try { return block() } finally { owner?.let { leaseRelease(it) } }
    }

    fun ownerOf(api: Any): LoadedPlugin? = owners[api]
    fun isRetired(api: Any): Boolean = api in retiredApis
    /** Counted before the retired check: either the drain waits for this call, or the call is refused. */
    fun leaseAcquire(owner: LoadedPlugin) {
        owner.activeCalls.incrementAndGet()
        if (owner.retired) {
            owner.activeCalls.decrementAndGet()
            throw IllegalStateException("This extension was just updated or removed; try again.")
        }
    }
    fun leaseRelease(owner: LoadedPlugin) { owner.activeCalls.decrementAndGet() }

    internal fun loadedInstallation(id: String): LoadedPlugin? = loaded[id]

    fun getAllLoadedDescriptors(): List<LoadedPlugin> = loaded.values.toList()

    /** Stable provider identity: `<installationId>:<name>`; built-ins use their name. */
    fun providerId(api: MainAPI): String = api.sourcePlugin?.let { "$it:${api.name}" } ?: api.name

    /** Whether [text] is written like an ID, which begins with an installation's: then it is never a provider's name. */
    internal fun isProviderId(text: String): Boolean =
        text.substringBefore(':').let { RepositoryService.normalizedHash(it) == it }

    /** Whether [idOrName] means [api]: an ID only by its ID, anything else also by its name. */
    internal fun names(idOrName: String, api: MainAPI): Boolean =
        providerId(api) == idOrName || (!isProviderId(idOrName) && api.name == idOrName)

    /** Resolves an exact provider ID, else a provider name only when unambiguous. */
    fun findProvider(idOrName: String): MainAPI? {
        val needle = idOrName.trim()
        if (needle.isEmpty()) return null
        val all = allProviders()
        return all.firstOrNull { providerId(it) == needle } ?: all.singleOrNull { names(needle, it) }
    }

    fun allProviders(): List<MainAPI> = APIHolder.allProviders.withLock { APIHolder.allProviders.toList() }

    /**
     * Packaging gate (`java -jar daemon.jar --self-test`): translates the
     * embedded Android-compiled multi-DEX extension on *this* runtime and
     * defines its classes, without running extension code. Catches runtimes
     * missing modules the translator needs (e.g. jdk.zipfs).
     */
    fun selfTest(): String {
        // Exercise the actual APIs on the reduced image, not only a full JDK.
        android.os.SystemClock.currentThreadTimeMillis()
        val archive = requireNotNull(PluginBridge::class.java.getResourceAsStream("/self-test/extension.cs3")) { "Missing self-test extension" }.readBytes()
        val dex = sortedMapOf<Int, ByteArray>()
        var pluginClass: String? = null
        ZipInputStream(ByteArrayInputStream(archive)).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val bytes = zip.readBytes()
                if (entry.name == "manifest.json") pluginClass = json.parseToJsonElement(bytes.toString(Charsets.UTF_8)).jsonObject["pluginClassName"]?.jsonPrimitive?.content
                DEX_NAME.matchEntire(entry.name)?.groupValues?.get(1)?.let { dex[if (it.isEmpty()) 1 else it.toInt()] = bytes }
            }
        }
        val work = Files.createTempDirectory("cs-self-test")
        try {
            val jars = convert(dex.values).map { it.jar }
            val loader = VerifiedClassLoader(jars, PluginBridge::class.java.classLoader, "self-test")
            val type = Class.forName(requireNotNull(pluginClass), false, loader)
            require(BasePlugin::class.java.isAssignableFrom(type)) { "Self-test class is not a plugin" }
            // Android facilities backed by optional JDK modules must be real on the shipped runtime: extensions
            // size their concurrency from ActivityManager, and a trimmed runtime without the management modules
            // broke their load. The code falls back without them; the shipped runtime must not need the fallback.
            for (type in listOf("java.lang.management.ManagementFactory", "com.sun.management.OperatingSystemMXBean")) {
                require(runCatching { Class.forName(type) }.isSuccess) { "This runtime lacks $type (java.management / jdk.management)" }
            }
            val memory = android.app.ActivityManager.MemoryInfo().also {
                (android.content.Context().getSystemService(android.content.Context.ACTIVITY_SERVICE) as android.app.ActivityManager).getMemoryInfo(it)
            }
            require(memory.totalMem > 0 && memory.availMem > 0) { "ActivityManager reported no memory" }
            // Dispatchers.Main must resolve to the Android main looper (extensions launch on it during load).
            val onMain = kotlinx.coroutines.runBlocking {
                kotlinx.coroutines.withTimeout(5_000) { kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.Main) { android.os.Looper.myLooper() } }
            }
            require(onMain === android.os.Looper.getMainLooper()) { "Dispatchers.Main is not the Android main looper" }
            val worker = workerSelfTest(work)
            return "ok: translated ${jars.size} DEX file(s) and defined ${type.name}; $worker"
        } finally {
            work.toFile().deleteRecursively()
        }
    }

    /**
     * Runs a real Android-compiled Kotlin extension (`self-test/runtime.cs3`)
     * in a real worker on this runtime — sandboxed when available — through
     * the actual protocol: INIT, search → details → links, then shutdown
     *. Fully offline: the fixture fabricates its results.
     */
    private fun workerSelfTest(work: java.nio.file.Path): String {
        val bytes = requireNotNull(PluginBridge::class.java.getResourceAsStream("/self-test/runtime.cs3")) { "Missing runtime self-test extension" }.readBytes()
        val artifact = work.resolve("runtime.cs3").toFile().apply { writeBytes(bytes) }
        val home = Files.createDirectories(work.resolve("worker-home")).toFile()
        val launcher = com.lagradost.macos.worker.WorkerLauncher()
        val id = ArtifactDigest.sha256("cloudstream-self-test".toByteArray())
        val record = DaemonState.InstalledExtension(id, "https://self-test.invalid/repo.json", "SelfTest",
            ArtifactDigest.sha256(bytes), java.util.UUID.randomUUID().toString(), "0".repeat(64), System.currentTimeMillis(),
            RepositoryService.SitePlugin(internalName = "SelfTest", url = "https://self-test.invalid/SelfTest.cs3", version = 1))
        val exited = java.util.concurrent.CompletableFuture<String>()
        val client = com.lagradost.macos.worker.WorkerClient(id, launcher.command(home, artifact), launcher.workingDirectory(home),
            launcher.environment(home),
            solve = { null }, onExit = { _, expected, reason -> exited.complete(if (expected) "" else reason) })
        try {
            return kotlinx.coroutines.runBlocking {
                var phases = ""
                with(com.lagradost.macos.worker.FrameCodec) {
                    val init = json.decodeFromJsonElement(com.lagradost.macos.worker.InitResult.serializer(), client.call(
                        com.lagradost.macos.worker.Op.INIT, json.encodeToJsonElement(com.lagradost.macos.worker.InitRequest.serializer(),
                            com.lagradost.macos.worker.InitRequest(record, artifact.canonicalPath, false, DaemonState.NetworkSettings(),
                                egress = com.lagradost.macos.worker.WorkerEgressProxy.active.settings)), 60_000))
                    // The packaging log shows where a worker's start spends its time.
                    phases = init.phasesMs.entries.joinToString(" ") { (name, ms) -> "$name=${ms}ms" }
                    // Building the HTTP clients takes well under a second; 8 s meant the sandbox hid
                    // /dev/random and the JDK seeded SecureRandom from thread timing instead.
                    val networkMs = init.phasesMs["network"] ?: 0L
                    require(networkMs < SLOW_CLIENT_SETUP_MS) { "The worker took $networkMs ms to build its HTTP clients ($phases)" }
                    val provider = requireNotNull(init.providers.singleOrNull()?.name) { "Self-test extension registered ${init.providers.size} providers" }
                    require(init.compatibility?.missing.orEmpty().isEmpty()) { "Self-test extension needs missing host APIs: ${init.compatibility?.missing?.map { it.type }}" }
                    val search = json.decodeFromJsonElement(com.lagradost.macos.worker.SearchResponsePayload.serializer(), client.call(
                        com.lagradost.macos.worker.Op.SEARCH, json.encodeToJsonElement(com.lagradost.macos.worker.SearchRequest.serializer(),
                            com.lagradost.macos.worker.SearchRequest(provider, "self-test")), 30_000))
                    val result = requireNotNull(search.results?.firstOrNull()) { "Search failed: ${search.failure?.code ?: search.error}" }
                    val details = json.decodeFromJsonElement(com.lagradost.macos.worker.DetailsResponsePayload.serializer(), client.call(
                        com.lagradost.macos.worker.Op.DETAILS, json.encodeToJsonElement(com.lagradost.macos.worker.DetailsRequest.serializer(),
                            com.lagradost.macos.worker.DetailsRequest(provider, result.url)), 30_000)).details
                    val data = requireNotNull(details?.movieData) { "Details returned no playable data" }
                    val links = json.decodeFromJsonElement(com.lagradost.macos.models.LinksResponseDto.serializer(), client.call(
                        com.lagradost.macos.worker.Op.LINKS, json.encodeToJsonElement(com.lagradost.macos.worker.LinksRequest.serializer(),
                            com.lagradost.macos.worker.LinksRequest(provider, data)), 30_000))
                    require(links.links.any { it.type == "M3U8" && it.url.endsWith("/video.m3u8") }) { "Links failed: ${links.failures.map { it.code }}" }
                }
                client.stop()
                val reason = exited.get(30, java.util.concurrent.TimeUnit.SECONDS)
                require(reason.isEmpty()) { "Worker did not shut down cleanly: $reason" }
                "worker ok: search, details and links through the protocol (sandboxed=${launcher.sandboxed}; start: $phases)"
            }
        } finally { client.kill("self-test finished") }
    }

    /** Far above a normal start (tens of ms) and far below the thread-timing seed (about 8 s). */
    private const val SLOW_CLIENT_SETUP_MS = 3_000L
    private val DEX_NAME = Regex("classes(\\d*)\\.dex")
    private const val MAX_ENTRY_BYTES = 32 * 1024 * 1024
    private const val MAX_ASSETS = 4_096
    private const val MAX_EXPANDED_BYTES = 64L * 1024 * 1024
    /** 2000-01-01T00:00:00Z: any constant within the ZIP DOS date range. */
    private const val FIXED_ENTRY_TIME = 946_684_800_000L
    private const val MAX_OVERSIZED_RECORD_BYTES = 1L shl 20
}

/** Per-installation private storage handed to the plugin's Context. */
object ExtensionStorage {
    fun directory(installationId: String): File {
        require(RepositoryService.normalizedHash(installationId) == installationId) { "Invalid installation identity" }
        val dir = File(CloudDirs.extensionDataDir, installationId)
        AtomicFiles.privateDirectory(dir.toPath())
        return dir
    }

    fun delete(installationId: String) {
        if (RepositoryService.normalizedHash(installationId) != installationId) return
        val dir = File(CloudDirs.extensionDataDir, installationId)
        android.content.FileSharedPreferences.evictUnder(dir)
        // The extension wrote in both folders: a link it left there must not lead the deletion out of them.
        SafeFiles.deleteTree(dir)
        // Worker home: its Context storage, translation cache and temp (ADR-0016).
        SafeFiles.deleteTree(File(CloudDirs.home, "workers/$installationId"))
    }
}
