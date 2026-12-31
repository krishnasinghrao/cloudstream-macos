package com.lagradost.macos

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

internal interface PreparedExtension {
    val providerNames: List<String>
    val extractorCount: Int
    val jarHashes: List<String>
    val unsupportedFeatures: List<String>
    val providerDescriptors: List<com.lagradost.macos.worker.ProviderDescriptor>
    /** Static host-compatibility evidence, when assessed. */
    val compatibility: CapabilityReport? get() = null
    /** Extractors the extension registered. */
    val extractorDescriptors: List<com.lagradost.macos.worker.ExtractorDescriptor> get() = emptyList()
    /** The same start, published with [extra] providers it did not register and that may only be out of reach. */
    fun withProviders(extra: List<com.lagradost.macos.worker.ProviderDescriptor>): PreparedExtension = this
}

/** Stands for an extension that was verified and stored but not started (safe mode): its next start teaches the receipt. */
private object NotPrepared : PreparedExtension {
    override val providerNames = emptyList<String>()
    override val extractorCount = 0
    override val jarHashes = emptyList<String>()
    override val unsupportedFeatures = emptyList<String>()
    override val providerDescriptors = emptyList<com.lagradost.macos.worker.ProviderDescriptor>()
}

internal interface ExtensionRuntime {
    /** Loads plugin code without publishing any registration. */
    fun prepare(record: DaemonState.InstalledExtension, artifact: File, reuseTranslation: Boolean): PreparedExtension
    /** Publishes atomically; on failure the old generation must remain published.
     * Returns a handle that retires the replaced generation. */
    fun publish(record: DaemonState.InstalledExtension, prepared: PreparedExtension): AutoCloseable?
    fun discard(prepared: PreparedExtension)
    fun remove(id: String): AutoCloseable?
    /** True when exactly this record's generation is published. */
    fun isCurrent(record: DaemonState.InstalledExtension): Boolean
}

internal object BridgeExtensionRuntime : ExtensionRuntime {
    private class Prepared(val descriptor: PluginBridge.LoadedPlugin) : PreparedExtension {
        override val providerNames = descriptor.providers.map { it.name }
        override val extractorCount = descriptor.extractorCount
        override val jarHashes = descriptor.jarHashes
        override val unsupportedFeatures = descriptor.unsupportedFeatures
        override val providerDescriptors = descriptor.providers.map { with(com.lagradost.macos.worker.WorkerDescriptors) { it.descriptor() } }
        override val compatibility = descriptor.compatibility
        override val extractorDescriptors = descriptor.extractors.map { com.lagradost.macos.worker.WorkerDescriptors.extractor(it) }
    }
    override fun prepare(record: DaemonState.InstalledExtension, artifact: File, reuseTranslation: Boolean): PreparedExtension =
        Prepared(PluginBridge.prepare(record, artifact, reuseTranslation))
    override fun publish(record: DaemonState.InstalledExtension, prepared: PreparedExtension): AutoCloseable? =
        PluginBridge.publish((prepared as Prepared).descriptor)?.let { AutoCloseable { PluginBridge.retire(it) } }
    override fun discard(prepared: PreparedExtension) { PluginBridge.discard((prepared as Prepared).descriptor) }
    override fun remove(id: String): AutoCloseable? = PluginBridge.detach(id)?.let { AutoCloseable { PluginBridge.retire(it) } }
    override fun isCurrent(record: DaemonState.InstalledExtension): Boolean =
        PluginBridge.loadedInstallation(record.id)?.generation == record.generation
}

/**
 * The only authority for installing, updating, enabling and removing
 * extension code. Every operation on one installation is serialized (callers
 * wait; nothing is silently cancelled). Durable commit precedes publication and
 * the previous generation serves until both succeed.
 */
internal class InstallationManager(
    private val runtime: ExtensionRuntime,
    private val fetcher: RepositoryFetcher,
    private val proofs: InstallationProofStore = InstallationProofStore(),
    /** Whether a call or the player still needs the extension's running worker. */
    private val inUse: (id: String) -> Boolean = { com.lagradost.macos.worker.WorkerPool.isInUse(it) },
    /** How often relearning looks whether the extension is still in use. */
    private val inUseRecheckMs: Long = 5_000,
    /** Monotonic, so that a Mac that slept doesn't count the time (tests replace it). */
    private val clock: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    private val locks = ConcurrentHashMap<String, Mutex>()
    private val background = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + Dispatchers.IO)

    /** Runtime hosting extension code (the worker runtime answers `/extract` for extension extractors). */
    val runtimeForExtract: ExtensionRuntime get() = runtime
    private val errors = ConcurrentHashMap<String, String>()
    /** The last update of each installation that did not start, of any kind; those worth a restart are saved as well. */
    private val failedUpdates = ConcurrentHashMap<String, DaemonState.FailedUpdate>()

    private val restoring = MutableStateFlow(RestoreState())
    val restoreState: RestoreState get() = restoring.value

    /** Returns once the extensions are restored, or can't be, or [timeoutMs] have passed. */
    suspend fun awaitRestored(timeoutMs: Long) {
        withTimeoutOrNull(timeoutMs) { restoring.first { it.phase != "idle" && it.phase != "restoring" } }
    }

    data class RestoreState(val phase: String = "idle", val restored: Int = 0, val failed: Int = 0, val quarantined: Int = 0)

    private fun read() = DaemonState.snapshot()
    private fun write(transform: (DaemonState.PersistedState) -> DaemonState.PersistedState) = DaemonState.update(transform)

    private suspend fun <T> withOperation(id: String, block: suspend () -> T): T =
        locks.computeIfAbsent(id) { Mutex() }.withLock { block() }

    fun lastError(id: String): String? = errors[id]
    fun isRunning(record: DaemonState.InstalledExtension) = runtime.isCurrent(record)

    /** [record] started: no error, unless it brought nothing that could be searched or played. */
    private fun noteStarted(record: DaemonState.InstalledExtension) {
        if (record.providerNames.isEmpty() && record.extractorCount == 0) errors[record.id] = NO_SOURCE_MESSAGE
        else errors.remove(record.id)
    }

    private data class CatalogEntry(
        val repo: DaemonState.PersistedRepository,
        val tier: DaemonState.TrustTier,
        val plugin: RepositoryService.SitePlugin,
        val anchor: DaemonState.RepositoryTrustAnchor?,
    )

    private fun catalogEntry(state: DaemonState.PersistedState, repoUrl: String, internalName: String, requireFresh: Boolean): CatalogEntry {
        val repo = state.repos.singleOrNull { it.url == repoUrl }
            ?: throw ExtensionException(ExtensionException.Code.UNKNOWN_REPOSITORY, "This repository is not added.")
        DaemonRuntime.policy.requireRepository(repoUrl, userInitiated = false)
        val anchor = state.repositoryTrust[repoUrl]
        val catalog = try { CatalogTrust.restoreCatalog(repo, anchor, requireFresh) } catch (failure: SecurityException) {
            throw ExtensionException(ExtensionException.Code.STALE_CATALOG, "Sync this repository to obtain a current catalog.", failure)
        }
        DaemonRuntime.policy.requireTier(catalog.tier, repoUrl)
        if (DaemonRuntime.policy.needsConsent(catalog.tier, repoUrl) && repo.consent == null) {
            throw ExtensionException(ExtensionException.Code.CONSENT_REQUIRED, "Allow installs from this repository first.")
        }
        val plugin = catalog.plugins.singleOrNull { it.internalName == internalName }
            ?: throw ExtensionException(ExtensionException.Code.UNKNOWN_EXTENSION, "This repository does not list that extension.")
        return CatalogEntry(repo, catalog.tier, plugin, anchor)
    }

    // ------------------------------------------------------------------ install / update / rollback

    suspend fun install(repoUrl: String, internalName: String, requestedUrl: String = "", requestedHash: String? = null,
        allowDowngrade: Boolean = false, actor: String = "user"): DaemonState.InstalledExtension {
        val id = InstallationProofStore.installationId(repoUrl, internalName)
        return withOperation(id) { installLocked(id, repoUrl, internalName, requestedUrl, requestedHash, allowDowngrade, actor) }
    }

    suspend fun update(id: String, actor: String = "user"): DaemonState.InstalledExtension {
        val record = read().installations[id] ?: throw ExtensionException(ExtensionException.Code.UNKNOWN_EXTENSION, "Extension is not installed.")
        return install(record.repositoryUrl, record.internalName, actor = actor)
    }

    private suspend fun installLocked(id: String, repoUrl: String, internalName: String, requestedUrl: String,
        requestedHash: String?, allowDowngrade: Boolean, actor: String): DaemonState.InstalledExtension {
        requireHealthy()
        val initial = read()
        val entry = catalogEntry(initial, repoUrl, internalName, requireFresh = true)
        val plugin = entry.plugin
        if (!RepositoryService.isInstallable(plugin.status)) {
            throw ExtensionException(ExtensionException.Code.UNAVAILABLE, "The publisher has disabled this extension.")
        }
        if (plugin.url.isEmpty()) throw ExtensionException(ExtensionException.Code.UNAVAILABLE, RepositoryService.INSECURE_DOWNLOAD_REASON)
        if (requestedUrl.isNotBlank() && requestedUrl != plugin.url ||
            requestedHash != null && RepositoryService.normalizedHash(requestedHash) != RepositoryService.normalizedHash(plugin.fileHash)) {
            throw ExtensionException(ExtensionException.Code.STALE_CATALOG, "The catalog changed; refresh and try again.")
        }
        val declaredHash = RepositoryService.normalizedHash(plugin.fileHash)
        if (!plugin.fileHash.isNullOrBlank() && declaredHash == null) throw ExtensionException(ExtensionException.Code.UNTRUSTED, "The publisher provided an invalid SHA-256 digest.")
        val mode = if (declaredHash == null && entry.tier == DaemonState.TrustTier.COMMUNITY)
            DaemonState.ArtifactVerification.LOCAL_OBSERVATION else DaemonState.ArtifactVerification.legacy(entry.tier)
        DaemonRuntime.policy.requireVerification(mode)
        val old = initial.installations[id]
        if (old != null && !allowDowngrade && plugin.version >= 0 && old.metadata.version >= 0 && plugin.version < old.metadata.version) {
            throw ExtensionException(ExtensionException.Code.DOWNGRADE, "The catalog offers an older version than the one installed.")
        }
        if (old != null && declaredHash != null && old.artifactHash == declaredHash && old.tier == entry.tier && old.metadata == plugin &&
            runCatching { proofs.verify(old, entry.anchor) }.isSuccess) {
            // Same version already committed: make sure it runs instead of returning a dead receipt.
            if (old.enabled && old.revokedReason == null && !runtime.isCurrent(old)) restoreOffCaller(id, clearQuarantine = true)
            return read().installations[id] ?: old
        }
        val downloaded = try {
            // Bounded across all installs: many at once make a repository host drop or stall requests.
            downloadPermits.withPermit { RepositoryService.fetchArtifact(plugin, fetcher, mode == DaemonState.ArtifactVerification.LOCAL_OBSERVATION) }
        } catch (failure: SecurityException) {
            throw ExtensionException(ExtensionException.Code.UNTRUSTED, failure.message ?: "Artifact verification failed", failure)
        }
        currentCoroutineContext().ensureActive()
        val hash = downloaded.hash
        val artifact = downloaded.file
        // Without a publisher digest the catalog cannot say whether the
        // bytes changed, so an update or recheck downloads and compares. The
        // same bytes under the same entry keep the committed generation.
        if (old != null && mode == DaemonState.ArtifactVerification.LOCAL_OBSERVATION && old.artifactHash == hash &&
            old.metadata == plugin && old.tier == entry.tier && old.verificationMode == mode &&
            runCatching { proofs.verify(old, entry.anchor) }.isSuccess) {
            AuditLog.record("extension.recheck", mapOf("installation" to id, "sha256" to hash, "changed" to false), actor)
            if (old.enabled && old.revokedReason == null && !runtime.isCurrent(old)) restoreOffCaller(id, clearQuarantine = true)
            return read().installations[id] ?: old
        }
        val observation = if (mode == DaemonState.ArtifactVerification.LOCAL_OBSERVATION)
            InstallationProofStore.ArtifactObservation(internalName, plugin.url, downloaded.effectiveUrl, hash, System.currentTimeMillis()) else null
        val proofHash = proofs.put(entry.repo, entry.anchor, observation)
        val candidate = DaemonState.InstalledExtension(id, repoUrl, internalName, hash, UUID.randomUUID().toString(),
            proofHash, System.currentTimeMillis(), plugin, enabled = old?.enabled ?: true, tier = entry.tier,
            verificationMode = mode, publisherHash = declaredHash, proofFormatVersion = 2,
            previous = if (old != null && old.artifactHash != hash) old.asPrevious() else old?.previous)
        proofs.verify(candidate, entry.anchor)
        val prepared = try { prepareUnlessSafeMode(candidate, artifact, reuseTranslation = false) } catch (failure: ExtensionException) {
            if (old != null) rememberFailedUpdate(old, plugin, failure)
            throw failure
        }
        val complete = candidate.learnedFrom(prepared)
        commitAndPublish(id, old, complete, prepared) { latest ->
            latest.repos.singleOrNull { it.url == repoUrl } == entry.repo && latest.repositoryTrust[repoUrl] == entry.anchor
        }
        AuditLog.record(if (old == null) "extension.install" else "extension.update", mapOf("installation" to id,
            "repository" to repoUrl, "extension" to internalName, "version" to plugin.version, "sha256" to hash,
            "tier" to entry.tier, "previous" to old?.artifactHash), actor)
        forgetProviderChanges(id)
        collectGarbage()
        return complete
    }

    /**
     * Why the update offered for [record] could not start, as long as it is
     * still that one: a new file from the publisher, or an engine that
     * provides more, gets a fresh try.
     */
    fun updateError(record: DaemonState.InstalledExtension, entry: RepositoryService.SitePlugin): String? =
        listOfNotNull(failedUpdates[record.id], record.failedUpdate).firstOrNull { !it.declined && it.isAbout(entry) }?.message

    /**
     * The new version did not start, so [old] stays. Kept for the Extensions
     * screen, because an automatic update has no one to tell. When the
     * extension doesn't fit this engine it is saved too, and automatic
     * updates leave that file alone.
     */
    private fun rememberFailedUpdate(old: DaemonState.InstalledExtension, entry: RepositoryService.SitePlugin, failure: ExtensionException) {
        val incompatible = failure.code == ExtensionException.Code.UNSUPPORTED || generateSequence<Throwable>(failure) { it.cause }.take(8)
            .any { (it as? com.lagradost.macos.worker.WorkerFailure)?.failure?.code in OperationFailures.INCOMPATIBLE }
        val failed = DaemonState.FailedUpdate(entry.version, RepositoryService.normalizedHash(entry.fileHash),
            failure.message.orEmpty().take(500), incompatible)
        failedUpdates[old.id] = failed
        if (!incompatible || old.failedUpdate == failed) return
        runCatching {
            write { state ->
                if (state.installations[old.id] != old) state
                else state.copy(installations = state.installations + (old.id to old.copy(failedUpdate = failed)))
            }
        }.onFailure { DaemonLog.warn("installation.failed_update_not_saved", mapOf("installation" to old.id, "error" to it.javaClass.simpleName)) }
    }

    /**
     * Developer mode: imports a local `.cs3`. A new import is never
     * enabled automatically; re-importing an existing one replaces its version
     * and keeps its enabled state. Blocked by policy and by allow-lists.
     */
    suspend fun installDeveloper(bytes: ByteArray, fileName: String, actor: String = "user"): DaemonState.InstalledExtension {
        requireHealthy()
        if (!read().extensionSettings.developerMode) {
            throw ExtensionException(ExtensionException.Code.POLICY_DENIED, "Turn on developer mode to install extensions from files.")
        }
        DaemonRuntime.policy.requireRepository(DaemonState.DEVELOPER_SOURCE, userInitiated = false)
        DaemonRuntime.policy.requireTier(DaemonState.TrustTier.DEVELOPER)
        require(bytes.isNotEmpty() && bytes.size <= RepositoryTransport.MAX_ARTIFACT_BYTES) { "The file is empty or larger than 32 MiB." }
        val internalName = fileName.substringAfterLast('/').removeSuffix(".cs3")
        require(internalName.matches(Regex("[A-Za-z0-9._-]{1,128}")) && !internalName.startsWith(".")) {
            "Use a file name made of letters, digits, dots, dashes or underscores."
        }
        val id = InstallationProofStore.installationId(DaemonState.DEVELOPER_SOURCE, internalName)
        return withOperation(id) {
            val old = read().installations[id]
            val hash = ArtifactDigest.sha256(bytes)
            val artifact = ArtifactStore.source(hash)
            AtomicFiles.write(artifact.toPath(), bytes)
            val metadata = RepositoryService.SitePlugin(url = "", status = 1, version = -1, name = internalName,
                internalName = internalName, repositoryUrl = DaemonState.DEVELOPER_SOURCE, fileSize = bytes.size.toLong(), fileHash = hash)
            val candidate = DaemonState.InstalledExtension(id, DaemonState.DEVELOPER_SOURCE, internalName, hash, UUID.randomUUID().toString(),
                proofs.putDeveloper(hash), System.currentTimeMillis(), metadata, enabled = old?.enabled ?: false,
                tier = DaemonState.TrustTier.DEVELOPER, verificationMode = DaemonState.ArtifactVerification.DEVELOPER_IMPORT,
                publisherHash = hash, proofFormatVersion = 2, previous = if (old != null && old.artifactHash != hash) old.asPrevious() else old?.previous)
            proofs.verify(candidate, null)
            val prepared = prepareUnlessSafeMode(candidate, artifact, reuseTranslation = false)
            val complete = candidate.learnedFrom(prepared)
            commitAndPublish(id, old, complete, prepared) { true }
            AuditLog.record("extension.developer_install", mapOf("installation" to id, "extension" to internalName,
                "sha256" to hash, "previous" to old?.artifactHash), actor)
            forgetProviderChanges(id)
            collectGarbage()
            complete
        }
    }

    suspend fun rollback(id: String, actor: String = "user"): DaemonState.InstalledExtension = withOperation(id) {
        requireHealthy()
        val old = read().installations[id] ?: throw ExtensionException(ExtensionException.Code.UNKNOWN_EXTENSION, "Extension is not installed.")
        val previous = old.previous ?: throw ExtensionException(ExtensionException.Code.NO_PREVIOUS_VERSION, "No earlier version is available.")
        DaemonRuntime.policy.requireRepository(old.repositoryUrl, userInitiated = false)
        DaemonRuntime.policy.requireTier(previous.tier, old.repositoryUrl)
        // The publisher withdrew the extension, not one version of it. After a
        // changed key the earlier version may still be trusted: its proof decides below.
        if (old.revokedReason == REVOKED_BY_PUBLISHER) {
            throw ExtensionException(ExtensionException.Code.UNAVAILABLE, REVOKED_BY_PUBLISHER)
        }
        val candidate = old.copy(artifactHash = previous.artifactHash, generation = UUID.randomUUID().toString(),
            proofHash = previous.proofHash, installedAt = System.currentTimeMillis(), metadata = previous.metadata,
            providerNames = previous.providerNames, extractorCount = previous.extractorCount, tier = previous.tier,
            jarHashes = previous.jarHashes, providerDescriptors = previous.providerDescriptors,
            extractorDescriptors = previous.extractorDescriptors,
            verificationMode = previous.verificationMode, publisherHash = previous.publisherHash, proofFormatVersion = previous.proofFormatVersion,
            previous = old.asPrevious(), revokedReason = null, quarantinedReason = null,
            failedUpdate = DaemonState.FailedUpdate(old.metadata.version, RepositoryService.normalizedHash(old.metadata.fileHash), message = "", declined = true))
        val anchor = read().repositoryTrust[old.repositoryUrl]
        try { proofs.verify(candidate, anchor) } catch (failure: Exception) {
            throw ExtensionException(ExtensionException.Code.UNTRUSTED, "The earlier version is no longer trusted.", failure)
        }
        val prepared = prepareUnlessSafeMode(candidate, ArtifactStore.source(candidate.artifactHash), reuseTranslation = true)
        val complete = candidate.learnedFrom(prepared)
        commitAndPublish(id, old, complete, prepared) { latest -> latest.repositoryTrust[old.repositoryUrl] == anchor }
        AuditLog.record("extension.rollback", mapOf("installation" to id, "sha256" to complete.artifactHash, "from" to old.artifactHash), actor)
        forgetProviderChanges(id)
        complete
    }

    /** In safe mode no extension code runs, so a version is stored as verified and first started afterwards. */
    private suspend fun prepareUnlessSafeMode(candidate: DaemonState.InstalledExtension, artifact: File, reuseTranslation: Boolean): PreparedExtension =
        if (DaemonRuntime.safeMode) NotPrepared else prepareOffCaller(candidate, artifact, reuseTranslation)

    /** The receipt with what starting the extension taught; as it was when it was not started. */
    private fun DaemonState.InstalledExtension.learnedFrom(prepared: PreparedExtension) = if (prepared === NotPrepared) this else
        copy(providerNames = prepared.providerNames, extractorCount = prepared.extractorCount, jarHashes = prepared.jarHashes,
            providerDescriptors = prepared.providerDescriptors, compatibility = prepared.compatibility ?: compatibility,
            extractorDescriptors = prepared.extractorDescriptors)

    /**
     * [prepareOrThrow] on [loading]: starting an extension blocks its thread
     * for seconds, and the caller may be one of the server's few.
     */
    private suspend fun prepareOffCaller(candidate: DaemonState.InstalledExtension, artifact: File, reuseTranslation: Boolean): PreparedExtension {
        var prepared: PreparedExtension? = null
        try {
            return withContext(loading) { prepareOrThrow(candidate, artifact, reuseTranslation).also { prepared = it } }
        } catch (failure: CancellationException) {
            // The caller left while the extension started: nobody else would stop its worker.
            prepared?.let { runCatching { runtime.discard(it) } }
            throw failure
        }
    }

    private fun prepareOrThrow(candidate: DaemonState.InstalledExtension, artifact: File, reuseTranslation: Boolean): PreparedExtension =
        try { runtime.prepare(candidate, artifact, reuseTranslation) } catch (failure: Throwable) {
            if (failure is TimeoutCancellationException) {
                throw ExtensionException(ExtensionException.Code.LOAD_FAILED, "The extension took too long to start.", failure)
            }
            if (failure is CancellationException) throw failure
            if (failure is VirtualMachineError && failure !is StackOverflowError) throw failure
            val mapped = ExtensionException.from(failure)
            throw if (mapped.code == ExtensionException.Code.UNSUPPORTED) mapped else
                ExtensionException(ExtensionException.Code.LOAD_FAILED, "The extension failed to start: ${failure.message ?: failure.javaClass.simpleName}", failure)
        }

    /** Durable commit, then publication; the prior generation serves until both succeed. */
    private suspend fun commitAndPublish(id: String, old: DaemonState.InstalledExtension?, complete: DaemonState.InstalledExtension,
        prepared: PreparedExtension, stillValid: (DaemonState.PersistedState) -> Boolean) {
        var published = false
        var retired: AutoCloseable? = null
        try {
            currentCoroutineContext().ensureActive()
            ExtensionLifecycle.locked {
                requireHealthy()
                val latest = read()
                if (latest.installations[id] != old || !stillValid(latest)) {
                    throw ExtensionException(ExtensionException.Code.CONFLICT, "The repository or extension changed during the operation; try again.")
                }
                write { it.copy(installations = it.installations + (id to complete)) }
                try {
                    retired = if (complete.enabled && complete.revokedReason == null && prepared !== NotPrepared && !DaemonRuntime.safeMode) {
                        runtime.publish(complete, prepared).also { published = true }
                    } else runtime.remove(id)
                } catch (failure: Throwable) {
                    // The state store itself enters recovery if this rollback cannot commit.
                    write { state -> state.copy(installations = if (old == null) state.installations - id else state.installations + (id to old)) }
                    throw ExtensionException.from(failure)
                }
            }
            if (prepared !== NotPrepared) noteStarted(complete)
            else errors.remove(id)
            failedUpdates.remove(id)
        } finally {
            if (!published && prepared !== NotPrepared) runCatching { runtime.discard(prepared) }
            retired?.let { runCatching { it.close() } }
        }
    }

    // ------------------------------------------------------------------ enable / disable / retry / uninstall

    suspend fun setEnabled(id: String, enabled: Boolean, actor: String = "user"): Boolean = withOperation(id) {
        requireHealthy()
        val old = read().installations[id] ?: throw ExtensionException(ExtensionException.Code.UNKNOWN_EXTENSION, "Extension is not installed.")
        if (old.enabled == enabled && (!enabled || runtime.isCurrent(old))) return@withOperation true
        if (old.enabled != enabled) {
            write { it.copy(installations = it.installations + (id to old.copy(enabled = enabled))) }
            AuditLog.record(if (enabled) "extension.enable" else "extension.disable", mapOf("installation" to id), actor)
        }
        if (!enabled) {
            ExtensionLifecycle.locked { runtime.remove(id) }?.let { runCatching { it.close() } }
            errors.remove(id)
            true
        } else restoreOffCaller(id, clearQuarantine = false)
    }

    /** Explicit user retry: clears quarantine and loads the committed generation. */
    suspend fun retry(id: String, actor: String = "user"): Boolean = withOperation(id) {
        requireHealthy()
        if (read().installations[id] == null) throw ExtensionException(ExtensionException.Code.UNKNOWN_EXTENSION, "Extension is not installed.")
        AuditLog.record("extension.retry", mapOf("installation" to id), actor)
        restoreOffCaller(id, clearQuarantine = true)
    }

    suspend fun uninstall(id: String, removeData: Boolean = true, actor: String = "user"): Boolean = withOperation(id) {
        requireHealthy()
        var removed: DaemonState.InstalledExtension? = null
        val retired = ExtensionLifecycle.locked {
            val record = read().installations[id] ?: return@locked null
            removed = record
            write { it.copy(installations = it.installations - id) }
            runtime.remove(id)
        }
        retired?.let { runCatching { it.close() } }
        val record = removed ?: return@withOperation false
        errors.remove(id)
        forgetProviderChanges(id)
        if (removeData) ExtensionStorage.delete(id)
        AuditLog.record("extension.uninstall", mapOf("installation" to id, "repository" to record.repositoryUrl,
            "extension" to record.internalName, "sha256" to record.artifactHash), actor)
        collectGarbage()
        true
    }

    suspend fun removeRepository(url: String, removeInstallations: Boolean, actor: String = "user"): Boolean {
        requireHealthy()
        val state = read()
        if (state.repos.none { it.url == url }) return false
        // Remove the repository first: an install racing with removal then fails
        // its commit check, so no extension from this repository survives the
        // uninstall pass below.
        // Repositories found through it stay, and are refreshed on their own from now on.
        ExtensionLifecycle.locked { write { it.copy(repos = it.repos.filter { repo -> repo.url != url }
            .map { repo -> if (repo.discoveredVia == url) repo.copy(discoveredVia = null) else repo }) } }
        if (removeInstallations) {
            read().installations.values.filter { it.repositoryUrl == url }.map { it.id }.sorted().forEach { uninstall(it, actor = actor) }
        }
        AuditLog.record("repository.remove", mapOf("repository" to url, "removedExtensions" to removeInstallations), actor)
        return true
    }

    // ------------------------------------------------------------------ restore / startup

    suspend fun restore(id: String): Boolean = withOperation(id) { restoreOffCaller(id, clearQuarantine = false) }

    /**
     * [restoreBlocking] on [loading], for the reason [prepareOffCaller] gives.
     * Not cancellable: the change that calls for this load is already
     * committed, so a caller that leaves must not leave it half done.
     */
    private suspend fun restoreOffCaller(id: String, clearQuarantine: Boolean): Boolean =
        withContext(loading + NonCancellable) { restoreBlocking(id, clearQuarantine) }

    /**
     * Loads a committed generation. Blocking (plugin code runs); callers hold
     * the operation lock. [prepareTimeoutMs] limits only the extension's own
     * start: a thread interrupted while it saves what was learned would leave
     * the state store in doubt, and the engine without any extension.
     */
    private fun restoreBlocking(id: String, clearQuarantine: Boolean, prepareTimeoutMs: Long? = null): Boolean {
        var record = read().installations[id] ?: return false
        if (clearQuarantine && record.quarantinedReason != null) {
            val cleared = record.copy(quarantinedReason = null)
            write { it.copy(installations = it.installations + (id to cleared)) }
            record = cleared
        }
        if (!record.enabled) return false
        if (DaemonRuntime.safeMode) { errors[id] = "Safe mode is on; extensions are not loaded."; return false }
        record.revokedReason?.let { errors[id] = it; return false }
        record.quarantinedReason?.let { errors[id] = it; return false }
        if (runtime.isCurrent(record)) { noteStarted(record); return true }
        var marked = false
        return try {
            DaemonRuntime.policy.requireRepository(record.repositoryUrl, userInitiated = false)
            DaemonRuntime.policy.requireTier(record.tier, record.repositoryUrl)
            val anchor = read().repositoryTrust[record.repositoryUrl]
            proofs.verify(record, anchor)
            LoadingMarkers.begin(record); marked = true
            val artifact = ArtifactStore.source(record.artifactHash)
            val prepared = if (prepareTimeoutMs == null) runtime.prepare(record, artifact, reuseTranslation = true)
                else prepareWithin(prepareTimeoutMs, record, artifact)
            var published = false
            try {
                val retired = ExtensionLifecycle.locked {
                    val latest = read()
                    check(latest.installations[id] == record) { "Installation changed while loading" }
                    proofs.verify(record, latest.repositoryTrust[record.repositoryUrl])
                    val r = runtime.publish(record, prepared)
                    published = true
                    if (prepared.jarHashes != record.jarHashes || prepared.providerNames != record.providerNames ||
                        prepared.extractorCount != record.extractorCount || prepared.providerDescriptors != record.providerDescriptors ||
                        prepared.extractorDescriptors != record.extractorDescriptors ||
                        (prepared.compatibility != null && prepared.compatibility != record.compatibility)) {
                        write { it.copy(installations = it.installations + (id to record.copy(jarHashes = prepared.jarHashes,
                            providerNames = prepared.providerNames, extractorCount = prepared.extractorCount,
                            providerDescriptors = prepared.providerDescriptors,
                            compatibility = prepared.compatibility ?: record.compatibility,
                            extractorDescriptors = prepared.extractorDescriptors))) }
                    }
                    r
                }
                retired?.let { runCatching { it.close() } }
            } finally {
                if (!published) runCatching { runtime.discard(prepared) }
            }
            noteStarted(record.learnedFrom(prepared))
            true
        } catch (failure: Throwable) {
            if (failure is VirtualMachineError && failure !is StackOverflowError) throw failure
            val message = when (failure) {
                is InterruptedException, is kotlinx.coroutines.CancellationException -> "The extension took too long to start."
                is PluginBridge.UnsupportedExtensionException, is PolicyException -> failure.message.orEmpty()
                is SecurityException -> "Trust for this extension could not be verified: ${failure.message}"
                else -> "The extension failed to start: ${failure.message ?: failure.javaClass.simpleName}"
            }
            errors[id] = message
            DaemonLog.warn("installation.restore_failed", mapOf("installation" to id, "error" to failure.javaClass.simpleName))
            false
        } finally {
            if (marked) runCatching { LoadingMarkers.end(record) }
        }
    }

    /** [ExtensionRuntime.prepare], interrupted after [timeoutMs]. */
    private fun prepareWithin(timeoutMs: Long, record: DaemonState.InstalledExtension, artifact: File): PreparedExtension {
        var prepared: PreparedExtension? = null
        try {
            return runBlocking {
                withTimeout(timeoutMs) { runInterruptible { runtime.prepare(record, artifact, reuseTranslation = true).also { prepared = it } } }
            }
        } catch (late: TimeoutCancellationException) {
            // It finished just as its time ran out: nobody else would stop its worker.
            prepared?.let { runCatching { runtime.discard(it) } }
            throw late
        }
    }

    /** Startup: quarantine generations that crashed the engine while loading,
     * then restore enabled receipts in the background with bounded parallelism. */
    suspend fun restoreAll(parallelism: Int = 4, perExtensionTimeoutMs: Long = 20_000): RestoreState {
        if (DaemonState.recoveryError != null) return RestoreState("recovery").also { restoring.value = it }
        restoring.value = RestoreState("restoring")
        var quarantined = 0
        LoadingMarkers.leftovers().forEach { (id, generation) ->
            val record = read().installations[id]
            if (record != null && record.generation == generation && record.quarantinedReason == null) {
                write { it.copy(installations = it.installations + (id to record.copy(
                    quarantinedReason = "The engine stopped while this extension was loading. Retry to load it again."))) }
                AuditLog.record("extension.quarantine", mapOf("installation" to id, "generation" to generation), "system")
                quarantined++
            }
        }
        LoadingMarkers.clearAll()
        if (DaemonRuntime.safeMode) return RestoreState("safe_mode", quarantined = quarantined).also { restoring.value = it }
        val targets = read().installations.values.filter { it.enabled && it.revokedReason == null && it.quarantinedReason == null }
        val gate = Semaphore(parallelism.coerceAtLeast(1))
        val results = coroutineScope {
            targets.map { record ->
                async(Dispatchers.IO) {
                    gate.withPermit {
                        withOperation(record.id) {
                            withContext(Dispatchers.IO + NonCancellable) {
                                restoreBlocking(record.id, clearQuarantine = false, prepareTimeoutMs = perExtensionTimeoutMs)
                            }
                        }
                    }
                }
            }.awaitAll()
        }
        return RestoreState("ready", results.count { it }, results.count { !it }, quarantined).also { restoring.value = it }
    }

    // ------------------------------------------------------------------ reconciliation after sync

    /** Applies a freshly synced catalog to installations from that repository:
     * publisher revocation (status 0) and its reversal, catalog omission, and
     * re-issuing evidence when the same artifact is re-published (including
     * after an explicit key rotation). */
    suspend fun reconcile(repoUrl: String, actor: String = "system") {
        val state = read()
        val repo = state.repos.singleOrNull { it.url == repoUrl } ?: return
        val anchor = state.repositoryTrust[repoUrl]
        val catalog = runCatching { CatalogTrust.restoreCatalog(repo, anchor, requireFresh = false) }.getOrNull() ?: return
        for (id in state.installations.values.filter { it.repositoryUrl == repoUrl }.map { it.id }) {
            withOperation(id) {
                val current = read().installations[id] ?: return@withOperation
                val entry = catalog.plugins.firstOrNull { it.internalName == current.internalName }
                var next = current.copy(missingFromCatalog = entry == null)
                val proofValid = runCatching { proofs.verify(current, anchor) }.isSuccess
                val sameArtifact = entry != null && RepositoryService.normalizedHash(entry.fileHash) == current.artifactHash &&
                    catalog.tier == current.tier
                if (entry != null && sameArtifact && (!proofValid || entry != current.metadata) &&
                    (catalog.tier == DaemonState.TrustTier.VERIFIED || repo.consent != null)) {
                    // The entry declares this artifact's digest now, also for bytes first
                    // accepted without one, so the receipt rests on that digest. It is
                    // replaced only by one that verifies.
                    runCatching {
                        val repaired = next.copy(proofHash = proofs.put(repo, anchor), metadata = entry, proofFormatVersion = 2,
                            verificationMode = DaemonState.ArtifactVerification.legacy(catalog.tier), publisherHash = current.artifactHash)
                        proofs.verify(repaired, anchor)
                        next = repaired
                    }
                }
                val trusted = sameArtifact || proofValid
                val reason = when {
                    entry != null && entry.status == 0 -> REVOKED_BY_PUBLISHER
                    !trusted -> REVOKED_KEY_CHANGED
                    else -> null
                }
                val managedReason = current.revokedReason in setOf(REVOKED_BY_PUBLISHER, REVOKED_KEY_CHANGED, null)
                if (managedReason) next = next.copy(revokedReason = reason)
                if (next.revokedReason != null && runtime.isCurrent(next)) {
                    // Enforce even when the revocation was recorded earlier (e.g. before a restart).
                    ExtensionLifecycle.locked { runtime.remove(id) }?.let { runCatching { it.close() } }
                }
                if (next == current) return@withOperation
                write { it.copy(installations = it.installations + (id to next)) }
                if (next.revokedReason != null && current.revokedReason == null) {
                    ExtensionLifecycle.locked { runtime.remove(id) }?.let { runCatching { it.close() } }
                    errors[id] = next.revokedReason
                    AuditLog.record("extension.revoke", mapOf("installation" to id, "reason" to next.revokedReason), actor)
                } else if (next.revokedReason == null && current.revokedReason != null) {
                    AuditLog.record("extension.unrevoke", mapOf("installation" to id), actor)
                    restoreOffCaller(id, clearQuarantine = false)
                } else if ((next.proofHash != current.proofHash || next.verificationMode != current.verificationMode) &&
                    next.enabled && next.revokedReason == null && !runtime.isCurrent(next)) {
                    restoreOffCaller(id, clearQuarantine = false)
                }
            }
        }
    }

    /** Update candidates for installations from [repoUrl] (or all repositories). */
    fun availableUpdates(repoUrl: String? = null): List<DaemonState.InstalledExtension> {
        val state = read()
        val catalogs = RepositoryService.CatalogCache(state)
        return state.installations.values.filter { repoUrl == null || it.repositoryUrl == repoUrl }.filter { record ->
            val entry = catalogs.entry(record.repositoryUrl, record.internalName) ?: return@filter false
            UpdatePolicy.evaluate(record, entry) == UpdatePolicy.State.UPDATE
        }
    }

    /** [deferred]: not updated now because the extension is in use; tried again later. */
    data class UpdateResult(val installationId: String, val name: String, val error: String?, val deferred: Boolean = false)

    /**
     * Applies available updates. Automatic runs are conservative for hashless
     * entries: only a higher catalog version is applied; an
     * always-update (-1) or republished entry stays offered to the user. So
     * does one this engine can't run, which is not downloaded again and again,
     * and one the user went back from.
     *
     * @param defer an update this answers true for waits: the background refresh holds back extensions in use. */
    suspend fun updateAll(repoUrl: String? = null, actor: String = "user",
        defer: (DaemonState.InstalledExtension) -> Boolean = { false }): List<UpdateResult> =
        availableUpdates(repoUrl).filter { record -> actor != AUTO_UPDATE_ACTOR || automaticallyUpdatable(record) }.map { record ->
            if (defer(record)) return@map UpdateResult(record.id, record.metadata.name, null, deferred = true)
            try { update(record.id, actor); UpdateResult(record.id, record.metadata.name, null) } catch (failure: Exception) {
                // One update that failed or timed out never stops the next; only this caller leaving does.
                currentCoroutineContext().ensureActive()
                UpdateResult(record.id, record.metadata.name, ExtensionException.from(failure).message)
            }
        }

    private fun automaticallyUpdatable(record: DaemonState.InstalledExtension): Boolean {
        val entry = RepositoryService.CatalogCache(read()).entry(record.repositoryUrl, record.internalName) ?: return false
        if (record.failedUpdate?.let { (it.incompatible || it.declined) && it.isAbout(entry) } == true) return false
        if (RepositoryService.normalizedHash(entry.fileHash) != null) return true
        return entry.version >= 0 && record.metadata.version >= 0 && entry.version > record.metadata.version
    }

    // ------------------------------------------------------------------ migration & storage

    /** Pre-receipt versions executed any cached artifact. Record those
     * artifacts once, then adopt each one that exactly one saved catalog lists
     * (consent is recorded as a migration for the repository it came from). */
    suspend fun migrateLegacyArtifacts() {
        if (DaemonState.recoveryError != null) return
        val initial = read()
        if (LEGACY_MIGRATION !in initial.completedMigrations) {
            val owned = initial.installations.values.flatMap { listOfNotNull(it.artifactHash, it.previous?.artifactHash) }.toSet()
            val pending = ArtifactStore.storedSources().filterKeys { it !in owned }.map { (hash, size) -> DaemonState.LegacyArtifact(hash, size) }
            write { it.copy(completedMigrations = it.completedMigrations + LEGACY_MIGRATION, unmatchedLegacyArtifacts = pending) }
        }
        for (artifact in read().unmatchedLegacyArtifacts) {
            val state = read()
            val matches = state.repos.flatMap { repo ->
                val catalog = runCatching { CatalogTrust.restoreCatalog(repo, state.repositoryTrust[repo.url], requireFresh = true) }.getOrNull()
                    ?: return@flatMap emptyList()
                if (!runCatching { DaemonRuntime.policy.requireRepository(repo.url, false); DaemonRuntime.policy.requireTier(catalog.tier, repo.url) }.isSuccess) {
                    return@flatMap emptyList()
                }
                catalog.plugins.filter { RepositoryService.normalizedHash(it.fileHash) == artifact.artifactHash && RepositoryService.isInstallable(it.status) }
                    .map { Triple(repo, catalog.tier, it) }
            }
            val (repo, tier, plugin) = matches.singleOrNull() ?: continue
            val id = InstallationProofStore.installationId(repo.url, plugin.internalName)
            withOperation(id) {
                val latest = read()
                if (latest.installations.containsKey(id)) {
                    write { s -> s.copy(unmatchedLegacyArtifacts = s.unmatchedLegacyArtifacts - artifact) }
                    return@withOperation
                }
                val source = ArtifactStore.source(artifact.artifactHash)
                if (!source.isFile || ArtifactDigest.sha256(source) != artifact.artifactHash) {
                    write { s -> s.copy(unmatchedLegacyArtifacts = s.unmatchedLegacyArtifacts - artifact) }
                    return@withOperation
                }
                val consented = if (tier == DaemonState.TrustTier.COMMUNITY && repo.consent == null)
                    repo.copy(consent = DaemonState.RepositoryConsent(System.currentTimeMillis(), "migration")) else repo
                val proofHash = runCatching { proofs.put(consented, latest.repositoryTrust[repo.url]) }.getOrNull() ?: return@withOperation
                val record = DaemonState.InstalledExtension(id, repo.url, plugin.internalName, artifact.artifactHash,
                    UUID.randomUUID().toString(), proofHash, System.currentTimeMillis(), plugin, tier = tier)
                write { s -> s.copy(
                    repos = s.repos.map { if (it.url == repo.url) it.copy(consent = it.consent ?: consented.consent) else it },
                    installations = s.installations + (id to record),
                    unmatchedLegacyArtifacts = s.unmatchedLegacyArtifacts - artifact) }
                AuditLog.record("extension.migrate", mapOf("installation" to id, "repository" to repo.url, "sha256" to artifact.artifactHash), "system")
                restoreOffCaller(id, clearQuarantine = false)
            }
        }
    }

    /** User chose not to restore the remaining legacy artifacts. */
    fun dismissLegacyArtifacts() {
        write { it.copy(unmatchedLegacyArtifacts = emptyList()) }
        collectGarbage()
    }

    /** A worker produced new translation digests for the current generation; record them for cache reuse.
     * Asynchronous: the restore that started the worker may still hold this installation's lock. */
    fun recordTranslation(id: String, generation: String, jarHashes: List<String>) {
        if (jarHashes.any { RepositoryService.normalizedHash(it) != it }) return
        background.launch {
            withOperation(id) {
                val record = read().installations[id]?.takeIf { it.generation == generation && it.jarHashes != jarHashes } ?: return@withOperation
                write { it.copy(installations = it.installations + (id to record.copy(jarHashes = jarHashes))) }
            }
        }
    }

    /** A worker start reassessed host compatibility (e.g. after a runtime profile upgrade): keep the receipt current. */
    fun recordAssessment(id: String, generation: String, report: CapabilityReport) {
        background.launch {
            withOperation(id) {
                val record = read().installations[id]?.takeIf { it.generation == generation && it.compatibility != report } ?: return@withOperation
                write { it.copy(installations = it.installations + (id to record.copy(compatibility = report))) }
            }
        }
    }

    /** Installations being learned again. */
    private val relearning = ConcurrentHashMap.newKeySet<String>()
    /** By installation: providers its starts no longer register, with when that was first noticed. Only the one relearning writes it. */
    private val missingProviders = ConcurrentHashMap<String, Map<String, Long>>()
    /** By installation: when its settings were last edited. */
    private val settingsEdits = ConcurrentHashMap<String, Long>()

    /** The user edited the extension's own settings: sources that go away in the next minutes were turned off. */
    fun settingsEdited(id: String) { settingsEdits[id] = clock() }

    /** Another version, or none: what was noticed about the last one's providers says nothing about it. */
    private fun forgetProviderChanges(id: String) {
        missingProviders.remove(id)
        settingsEdits.remove(id)
    }

    /**
     * The worker of the current generation [registered] other providers than
     * its receipt lists (a changed setting, a remote list), or the listed ones
     * again after that. New ones are learned at once: the same artifact is
     * started without expectations and published as a new generation; the old
     * one serves until then, and on any failure. A missing one may only be out
     * of reach (a start without network), so it stays until it is missing
     * again [MISSING_CONFIRMED_MS] later, or leaves at once after an edit of
     * the extension's settings. Asynchronous: the start that noticed may still
     * hold this installation's lock.
     */
    fun relearnProviders(id: String, generation: String, registered: Set<String>): Job =
        background.launch {
            // One at a time: a further report about the same generation adds nothing.
            if (!relearning.add(id)) return@launch
            try { relearn(id, generation, registered) } finally { relearning -= id }
        }

    /** The receipt relearning may replace: still the reported generation, and one that runs. */
    private fun relearnable(id: String, generation: String): DaemonState.InstalledExtension? = read().installations[id]?.takeIf {
        it.generation == generation && it.enabled && it.revokedReason == null && it.quarantinedReason == null && !DaemonRuntime.safeMode
    }

    private suspend fun relearn(id: String, generation: String, registered: Set<String>) {
        val listed = relearnable(id, generation) ?: return
        if (providersToKeep(listed, registered) == null) return
        // The replaced worker is stopped after a short drain, so not while a
        // call or the player needs it. Waited for without the lock, which an
        // uninstall may want, and before a second worker takes a slot.
        while (inUse(id)) {
            delay(inUseRecheckMs)
            if (relearnable(id, generation) == null) return
        }
        withOperation(id) {
            val old = relearnable(id, generation)?.takeIf(runtime::isCurrent) ?: return@withOperation
            try {
                val candidate = old.copy(generation = UUID.randomUUID().toString(), providerDescriptors = emptyList(),
                    extractorDescriptors = emptyList(), providerNames = emptyList(), extractorCount = 0)
                val started = prepareOffCaller(candidate, ArtifactStore.source(old.artifactHash), reuseTranslation = true)
                // This start may have registered others than the reported one.
                val kept = providersToKeep(old, started.providerNames.toSet())
                if (kept == null) {
                    runCatching { runtime.discard(started) }
                    return@withOperation
                }
                val prepared = if (kept.isEmpty()) started else started.withProviders(old.providerDescriptors.filter { it.name in kept })
                val complete = candidate.learnedFrom(prepared)
                commitAndPublish(id, old, complete, prepared) { true }
                AuditLog.record("extension.providers_relearned", mapOf("installation" to id, "sha256" to complete.artifactHash,
                    "providers" to complete.providerNames.size, "before" to old.providerNames.size), "system")
            } catch (failure: Throwable) {
                if (failure is VirtualMachineError && failure !is StackOverflowError) throw failure
                currentCoroutineContext().ensureActive()
                DaemonLog.warn("installation.relearn_failed", mapOf("installation" to id, "error" to failure.javaClass.simpleName))
            }
        }
    }

    /**
     * The providers [listed] knows that a start which [registered] these is
     * missing but that stay for now, or null when nothing is to be published.
     * Nothing is either when none registers (every source turned off, a remote
     * list out of reach): without a provider, no call would ever start the
     * extension again to find that its sources are back.
     */
    private fun providersToKeep(listed: DaemonState.InstalledExtension, registered: Set<String>): Set<String>? {
        val id = listed.id
        val known = listed.providerNames.toSet()
        if (registered.isEmpty() && known.isNotEmpty()) {
            DaemonLog.warn("installation.relearn_empty", mapOf("installation" to id, "before" to known.size))
            return null
        }
        val now = clock()
        val edited = settingsEdits[id]?.let { now - it < SETTINGS_EDIT_MS } == true
        val noticed = missingProviders[id].orEmpty()
        val missing = (known - registered).associateWith { name ->
            if (edited) now - MISSING_CONFIRMED_MS else noticed[name] ?: now
        }
        if (missing.isEmpty()) missingProviders.remove(id) else missingProviders[id] = missing
        val kept = missing.filterValues { now - it < MISSING_CONFIRMED_MS }.keys
        if (kept.size == missing.size && known.containsAll(registered)) {
            if (kept.isNotEmpty()) DaemonLog.info("installation.providers_missing", mapOf("installation" to id, "missing" to kept.size))
            return null
        }
        return kept
    }

    /** Developer mode changed: stop running developer extensions, or load the enabled ones again. */
    suspend fun applyDeveloperMode() {
        val on = read().extensionSettings.developerMode
        for (record in read().installations.values.filter { it.tier == DaemonState.TrustTier.DEVELOPER }) {
            withOperation(record.id) {
                if (on) {
                    if (record.enabled) restoreOffCaller(record.id, clearQuarantine = false)
                } else {
                    ExtensionLifecycle.locked { runtime.remove(record.id) }?.let { runCatching { it.close() } }
                    errors[record.id] = "Developer mode is off; local extensions do not load."
                }
            }
        }
    }

    /** Crash budget exceeded (worker runtime): stop loading this generation until the user retries. */
    suspend fun quarantineSync(id: String, generation: String, reason: String) = withOperation(id) {
        val record = read().installations[id] ?: return@withOperation
        // An update may have replaced it while this waited for the lock.
        if (record.generation != generation || record.quarantinedReason != null) return@withOperation
        write { it.copy(installations = it.installations + (id to record.copy(quarantinedReason = reason))) }
        ExtensionLifecycle.locked { runtime.remove(id) }?.let { runCatching { it.close() } }
        errors[id] = reason
        AuditLog.record("extension.quarantine", mapOf("installation" to id, "generation" to record.generation, "reason" to "crash budget"), "system")
    }

    fun quarantine(id: String, generation: String, reason: String) {
        background.launch { quarantineSync(id, generation, reason) }
    }

    fun collectGarbage() {
        if (DaemonState.recoveryError != null) return
        // Worker homes of extensions that are no longer installed. Not yet
        // installed is not the same: an install in flight (or a worker it
        // started) already uses its home before the receipt is written, and
        // deleting it then fails that install with a missing file.
        val installed = read().installations.keys
        val inFlight = locks.filterValues { it.isLocked }.keys
        val running = com.lagradost.macos.worker.WorkerPool.activeInstallationIds()
        val now = System.currentTimeMillis()
        File(CloudDirs.home, "workers").listFiles()?.filter { home ->
            home.name !in installed && home.name !in inFlight && home.name !in running
        }?.forEach { home ->
            // Extensions write in their homes: links there are removed, never followed.
            if (SafeFiles.isRealDirectory(home)) {
                if (now - home.lastModified() > WORKER_HOME_GRACE_MS) SafeFiles.deleteTree(home)
            } else if (RepositoryService.normalizedHash(home.name) == home.name) {
                runCatching { SafeFiles.dropUnlessRealDirectory(home) }
            }
        }
        com.lagradost.macos.worker.WorkerPool.forgetRaisedHeaps(installed)
        try {
            val collected = ArtifactStore.collect(read(), proofs)
            if (collected != ArtifactStore.Collected(0, 0, 0)) DaemonLog.info("artifacts.collected", mapOf(
                "sources" to collected.sources, "translations" to collected.translations, "proofs" to collected.proofs))
        } catch (failure: Exception) {
            DaemonLog.warn("artifacts.collect_failed", mapOf("error" to failure.javaClass.simpleName))
        }
    }

    private fun requireHealthy() {
        DaemonState.recoveryError?.let { throw ExtensionException(ExtensionException.Code.RECOVERY_REQUIRED, it) }
    }

    private fun DaemonState.InstalledExtension.asPrevious() = DaemonState.PreviousGeneration(artifactHash, generation,
        proofHash, metadata, tier, jarHashes, providerNames, extractorCount, providerDescriptors, verificationMode, publisherHash, proofFormatVersion,
        extractorDescriptors)

    companion object {
        const val REVOKED_BY_PUBLISHER = "The publisher disabled this extension."
        const val REVOKED_KEY_CHANGED = "The repository's signing key changed and this version is no longer listed. Update or uninstall it."
        const val NO_SOURCE_MESSAGE = "This extension registered no source, so there is nothing it can find or play. It may need a setting first."
        const val LEGACY_MIGRATION = "cache-to-receipts-v1"
        /** Actor of updates the engine applies on its own. */
        const val AUTO_UPDATE_ACTOR = "auto-update"
        /** Artifact downloads running at once, across every installation manager in the process. */
        const val MAX_CONCURRENT_DOWNLOADS = 4
        internal val downloadPermits = Semaphore(MAX_CONCURRENT_DOWNLOADS)
        /**
         * Extension starts block a thread each while the worker they wait for
         * runs on [Dispatchers.IO]. A view of its own: it takes threads beyond
         * the IO dispatcher's, so many installs at once can't starve those workers.
         */
        private val loading = Dispatchers.IO.limitedParallelism(MAX_CONCURRENT_LOADS)
        private const val MAX_CONCURRENT_LOADS = 8
        /** An orphaned worker home younger than this is kept: it may belong to a worker still starting. */
        const val WORKER_HOME_GRACE_MS = 5 * 60_000L
        /** A provider missing this long after it was first missed is taken as gone. */
        const val MISSING_CONFIRMED_MS = 5 * 60_000L
        /** For this long after an edit of its settings, an extension's missing providers were turned off by it. */
        const val SETTINGS_EDIT_MS = 10 * 60_000L
    }
}

/** Android-compatible update semantics (version, -1 = always update) plus digest changes. */
object UpdatePolicy {
    enum class State { NONE, UPDATE, OLDER_IN_CATALOG }

    fun evaluate(installed: DaemonState.InstalledExtension, entry: RepositoryService.SitePlugin): State {
        val hash = RepositoryService.normalizedHash(entry.fileHash)
        // Absent digest: Android-compatible, version-based. Present but malformed: never
        // installable (Android verifies any fileHash it is given), so never offer it.
        if (hash == null && !entry.fileHash.isNullOrBlank()) return State.NONE
        if (hash != null && hash == installed.artifactHash) return State.NONE
        if (hash == null && entry == installed.metadata && entry.version != -1) return State.NONE
        if (!RepositoryService.isInstallable(entry.status)) return State.NONE
        val available = entry.version
        val current = installed.metadata.version
        return when {
            available == -1 || current == -1 -> State.UPDATE
            available > current -> State.UPDATE
            available == current -> State.UPDATE // same version republished with different bytes
            else -> State.OLDER_IN_CATALOG
        }
    }
}
