package com.lagradost.macos

import com.googlecode.d2j.dex.Dex2jar
import com.lagradost.macos.models.ExtensionPreflightDto
import com.lagradost.macos.models.PreflightMissingTypeDto
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.objectweb.asm.ClassReader
import org.objectweb.asm.Opcodes
import org.objectweb.asm.commons.ClassRemapper
import org.objectweb.asm.commons.Remapper
import java.io.ByteArrayInputStream
import java.nio.channels.Channels
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.StandardOpenOption
import java.util.zip.ZipInputStream

/**
 * Static `.cs3` extension preflight against [RuntimeProfile].
 *
 * Security boundary: never creates a ClassLoader, never initializes a class,
 * and never executes any extension code. Enforces the same archive bounds as
 * [PluginBridge.prepare] and cleans up temporary translation output in `finally`.
 */
internal object ExtensionPreflight {
    private const val MAX_ENTRY_BYTES = 32 * 1024 * 1024
    private const val MAX_ASSETS = 4_096
    private const val MAX_EXPANDED_BYTES = 64L * 1024 * 1024
    private const val MAX_CLASSES = 20_000
    private const val MAX_GRAPHICS_REFS = 64
    private const val MAX_OVERSIZED_LIST = 16
    private val DEX_NAME = Regex("classes(\\d*)\\.dex")
    private val json = Json { ignoreUnknownKeys = true }

    internal data class ManifestInfo(
        val name: String? = null,
        val internalName: String? = null,
        val pluginClassName: String? = null,
        val version: Int? = null,
        val apiVersion: Int? = null,
        val language: String? = null,
        val tvTypes: List<String> = emptyList(),
        val requiresResources: Boolean = false,
    )

    fun inspectFile(rawPath: String): ExtensionPreflightDto {
        val path = Path.of(rawPath)
        require(path.isAbsolute && path.fileName?.toString()?.endsWith(".cs3") == true) {
            "Choose an absolute path to a .cs3 extension file."
        }
        require(Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) {
            "The file does not exist or is not a regular file."
        }
        // Read through a no-follow channel so a file swapped for a symbolic link
        // after the check above is refused, and never read past the limit.
        val bytes = Files.newByteChannel(path, setOf(StandardOpenOption.READ, LinkOption.NOFOLLOW_LINKS)).use { channel ->
            require(channel.size() <= RepositoryTransport.MAX_ARTIFACT_BYTES) { "The file is larger than 32 MiB." }
            Channels.newInputStream(channel).readNBytes(RepositoryTransport.MAX_ARTIFACT_BYTES + 1)
        }
        require(bytes.size <= RepositoryTransport.MAX_ARTIFACT_BYTES) { "The file is larger than 32 MiB." }
        return inspectBytes(bytes)
    }

    fun inspectBytes(source: ByteArray): ExtensionPreflightDto {
        require(source.size <= RepositoryTransport.MAX_ARTIFACT_BYTES) {
            "The archive is larger than 32 MiB."
        }
        val sha256 = ArtifactDigest.sha256(source)
        var manifest = ManifestInfo()
        val dexEntries = sortedMapOf<Int, ByteArray>()
        var hasResourceTable = false
        var hasAndroidUi = false
        var assetCount = 0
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
                require(bytes.size <= MAX_ENTRY_BYTES) { "Archive entry exceeds size limit." }
                expanded += bytes.size
                require(expanded <= MAX_EXPANDED_BYTES) { "Archive expands beyond size limit." }
                when {
                    name == "manifest.json" -> {
                        val obj = json.parseToJsonElement(bytes.toString(Charsets.UTF_8)).jsonObject
                        manifest = ManifestInfo(
                            name = obj["name"]?.jsonPrimitive?.content,
                            internalName = obj["internalName"]?.jsonPrimitive?.content,
                            pluginClassName = obj["pluginClassName"]?.jsonPrimitive?.content,
                            version = obj["version"]?.jsonPrimitive?.intOrNull,
                            apiVersion = obj["apiVersion"]?.jsonPrimitive?.intOrNull,
                            language = obj["language"]?.jsonPrimitive?.content,
                            tvTypes = obj["tvTypes"]?.jsonArray?.mapNotNull { it.jsonPrimitive.content } ?: emptyList(),
                            requiresResources = obj["requiresResources"]?.jsonPrimitive?.booleanOrNull == true,
                        )
                    }
                    name == "resources.arsc" -> hasResourceTable = true
                    asset != null -> {
                        require(asset.split('/').none { it == ".." || it.isEmpty() } && assetCount < MAX_ASSETS) {
                            "Invalid or too many assets."
                        }
                        assetCount += 1
                    }
                    dexIndex != null -> {
                        require(dexEntries.put(dexIndex, bytes) == null) { "Duplicate DEX entry." }
                    }
                }
            }
        }

        require(!manifest.pluginClassName.isNullOrBlank()) { "Missing plugin class in manifest." }
        require(dexEntries.isNotEmpty() && dexEntries.keys.toList() == (1..dexEntries.size).toList()) {
            "Incomplete DEX set."
        }

        val oversized = mutableListOf<TranslationGuard.Oversized>()
        val jars = mutableListOf<ByteArray>()
        for (dex in dexEntries.values) {
            val guarded = TranslationGuard.scan(dex)
            oversized.addAll(guarded)
            val temp = Files.createTempFile("cs-preflight-", ".jar")
            try {
                Dex2jar.from(TranslationGuard.guard(dex, guarded))
                    .reUseReg(true)
                    .topoLogicalSort()
                    .optimizeSynchronized()
                    .skipDebug()
                    .to(temp)
                val translated = Files.readAllBytes(temp)
                require(translated.isNotEmpty()) { "DEX translation produced no output." }
                jars.add(HostAbiAdapter.adaptJar(translated))
            } finally {
                Files.deleteIfExists(temp)
            }
        }

        return inspectTranslated(
            jars = jars,
            manifest = manifest,
            sha256 = sha256,
            fileSizeBytes = source.size.toLong(),
            dexCount = dexEntries.size,
            assetCount = assetCount,
            hasResourceTable = hasResourceTable,
            hasAndroidUi = hasAndroidUi,
            oversized = oversized,
        )
    }

    internal fun inspectTranslated(
        jars: List<ByteArray>,
        manifest: ManifestInfo,
        sha256: String,
        fileSizeBytes: Long,
        dexCount: Int,
        assetCount: Int = 0,
        hasResourceTable: Boolean = false,
        hasAndroidUi: Boolean = false,
        oversized: List<TranslationGuard.Oversized> = emptyList(),
        hostHas: (String) -> Boolean = CompatibilityAssessment::hostProvides,
        hostMember: (owner: String, name: String, descriptor: String, field: Boolean) -> Boolean = CompatibilityAssessment::hostMemberExists,
    ): ExtensionPreflightDto {
        val report = CompatibilityAssessment.assess(jars, manifest.pluginClassName, hostHas, hostMember)
        val impossibleReason = CompatibilityAssessment.impossibleReason(report)
        val usesWebView = runCatching {
            CompatibilityAssessment.constructs(jars, "android/webkit/WebView")
        }.getOrDefault(false)
        val graphicsRefs = scanAndroidGraphicsRefs(jars)

        val missingDtos = report.missing.map { item ->
            PreflightMissingTypeDto(
                type = item.type,
                role = item.role,
                isMember = item.type.contains('.'),
                referencedBy = item.referencedBy,
            )
        }
        val missingHostClassCount = missingDtos.count { !it.isMember }
        val missingHostMemberCount = missingDtos.count { it.isMember }
        val missingStartupCount = missingDtos.count { it.role == "startup" }
        val missingProviderCount = missingDtos.count { it.role == "provider" }
        val missingOtherCount = missingDtos.count { it.role == "other" }

        val warnings = buildList {
            if (impossibleReason != null) add(impossibleReason)
            if (missingStartupCount > 0) add("References $missingStartupCount missing host API(s) from startup code.")
            if (missingProviderCount > 0) add("References $missingProviderCount missing host API(s) from provider code.")
            if (manifest.requiresResources && !hasResourceTable) {
                add("Manifest sets requiresResources=true, but resources.arsc is missing.")
            }
            if (graphicsRefs.isNotEmpty()) {
                add("References ${graphicsRefs.size} android.graphics.* type(s); UI drawing APIs may fail at runtime.")
            }
            if (hasAndroidUi) add("Contains Android layout/drawable resources (settings screens are inert on macOS).")
            if (usesWebView) add("Constructs android.webkit.WebView (requires the app's WebKit bridge in worker mode).")
            if (oversized.isNotEmpty()) add("Contains ${oversized.size} oversized method(s) that will be replaced with throwing stubs.")
        }

        val verdict = when {
            impossibleReason != null -> "incompatible"
            missingStartupCount > 0 || missingProviderCount > 0 || oversized.isNotEmpty() ||
                (manifest.requiresResources && !hasResourceTable) -> "risky"
            missingOtherCount > 0 || graphicsRefs.isNotEmpty() || hasAndroidUi || usesWebView -> "compatible_with_notes"
            else -> "compatible"
        }

        return ExtensionPreflightDto(
            runtimeProfile = RuntimeProfile.VERSION,
            sha256 = sha256,
            fileSizeBytes = fileSizeBytes,
            name = manifest.name,
            internalName = manifest.internalName,
            pluginClassName = manifest.pluginClassName,
            version = manifest.version,
            apiVersion = manifest.apiVersion,
            language = manifest.language,
            tvTypes = manifest.tvTypes,
            dexCount = dexCount,
            assetCount = assetCount,
            requiresResources = manifest.requiresResources,
            hasResourceTable = hasResourceTable,
            hasAndroidUi = hasAndroidUi,
            usesWebView = usesWebView,
            androidGraphicsRefs = graphicsRefs,
            missingHostClassCount = missingHostClassCount,
            missingHostMemberCount = missingHostMemberCount,
            missingStartupCount = missingStartupCount,
            missingProviderCount = missingProviderCount,
            missingOtherCount = missingOtherCount,
            missing = missingDtos,
            truncated = report.truncated,
            oversizedMethodCount = oversized.size,
            oversizedMethods = oversized.take(MAX_OVERSIZED_LIST).map { it.label },
            impossibleReason = impossibleReason,
            verdict = verdict,
            warnings = warnings,
        )
    }

    private fun scanAndroidGraphicsRefs(jars: List<ByteArray>): List<String> {
        val found = sortedSetOf<String>()
        var scanned = 0
        for (jar in jars) {
            ZipInputStream(ByteArrayInputStream(jar)).use { zip ->
                while (true) {
                    val entry = zip.nextEntry ?: break
                    if (!entry.name.endsWith(".class")) continue
                    require(++scanned <= MAX_CLASSES) { "Extension has too many classes to assess." }
                    val reader = ClassReader(zip.readBytes())
                    val recorder = object : Remapper(Opcodes.ASM9) {
                        override fun map(internalName: String): String {
                            if (internalName.startsWith("android/graphics/") && found.size < MAX_GRAPHICS_REFS) {
                                found.add(internalName)
                            }
                            return internalName
                        }
                    }
                    val bodyWalker = object : org.objectweb.asm.ClassVisitor(Opcodes.ASM9) {
                        override fun visitField(access: Int, name: String?, descriptor: String?, signature: String?, value: Any?) =
                            object : org.objectweb.asm.FieldVisitor(Opcodes.ASM9) {}
                        override fun visitMethod(access: Int, name: String?, descriptor: String?, signature: String?, exceptions: Array<out String>?) =
                            object : org.objectweb.asm.MethodVisitor(Opcodes.ASM9) {}
                    }
                    reader.accept(ClassRemapper(bodyWalker, recorder), ClassReader.SKIP_FRAMES)
                }
            }
        }
        return found.toList()
    }
}
