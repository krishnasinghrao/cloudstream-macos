package com.lagradost.macos

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Persisted state round-trips against the isolated test home. */
class DaemonStateTest {
    @kotlin.test.BeforeTest fun before() = ExtensionTestSupport.resetHome()


    @Test
    fun `provider enable-disable persists`() {
        DaemonState.load()
        DaemonState.setProviderEnabled("TestProvider", enabled = false)
        assertFalse(DaemonState.isProviderEnabled("TestProvider"))

        // Simulated restart: re-load from disk.
        DaemonState.load()
        assertFalse(DaemonState.isProviderEnabled("TestProvider"))

        DaemonState.setProviderEnabled("TestProvider", enabled = true)
        DaemonState.load()
        assertTrue(DaemonState.isProviderEnabled("TestProvider"))
    }

    @Test
    fun `provider override round-trip`() {
        DaemonState.load()
        assertNull(DaemonState.overrideFor("Provider X"))

        DaemonState.setProviderOverride(
            "Provider X",
            DaemonState.ProviderOverride(url = "https://mirror.example", hasCredentials = true),
        )
        DaemonState.load()
        val override = DaemonState.overrideFor("Provider X")
        assertEquals("https://mirror.example", override?.url)
        assertEquals(true, override?.hasCredentials)
        assertFalse(DaemonState.stateFile.readText().contains("credentials\""), "secrets are never persisted")

        DaemonState.setProviderOverride("Provider X", null)
        DaemonState.load()
        assertNull(DaemonState.overrideFor("Provider X"))
    }

    @Test
    fun `the state 1_0_0 wrote loads, and one of another schema is left alone`() {
        val hash = "a".repeat(64)
        val written = """{"version":3,"completedMigrations":["swift-repositories-v1","cache-to-receipts-v1"],
            "repos":[{"url":"https://first.example/repo.json"}],
            "installations":{"$hash":{"id":"$hash","repositoryUrl":"https://first.example/repo.json","internalName":"Ext","artifactHash":"$hash",
                "generation":"g1","proofHash":"$hash","installedAt":1,"metadata":{"url":"https://first.example/Ext.cs3","status":1,"version":1,"name":"Ext","internalName":"Ext"}}},
            "unmatchedLegacyArtifacts":[{"artifactHash":"$hash","sizeBytes":5}],"network":{"dns":"quad9"}}"""
        DaemonState.stateFile.parentFile.mkdirs()
        DaemonState.stateFile.writeText(written)
        DaemonState.load()
        assertNull(DaemonState.recoveryError)
        assertEquals("g1", DaemonState.snapshot().installations.getValue(hash).generation)
        assertEquals("quad9", DaemonState.networkSettings().dns)

        for (other in listOf("\"version\":4", "\"version\":2", "\"schema\":3")) {
            val foreign = written.replace("\"version\":3", other)
            DaemonState.stateFile.writeText(foreign)
            DaemonState.load()
            assertNotNull(DaemonState.recoveryError, other)
            assertEquals(foreign, DaemonState.stateFile.readText())
        }
    }

    @Test
    fun `state file survives repository persistence`() {
        DaemonState.load()
        val url = "https://test-state.example/repo.json"
        DaemonState.update { s ->
            s.copy(
                repos = s.repos.filter { it.url != url } + DaemonState.PersistedRepository(
                    url = url,
                    signed = false,
                    manifestJson = """{"name":"TestRepoName"}""",
                ),
            )
        }
        DaemonState.load()
        val repo = DaemonState.snapshot().repos.firstOrNull { it.url == url }
        assertTrue(repo?.manifestJson?.contains("TestRepoName") == true)
    }
}
