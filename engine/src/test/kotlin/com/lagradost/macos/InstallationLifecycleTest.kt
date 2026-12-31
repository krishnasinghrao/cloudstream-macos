package com.lagradost.macos

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.test.*

/** Lifecycle invariants with a runtime double; the real loader is covered by PluginBridgeTest. */
class InstallationLifecycleTest {
    private val repo = SignedCatalogFixture("https://lifecycle.invalid/repo.json")
    private val v1 = "extension version one".toByteArray()
    private val v2 = "extension version two".toByteArray()
    private lateinit var runtime: FakeRuntime

    @BeforeTest fun before() { ExtensionTestSupport.resetHome(); runtime = FakeRuntime() }
    @AfterTest fun after() = ExtensionTestSupport.resetHome()

    private fun server(vararg artifacts: ByteArray) = RepositoryFetcher { url, _ ->
        val bytes = artifacts.firstOrNull { RepositoryService.resolveUrl(repo.url, "Ext.cs3") == url && true }
        requireNotNull(bytes) { "unexpected $url" }
        RepositoryDocument(currentArtifact ?: bytes, url)
    }
    @Volatile private var currentArtifact: ByteArray? = null

    private suspend fun publish(bytes: ByteArray, revision: Long, version: Int = 1, status: Int = 1) {
        currentArtifact = bytes
        repo.publish(mapOf("Ext" to bytes), revision, version, status)
    }

    private fun manager() = ExtensionTestSupport.use(InstallationManager(runtime, server(v1), inUse = { inUse }, inUseRecheckMs = 10, clock = { now }))
    /** What the manager is told of the extension's worker and of the time. */
    @Volatile private var inUse = false
    @Volatile private var now = 1_000_000L
    private val id = InstallationProofStore.installationId(repo.url, "Ext")

    @Test fun `install commits a receipt with provenance then publishes`() = runBlocking<Unit> {
        publish(v1, 1)
        val record = manager().install(repo.url, "Ext")
        assertEquals(id, record.id)
        assertEquals(DaemonState.TrustTier.VERIFIED, record.tier)
        assertEquals(ArtifactDigest.sha256(v1), record.artifactHash)
        assertEquals(record.generation, runtime.generation(id))
        assertEquals(listOf("FakeProvider"), record.providerNames)
        assertTrue(ExtensionTestSupport.sourceFile(record.artifactHash).isFile)
        assertTrue(AuditLog.recent().any { "extension.install" in it })
    }

    @Test fun `update keeps previous generation for rollback and failed publish keeps the old one serving`() = runBlocking<Unit> {
        publish(v1, 1, version = 1)
        val manager = manager()
        val first = manager.install(repo.url, "Ext")
        publish(v2, 2, version = 2)
        assertTrue(RepositoryService.getRepoPlugins(repo.url).single().isUpdateAvailable)
        assertEquals(listOf(id), manager.availableUpdates().map { it.id })

        runtime.failPublish = true
        assertFails { manager.update(id) }
        assertEquals(first, DaemonState.snapshot().installations[id], "state rolled back")
        assertEquals(first.generation, runtime.generation(id), "old generation still serving")

        runtime.failPublish = false
        val second = manager.update(id)
        assertEquals(ArtifactDigest.sha256(v2), second.artifactHash)
        assertEquals(first.artifactHash, second.previous?.artifactHash)
        assertFalse(RepositoryService.getRepoPlugins(repo.url).single().isUpdateAvailable)

        val rolledBack = manager.rollback(id)
        assertEquals(first.artifactHash, rolledBack.artifactHash)
        assertEquals(second.artifactHash, rolledBack.previous?.artifactHash)
        assertEquals(rolledBack.generation, runtime.generation(id))
    }

    @Test fun `beta extensions install like Android and status 0 never does`() = runBlocking<Unit> {
        publish(v1, 1, status = 3)
        val listed = RepositoryService.getRepoPlugins(repo.url).single()
        assertNull(listed.installationBlockedReason, "status 3 (beta) is installable, as on Android")
        assertEquals(ArtifactDigest.sha256(v1), manager().install(repo.url, "Ext").artifactHash)
        publish(v1, 2, status = 0)
        assertNotNull(RepositoryService.getRepoPlugins(repo.url).single().installationBlockedReason)
        assertTrue(RepositoryService.isInstallable(2) && RepositoryService.isInstallable(4) && !RepositoryService.isInstallable(0))
    }

    @Test fun `older catalog versions require explicit downgrade`() = runBlocking<Unit> {
        publish(v2, 1, version = 5)
        val manager = manager()
        manager.install(repo.url, "Ext")
        publish(v1, 2, version = 4)
        assertEquals("older_in_catalog", RepositoryService.getRepoPlugins(repo.url).single().updateState)
        assertEquals(ExtensionException.Code.DOWNGRADE, assertFailsWith<ExtensionException> { manager.update(id) }.code)
        assertEquals(ArtifactDigest.sha256(v1), manager.install(repo.url, "Ext", allowDowngrade = true).artifactHash)
    }

    @Test fun `publisher revocation unloads, survives restart and is lifted when re-enabled remotely`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        publish(v1, 2, status = 0)
        manager.reconcile(repo.url)
        val revoked = DaemonState.snapshot().installations.getValue(id)
        assertEquals(InstallationManager.REVOKED_BY_PUBLISHER, revoked.revokedReason)
        assertNull(runtime.generation(id))
        DaemonState.load()
        assertFalse(manager.restore(id), "revoked receipts never load at startup")
        publish(v1, 3, status = 1)
        manager.reconcile(repo.url)
        assertNull(DaemonState.snapshot().installations.getValue(id).revokedReason)
        assertNotNull(runtime.generation(id))
    }

    @Test fun `key rotation re-issues evidence for unchanged artifacts and revokes others`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        val record = manager.install(repo.url, "Ext")
        val rotated = SignedCatalogFixture(repo.url)
        val body = rotated.listFor(mapOf("Ext" to v1))
        RepositoryService.sync(repo.url, rotated.fetcher(rotated.manifest(body, revision = 2), body), rotateKey = true)
        manager.reconcile(repo.url)
        val reproved = DaemonState.snapshot().installations.getValue(id)
        assertNotEquals(record.proofHash, reproved.proofHash)
        assertNull(reproved.revokedReason)
        assertTrue(runCatching { InstallationProofStore().verify(reproved, DaemonState.snapshot().repositoryTrust[repo.url]) }.isSuccess)

        val other = rotated.listFor(mapOf("Ext" to v2), version = 2)
        currentArtifact = v2
        RepositoryService.sync(repo.url, rotated.fetcher(rotated.manifest(other, revision = 3), other))
        manager.reconcile(repo.url)
        assertNull(DaemonState.snapshot().installations.getValue(id).revokedReason, "evidence re-issued under the new key stays valid")
    }

    @Test fun `community repositories need consent and receipts keep the community tier`() = runBlocking<Unit> {
        val community = SignedCatalogFixture("https://community.invalid/repo.json")
        val body = community.listFor(mapOf("Ext" to v1))
        val fetcher = community.fetcher("""{"name":"c","pluginLists":["list.json"]}""", body, mapOf("Ext" to v1))
        RepositoryService.sync(community.url, fetcher)
        val manager = ExtensionTestSupport.use(InstallationManager(runtime, fetcher))
        assertEquals(ExtensionException.Code.CONSENT_REQUIRED, assertFailsWith<ExtensionException> { manager.install(community.url, "Ext") }.code)
        RepositoryService.setConsent(community.url, true)
        val record = manager.install(community.url, "Ext")
        assertEquals(DaemonState.TrustTier.COMMUNITY, record.tier)
        assertFalse(RepositoryService.installedPlugins().single().verified)
        DaemonRuntime.resetForTest(LaunchOptions(ExtensionPolicy(allowCommunityTier = false)))
        runtime.remove(record.id)
        assertFalse(manager.restore(record.id), "policy blocks community receipts at load time")
        assertTrue(manager.lastError(record.id)!!.contains("organization"))
    }

    @Test fun `a repository the organization approved restores under a signed-only policy`() = runBlocking<Unit> {
        val key = CatalogTrust.authenticateRoot(repo.manifest(), null, null).publicKey
        for (policy in listOf(ExtensionPolicy(allowCommunityTier = false, pinnedRepositoryKeys = mapOf(repo.url to key)),
            ExtensionPolicy(allowCommunityTier = false, allowedRepositories = listOf(repo.url)))) {
            ExtensionTestSupport.resetHome()
            DaemonRuntime.resetForTest(LaunchOptions(policy))
            publish(v1, 1)
            val manager = manager()
            manager.install(repo.url, "Ext")
            runtime.remove(id)
            assertTrue(manager.restore(id), manager.lastError(id))

            DaemonRuntime.resetForTest(LaunchOptions(ExtensionPolicy(allowCommunityTier = false)))
            runtime.remove(id)
            assertFalse(manager.restore(id), "a signature alone is not approval")
            assertTrue("organization" in manager.lastError(id).orEmpty())
        }
    }

    @Test fun `hashless community entries install with consent and truthful local observation`() = runBlocking<Unit> {
        val community = SignedCatalogFixture("https://hashless.invalid/repo.json")
        val body = """[{"name":"Ext","internalName":"Ext","url":"Ext.cs3","status":1}]"""
        val fetcher = community.fetcher("""{"name":"c","pluginLists":["list.json"]}""", body, mapOf("Ext" to v1))
        RepositoryService.sync(community.url, fetcher)
        val manager = ExtensionTestSupport.use(InstallationManager(runtime, fetcher))
        assertEquals(ExtensionException.Code.CONSENT_REQUIRED, assertFailsWith<ExtensionException> { manager.install(community.url, "Ext") }.code)
        RepositoryService.setConsent(community.url, true)
        assertTrue(RepositoryService.getRepoPlugins(community.url).single().installationAllowed)
        val record = manager.install(community.url, "Ext")
        assertEquals(DaemonState.ArtifactVerification.LOCAL_OBSERVATION, record.verificationMode)
        assertNull(record.metadata.fileHash)
        assertNull(record.publisherHash)
        assertEquals(ArtifactDigest.sha256(v1), record.artifactHash)
        val proof = InstallationProofStore().read(record.proofHash)
        assertEquals(record.artifactHash, proof.observation?.artifactHash)
        assertEquals(2, proof.formatVersion)
        runtime.remove(record.id)
        assertTrue(manager.restore(record.id))
        DaemonRuntime.resetForTest(LaunchOptions(ExtensionPolicy(allowLocalObservation = false)))
        runtime.remove(record.id)
        assertFalse(manager.restore(record.id))
        assertTrue(manager.lastError(record.id)!!.contains("organization"))
    }

    /** The catalog cannot show a republished hashless file, so updates download and compare. */
    @Test fun `hashless rechecks compare bytes and automatic updates stay conservative`() = runBlocking<Unit> {
        val community = SignedCatalogFixture("https://hashless-update.invalid/repo.json")
        val manifest = """{"name":"c","pluginLists":["list.json"]}"""
        fun list(version: Int) = """[{"name":"Ext","internalName":"Ext","url":"Ext.cs3","status":1,"version":$version}]"""
        var artifact = v1
        var catalog = list(1)
        val fetcher = RepositoryFetcher { url, max -> community.fetcher(manifest, catalog, mapOf("Ext" to artifact)).fetch(url, max) }
        RepositoryService.sync(community.url, fetcher)
        RepositoryService.setConsent(community.url, true)
        val manager = ExtensionTestSupport.use(InstallationManager(runtime, fetcher))
        val record = manager.install(community.url, "Ext")

        // Recheck with unchanged bytes keeps the committed generation.
        val prepares = runtime.prepares
        val same = manager.update(record.id)
        assertEquals(record.generation, same.generation)
        assertEquals(prepares, runtime.prepares, "unchanged bytes are not prepared again")
        assertTrue(AuditLog.recent().any { "extension.recheck" in it })

        // Same URL and version, different bytes: a new generation that can be rolled back.
        artifact = v2
        val changed = manager.update(record.id)
        assertNotEquals(record.generation, changed.generation)
        assertEquals(ArtifactDigest.sha256(v2), changed.artifactHash)
        assertEquals(ArtifactDigest.sha256(v1), changed.previous?.artifactHash)
        assertEquals(DaemonState.ArtifactVerification.LOCAL_OBSERVATION, changed.verificationMode)
        assertNull(changed.publisherHash, "a local observation is never presented as a publisher digest")

        // Always-update (-1) hashless entries are offered to the user, never applied automatically.
        catalog = list(-1)
        RepositoryService.sync(community.url, fetcher)
        assertTrue(manager.availableUpdates().any { it.id == record.id })
        assertEquals(emptyList(), manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR))
        assertEquals(changed.generation, DaemonState.snapshot().installations.getValue(record.id).generation)

        // A higher catalog version is applied automatically, but not while the extension is in use.
        catalog = list(2)
        RepositoryService.sync(community.url, fetcher)
        val held = manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR) { it.id == record.id }
        assertEquals(listOf(record.id to true), held.map { it.installationId to it.deferred })
        assertEquals(changed.generation, DaemonState.snapshot().installations.getValue(record.id).generation, "held, not replaced")
        val results = manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR)
        assertEquals(listOf(record.id to null), results.map { it.installationId to it.error })
        assertEquals(2, DaemonState.snapshot().installations.getValue(record.id).metadata.version)
    }

    @Test fun `an update that times out is reported and the next one still runs`() = runBlocking<Unit> {
        var served = repo.publish(mapOf("Ext" to v1, "Other" to "other one".toByteArray()), 1, version = 1)
        val manager = ExtensionTestSupport.use(InstallationManager(runtime, RepositoryFetcher { url, max -> served.fetch(url, max) }))
        val first = manager.install(repo.url, "Ext")
        manager.install(repo.url, "Other")
        served = repo.publish(mapOf("Ext" to v2, "Other" to "other two".toByteArray()), 2, version = 2)
        val timeout = assertNotNull(runCatching { withTimeout(1) { delay(50) } }.exceptionOrNull())
        runtime.onPrepare = { if (it.internalName == "Ext") throw timeout }
        assertEquals(listOf("Ext" to "The extension took too long to start.", "Other" to null),
            manager.updateAll().map { it.name to it.error })
        assertEquals(first, DaemonState.snapshot().installations[id], "the version that failed to start was never committed")
        assertEquals(2, DaemonState.snapshot().installations.values.single { it.internalName == "Other" }.metadata.version)
    }

    private fun missingHostClass() = IllegalStateException("This extension needs part of Android. (android/os/Example)",
        com.lagradost.macos.worker.WorkerFailure(com.lagradost.macos.worker.WorkerFailure.Kind.ERROR, "failed", "extension_error",
            com.lagradost.macos.models.OperationFailureDto("missing_host_class", "init", "request", "message", retryable = false)))

    @Test fun `an update that doesn't fit this engine says so and is not tried again by itself`() = runBlocking<Unit> {
        publish(v1, 1, version = 22)
        val manager = manager()
        val first = manager.install(repo.url, "Ext")
        // The same version, republished with other bytes, as in the report.
        publish(v2, 2, version = 22)
        runtime.onPrepare = { throw missingHostClass() }
        assertNull(RepositoryService.installedPlugin(id)!!.updateError)
        val failed = manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR).single()
        assertTrue("android/os/Example" in failed.error.orEmpty())
        val shown = RepositoryService.installedPlugin(id)!!
        assertTrue(shown.updateAvailable)
        assertTrue("android/os/Example" in shown.updateError.orEmpty())
        assertNull(shown.lastError, "the installed version still runs")
        assertEquals(first, DaemonState.snapshot().installations.getValue(id).copy(failedUpdate = null))

        val tried = runtime.prepares
        assertEquals(emptyList(), manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR))
        assertEquals(tried, runtime.prepares, "the same file is left alone")
        // It is remembered over a restart.
        assertEquals(emptyList(), manager().updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR))
        assertTrue("android/os/Example" in RepositoryService.installedPlugin(id)!!.updateError.orEmpty())

        // An engine that provides more tries it again.
        DaemonState.update { state ->
            val record = state.installations.getValue(id)
            state.copy(installations = state.installations + (id to record.copy(failedUpdate = record.failedUpdate?.copy(profile = "older"))))
        }
        assertNull(RepositoryService.installedPlugin(id)!!.updateError)
        runtime.onPrepare = {}
        assertNull(manager().updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR).single().error)
        assertNull(DaemonState.snapshot().installations.getValue(id).failedUpdate)
        assertFalse(RepositoryService.installedPlugin(id)!!.updateAvailable)
    }

    @Test fun `an extension that brings no source says so`() = runBlocking<Unit> {
        publish(v1, 1, version = 1)
        val manager = manager()
        runtime.providers = emptyList()
        manager.install(repo.url, "Ext")
        assertEquals(InstallationManager.NO_SOURCE_MESSAGE, RepositoryService.installedPlugin(id)!!.lastError)
        manager.setEnabled(id, false)
        runtime.providers = listOf("Source")
        manager.setEnabled(id, true)
        assertNull(RepositoryService.installedPlugin(id)!!.lastError)
    }

    @Test fun `a version the user went back from is not installed again by itself`() = runBlocking<Unit> {
        publish(v1, 1, version = 1)
        val manager = manager()
        val first = manager.install(repo.url, "Ext")
        publish(v2, 2, version = 2)
        manager.update(id)
        manager.rollback(id)
        assertEquals(emptyList(), manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR))
        // Nor after an update of the app, which gives a version that didn't fit another try.
        DaemonState.update { state ->
            val record = state.installations.getValue(id)
            state.copy(installations = state.installations + (id to record.copy(failedUpdate = record.failedUpdate?.copy(profile = "older"))))
        }
        DaemonState.load()
        assertEquals(emptyList(), manager().updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR))
        assertEquals(first.artifactHash, DaemonState.snapshot().installations.getValue(id).artifactHash)
        val shown = RepositoryService.installedPlugin(id)!!
        assertTrue(shown.updateAvailable, "still offered")
        assertNull(shown.updateError, "going back is no failure")

        // The user's own click installs it and takes the refusal back.
        assertEquals(2, manager().update(id).metadata.version)
        assertNull(DaemonState.snapshot().installations.getValue(id).failedUpdate)

        // A newer version is applied as ever.
        manager().rollback(id)
        publish("extension version three".toByteArray(), 3, version = 3)
        assertNull(manager().updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR).single().error)
        assertEquals(3, DaemonState.snapshot().installations.getValue(id).metadata.version)
    }

    @Test fun `an update that only failed this once is shown and tried again`() = runBlocking<Unit> {
        publish(v1, 1, version = 1)
        val manager = manager()
        val first = manager.install(repo.url, "Ext")
        publish(v2, 2, version = 2)
        runtime.onPrepare = { error("crashed") }
        assertNotNull(manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR).single().error)
        assertTrue("crashed" in RepositoryService.installedPlugin(id)!!.updateError.orEmpty())
        assertEquals(first, DaemonState.snapshot().installations[id])
        runtime.onPrepare = {}
        assertNull(manager.updateAll(actor = InstallationManager.AUTO_UPDATE_ACTOR).single().error)
        assertNull(RepositoryService.installedPlugin(id)!!.updateError)
    }

    @Test fun `an install leaves its caller's thread free while the extension starts`() = runBlocking<Unit> {
        publish(v1, 1)
        val entered = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        runtime.onPrepare = { entered.complete(Unit); release.await(10, TimeUnit.SECONDS) }
        val manager = manager()
        Executors.newSingleThreadExecutor().asCoroutineDispatcher().use { caller ->
            val installing = async(caller) { manager.install(repo.url, "Ext") }
            try {
                withTimeout(5_000) { entered.await() }
                val other = async(caller) { true }
                assertEquals(true, withTimeoutOrNull(5_000) { other.await() }, "other work on that thread goes on")
                assertFalse(installing.isCompleted)
            } finally { release.countDown() }
            assertEquals(id, installing.await().id)
        }
        assertNotNull(runtime.generation(id))
    }

    @Test fun `an install whose caller left stops the extension it started`() = runBlocking<Unit> {
        publish(v1, 1)
        val entered = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        runtime.onPrepare = { entered.complete(Unit); release.await(10, TimeUnit.SECONDS) }
        val manager = manager()
        val installing = launch(Dispatchers.Default) { manager.install(repo.url, "Ext") }
        try { withTimeout(5_000) { entered.await() }; installing.cancel() } finally { release.countDown() }
        installing.join()
        assertEquals(1, runtime.discards)
        assertNull(DaemonState.snapshot().installations[id])
        assertNull(runtime.generation(id))
    }

    @Test fun `changed providers are learned again as a new generation of the same version`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        runtime.providers = listOf("A")
        val record = manager.install(repo.url, "Ext")
        assertEquals(listOf("A"), record.providerNames)

        // A start that fails leaves the old generation serving.
        val failed = CompletableDeferred<Unit>()
        runtime.onPrepare = { failed.complete(Unit); error("no start") }
        manager.relearnProviders(id, record.generation, setOf("A", "B"))
        withTimeout(5_000) { failed.await() }
        assertTrue(manager.setEnabled(id, true), "waits for the relearning to end")
        assertEquals(record, DaemonState.snapshot().installations[id])
        assertEquals(record.generation, runtime.generation(id))

        runtime.onPrepare = {}
        runtime.providers = listOf("A", "B")
        manager.relearnProviders(id, record.generation, setOf("A", "B"))
        withTimeout(5_000) { while (DaemonState.snapshot().installations.getValue(id).generation == record.generation) delay(10) }
        assertTrue(manager.setEnabled(id, true), "waits for the relearning to end")
        val relearned = DaemonState.snapshot().installations.getValue(id)
        assertEquals(listOf("A", "B"), relearned.providerNames)
        assertEquals(listOf("A", "B"), relearned.providerDescriptors.map { it.name })
        assertEquals(relearned.generation, runtime.generation(id))
        assertEquals(record.artifactHash, relearned.artifactHash)
        assertEquals(record.previous, relearned.previous)
        assertTrue(relearned.enabled)
        assertTrue(AuditLog.recent().any { "extension.providers_relearned" in it })
    }

    @Test fun `an extension that registers nothing any more keeps the providers it had`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        runtime.providers = listOf("A")
        val record = manager.install(repo.url, "Ext")
        val prepares = runtime.prepares
        runtime.providers = emptyList()
        repeat(2) {
            manager.relearnProviders(id, record.generation, emptySet()).join()
            now += InstallationManager.MISSING_CONFIRMED_MS
        }
        assertEquals(prepares, runtime.prepares, "nothing to publish, so nothing is started")
        assertEquals(record, DaemonState.snapshot().installations[id])
        assertEquals(record.generation, runtime.generation(id), "it is still called, so it can be started again")

        // The reported start had some, the one that would learn them has none.
        manager.relearnProviders(id, record.generation, setOf("A", "B")).join()
        assertEquals(record, DaemonState.snapshot().installations[id])
        assertEquals(1, runtime.discards, "the start that found nothing is not left running")
    }

    private fun installed() = DaemonState.snapshot().installations.getValue(id)

    @Test fun `a source missing once stays, missing again later leaves`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        runtime.providers = listOf("A", "B")
        val record = manager.install(repo.url, "Ext")
        val prepares = runtime.prepares
        runtime.providers = listOf("A")
        manager.relearnProviders(id, record.generation, setOf("A")).join()
        now += 60_000
        manager.relearnProviders(id, record.generation, setOf("A")).join()
        assertEquals(record, installed(), "it may only have been out of reach")
        assertEquals(prepares, runtime.prepares)

        // Back in between: missing it again later is a first time.
        manager.relearnProviders(id, record.generation, setOf("A", "B")).join()
        now += InstallationManager.MISSING_CONFIRMED_MS
        manager.relearnProviders(id, record.generation, setOf("A")).join()
        assertEquals(record, installed())

        now += InstallationManager.MISSING_CONFIRMED_MS
        manager.relearnProviders(id, record.generation, setOf("A")).join()
        assertEquals(listOf("A"), installed().providerNames)
        assertEquals(installed().generation, runtime.generation(id))
    }

    @Test fun `added sources appear at once while others are missing`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        runtime.providers = listOf("A", "B")
        val record = manager.install(repo.url, "Ext")
        runtime.providers = listOf("A", "C")
        manager.relearnProviders(id, record.generation, setOf("A", "C")).join()
        val both = installed()
        assertEquals(listOf("A", "C", "B"), both.providerNames)
        assertEquals(both.providerNames, both.providerDescriptors.map { it.name })
        assertEquals(both.generation, runtime.generation(id))

        now += InstallationManager.MISSING_CONFIRMED_MS
        manager.relearnProviders(id, both.generation, setOf("A", "C")).join()
        assertEquals(listOf("A", "C"), installed().providerNames, "a later start still misses it")
    }

    @Test fun `after a settings change a missing source leaves at once`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        runtime.providers = listOf("A", "B")
        val record = manager.install(repo.url, "Ext")
        runtime.providers = listOf("A")
        manager.settingsEdited(id)
        now += InstallationManager.SETTINGS_EDIT_MS
        manager.relearnProviders(id, record.generation, setOf("A")).join()
        assertEquals(record, installed(), "an edit long ago explains nothing")
        manager.settingsEdited(id)
        now += 60_000
        manager.relearnProviders(id, record.generation, setOf("A")).join()
        assertEquals(listOf("A"), installed().providerNames)
    }

    @Test fun `relearning waits while the extension is in use`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        runtime.providers = listOf("A")
        val record = manager.install(repo.url, "Ext")
        val prepares = runtime.prepares
        runtime.providers = listOf("A", "B")
        inUse = true
        val relearning = manager.relearnProviders(id, record.generation, setOf("A", "B"))
        delay(100)
        assertFalse(relearning.isCompleted)
        assertEquals(prepares, runtime.prepares, "no second worker is started meanwhile")
        assertTrue(withTimeout(5_000) { manager.setEnabled(id, true) }, "and other operations go on")
        assertEquals(record, installed())
        inUse = false
        withTimeout(5_000) { relearning.join() }
        assertEquals(listOf("A", "B"), installed().providerNames)

        inUse = true
        val replaced = manager.relearnProviders(id, installed().generation, setOf("A", "B", "C"))
        assertTrue(manager.uninstall(id))
        withTimeout(5_000) { replaced.join() }
        assertNull(DaemonState.snapshot().installations[id], "an extension removed meanwhile stays removed")
    }

    @Test fun `a quarantine queued for an old version leaves the new one alone`() = runBlocking<Unit> {
        publish(v1, 1, version = 1)
        val manager = manager()
        val old = manager.install(repo.url, "Ext")
        publish(v2, 2, version = 2)
        val updated = manager.update(id)
        manager.quarantineSync(id, old.generation, "crashed repeatedly")
        assertEquals(updated, installed())
        assertEquals(updated.generation, runtime.generation(id))
        manager.quarantineSync(id, updated.generation, "crashed repeatedly")
        assertEquals("crashed repeatedly", installed().quarantinedReason)
        assertNull(runtime.generation(id))
    }

    @Test fun `an earlier version of a blocked repository is not restored`() = runBlocking<Unit> {
        publish(v1, 1, version = 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        publish(v2, 2, version = 2)
        val updated = manager.update(id)
        val publishes = runtime.publishes
        for (policy in listOf(ExtensionPolicy(blockedRepositories = listOf(repo.url)), ExtensionPolicy(allowCommunityTier = false))) {
            DaemonRuntime.resetForTest(LaunchOptions(policy))
            assertFailsWith<PolicyException> { manager.rollback(id) }
        }
        assertEquals(publishes, runtime.publishes)
        assertEquals(updated, installed())
    }

    @Test fun `an earlier version of a withdrawn extension is not restored`() = runBlocking<Unit> {
        publish(v1, 1, version = 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        publish(v2, 2, version = 2)
        manager.update(id)
        publish(v2, 3, version = 2, status = 0)
        manager.reconcile(repo.url)
        val withdrawn = installed()
        val refused = assertFailsWith<ExtensionException> { manager.rollback(id) }
        assertEquals(ExtensionException.Code.UNAVAILABLE, refused.code)
        assertEquals(InstallationManager.REVOKED_BY_PUBLISHER, refused.message)
        assertEquals(withdrawn, installed(), "still withdrawn")
        assertNull(runtime.generation(id))
    }

    @Test fun `a slow start at launch times out without touching the state store`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        runtime.remove(id)
        val before = DaemonState.snapshot()
        // Interrupted, it still finishes, with something to save and the thread's interrupt pending.
        runtime.providers = listOf("Learned")
        runtime.onPrepare = {
            try { CountDownLatch(1).await(10, TimeUnit.SECONDS) } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
        }
        val result = manager.restoreAll(perExtensionTimeoutMs = 200)
        assertEquals(0 to 1, result.restored to result.failed)
        assertEquals("The extension took too long to start.", manager.lastError(id))
        assertNull(DaemonState.recoveryError)
        assertEquals(before, DaemonState.snapshot())
        assertEquals(1, runtime.discards, "the late start is not left running")
        runtime.onPrepare = {}
        assertTrue(manager.restore(id))
        assertEquals(listOf("Learned"), installed().providerNames)
    }

    @Test fun `operations on one extension are serialized and uninstall is never lost`() = runBlocking<Unit> {
        publish(v1, 1)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        runtime.onPrepare = { entered.complete(Unit); runBlocking { release.await() } }
        val manager = manager()
        val installing = async(Dispatchers.IO) { manager.install(repo.url, "Ext") }
        withTimeout(5000) { entered.await() }
        val uninstalling = async(Dispatchers.IO) { manager.uninstall(id) }
        delay(100)
        assertFalse(uninstalling.isCompleted, "uninstall waits for the in-flight install")
        release.complete(Unit)
        installing.await()
        assertTrue(uninstalling.await())
        assertNull(DaemonState.snapshot().installations[id])
        assertNull(runtime.generation(id))
    }

    @Test fun `garbage collection never removes the worker home of an install in flight or a fresh one`() = runBlocking<Unit> {
        publish(v1, 1)
        val workers = File(CloudDirs.home, "workers")
        fun home(name: String, ageMs: Long) = File(workers, name).apply {
            mkdirs()
            setLastModified(System.currentTimeMillis() - ageMs)
        }
        val old = InstallationManager.WORKER_HOME_GRACE_MS + 60_000
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        runtime.onPrepare = { entered.complete(Unit); runBlocking { release.await() } }
        val manager = manager()
        val installing = async(Dispatchers.IO) { manager.install(repo.url, "Ext") }
        withTimeout(5000) { entered.await() }
        val inFlight = home(id, old)
        val orphan = home("a".repeat(64), old)
        val booting = home("b".repeat(64), 1_000)
        manager.collectGarbage()
        assertTrue(inFlight.isDirectory, "the home of an install still running is kept")
        assertTrue(booting.isDirectory, "a home younger than the grace period is kept")
        assertFalse(orphan.exists(), "an old home of nothing installed is removed")
        release.complete(Unit)
        installing.await()
        manager.collectGarbage()
        assertTrue(inFlight.isDirectory, "an installed extension keeps its home")
    }

    @Test fun `garbage collection never follows links out of a worker home`() = runBlocking<Unit> {
        val workers = File(CloudDirs.home, "workers")
        val outside = File(CloudDirs.home, "outside").apply { mkdirs() }
        val kept = File(outside, "film.mkv").apply { writeText("x") }
        val orphan = File(workers, "c".repeat(64))
        File(orphan, "tmp").mkdirs()
        Files.createSymbolicLink(File(orphan, "tmp/x").toPath(), outside.toPath())
        orphan.setLastModified(System.currentTimeMillis() - InstallationManager.WORKER_HOME_GRACE_MS - 60_000)
        val replaced = File(workers, "d".repeat(64)).toPath()
        Files.createSymbolicLink(replaced, outside.toPath())
        manager().collectGarbage()
        assertFalse(orphan.exists())
        assertFalse(Files.exists(replaced, NOFOLLOW_LINKS), "a link standing where a home was is removed itself")
        assertTrue(kept.isFile, "what the links point to is untouched")
    }

    @Test fun `many installs at once download at most four artifacts at a time and all install`() = runBlocking<Unit> {
        val names = (1..12).map { "Bulk$it" }
        val served = repo.publish(names.associateWith { "artifact $it".toByteArray() }, 1)
        val running = java.util.concurrent.atomic.AtomicInteger()
        val peak = java.util.concurrent.atomic.AtomicInteger()
        val fetcher = RepositoryFetcher { url, max ->
            if (!url.endsWith(".cs3")) return@RepositoryFetcher served.fetch(url, max)
            val now = running.incrementAndGet()
            peak.accumulateAndGet(now, ::maxOf)
            try { delay(50); served.fetch(url, max) } finally { running.decrementAndGet() }
        }
        val manager = ExtensionTestSupport.use(InstallationManager(runtime, fetcher))
        val results = names.map { name -> async(Dispatchers.IO) { runCatching { manager.install(repo.url, name) } } }.map { it.await() }
        assertEquals(emptyList(), results.mapNotNull { it.exceptionOrNull()?.toString() })
        assertEquals(names.size, DaemonState.snapshot().installations.size)
        assertTrue(peak.get() in 2..InstallationManager.MAX_CONCURRENT_DOWNLOADS, "peak concurrent downloads: ${peak.get()}")
    }

    @Test fun `enable is idempotent and a toggle never cancels an update`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        val prepares = runtime.prepares
        assertTrue(manager.setEnabled(id, true))
        assertEquals(prepares, runtime.prepares, "enabling a running extension does not reload it")
        assertTrue(manager.setEnabled(id, false))
        assertNull(runtime.generation(id))
        assertFalse(DaemonState.snapshot().installations.getValue(id).enabled)
        assertTrue(manager.setEnabled(id, true))
        assertNotNull(runtime.generation(id))

        publish(v2, 2, version = 2)
        val entered = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        runtime.onPrepare = { entered.complete(Unit); runBlocking { release.await() } }
        val updating = async(Dispatchers.IO) { manager.update(id) }
        withTimeout(5000) { entered.await() }
        val toggling = async(Dispatchers.IO) { runtime.onPrepare = {}; manager.setEnabled(id, false) }
        release.complete(Unit)
        assertEquals(ArtifactDigest.sha256(v2), updating.await().artifactHash)
        assertTrue(toggling.await())
        assertFalse(DaemonState.snapshot().installations.getValue(id).enabled)
    }

    @Test fun `committed but unloaded receipt is loaded by reinstall instead of returned dead`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        runtime.remove(id)
        manager.install(repo.url, "Ext")
        assertNotNull(runtime.generation(id))
    }

    @Test fun `restore rechecks trust at publication`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        runtime.remove(id)
        runtime.onPrepare = { DaemonState.update { it.copy(repositoryTrust = emptyMap()) } }
        assertFalse(manager.restore(id))
        assertNull(runtime.generation(id))
    }

    @Test fun `an engine that ended while it loaded an extension loads it at the next start`() = runBlocking<Unit> {
        publish(v1, 1)
        manager().install(repo.url, "Ext")
        // The new engine has the same files and none of the old one's memory.
        runtime = FakeRuntime()
        val entered = CompletableDeferred<Unit>()
        val never = CountDownLatch(1)
        runtime.onPrepare = { entered.complete(Unit); never.await(10, TimeUnit.SECONDS); error("the engine was ended") }
        val ending = launch(Dispatchers.IO) { manager().restoreAll() }
        withTimeout(5_000) { entered.await() }

        runtime = FakeRuntime()
        DaemonState.load()
        assertEquals(1, manager().restoreAll().restored)
        assertNull(DaemonState.snapshot().installations.getValue(id).quarantinedReason)
        assertNotNull(runtime.generation(id))
        never.countDown()
        ending.join()
    }

    @Test fun `safe mode loads nothing but keeps receipts manageable`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        runtime.remove(id)
        DaemonRuntime.resetForTest(LaunchOptions(safeMode = true))
        assertEquals("safe_mode", manager.restoreAll().phase)
        assertNull(runtime.generation(id))
        assertEquals("safe_mode", RepositoryService.installedPlugins().single().state)

        // An update is verified and stored; what it registers is learned at the next normal start.
        val prepares = runtime.prepares
        publish(v2, 2, version = 2)
        val updated = manager.update(id)
        assertEquals(ArtifactDigest.sha256(v2), updated.artifactHash)
        assertEquals(emptyList(), updated.providerNames)
        val restored = manager.rollback(id)
        assertEquals(listOf("FakeProvider"), restored.providerNames, "what is known of the earlier version is kept")
        val current = manager.rollback(id)
        assertEquals(ArtifactDigest.sha256(v2), current.artifactHash)
        assertEquals(prepares, runtime.prepares, "no extension code ran")
        assertEquals(0, runtime.discards)
        assertNull(runtime.generation(id))

        DaemonRuntime.resetForTest()
        assertEquals(1, manager.restoreAll().restored)
        assertEquals(current.generation, runtime.generation(id))
        assertEquals(listOf("FakeProvider"), installed().providerNames)
        DaemonRuntime.resetForTest(LaunchOptions(safeMode = true))
        assertTrue(manager.uninstall(id))
    }

    @Test fun `repository removal can keep or remove its installations`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        manager.install(repo.url, "Ext")
        assertTrue(manager.removeRepository(repo.url, removeInstallations = false))
        val kept = RepositoryService.installedPlugins().single()
        assertFalse(kept.repositoryPresent)
        assertNotNull(runtime.generation(id))
        publish(v1, 2)
        assertTrue(manager.removeRepository(repo.url, removeInstallations = true))
        assertTrue(DaemonState.snapshot().installations.isEmpty())
        assertNull(runtime.generation(id))
    }

    @Test fun `uninstall removes private data and unreferenced blobs are collected`() = runBlocking<Unit> {
        publish(v1, 1)
        val manager = manager()
        val record = manager.install(repo.url, "Ext")
        val data = ExtensionStorage.directory(id)
        File(data, "marker").writeText("x")
        val source = ExtensionTestSupport.sourceFile(record.artifactHash)
        source.setLastModified(System.currentTimeMillis() - 3600_000)
        assertTrue(manager.uninstall(id))
        assertFalse(data.exists())
        assertFalse(source.exists())
    }

    @Test fun `legacy cached artifacts are adopted once a catalog lists them`() = runBlocking<Unit> {
        CloudDirs.cs3StoreDir.mkdirs()
        ExtensionTestSupport.sourceFile(ArtifactDigest.sha256(v1)).writeBytes(v1)
        val manager = manager()
        manager.migrateLegacyArtifacts()
        assertEquals(1, DaemonState.snapshot().unmatchedLegacyArtifacts.size)
        publish(v1, 1)
        manager.migrateLegacyArtifacts()
        val adopted = DaemonState.snapshot().installations.getValue(id)
        assertEquals(ArtifactDigest.sha256(v1), adopted.artifactHash)
        assertTrue(DaemonState.snapshot().unmatchedLegacyArtifacts.isEmpty())
        assertNotNull(runtime.generation(id))
        assertTrue(AuditLog.recent().any { "extension.migrate" in it })
    }

    @Test fun `failed syncs are recorded for the repository without changing trust`() = runBlocking<Unit> {
        publish(v1, 1)
        val before = DaemonState.snapshot()
        assertFails { RepositoryService.sync(repo.url, RepositoryFetcher { _, _ -> throw java.io.IOException("offline") }) }
        val dto = RepositoryService.listRepositories().single()
        assertEquals("error", dto.status)
        assertEquals("offline", dto.error)
        assertEquals(before.withoutAttempts(), DaemonState.snapshot().withoutAttempts())
    }

    @Test fun `audit log is hash chained and detects edits`() = runBlocking<Unit> {
        publish(v1, 1)
        manager().install(repo.url, "Ext")
        assertTrue(AuditLog.verify())
        val file = File(CloudDirs.stateDir, "audit.log")
        val lines = file.readLines()
        assertTrue(lines.size >= 2)
        file.writeText((listOf(lines.first().replace("\"actor\":\"", "\"actor\":\"forged-")) + lines.drop(1)).joinToString("\n") + "\n")
        assertFalse(AuditLog.verify())
    }
}
