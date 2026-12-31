package com.lagradost.macos

import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.*

class RepositoryRegistrationTest {
    @BeforeTest fun before() = ExtensionTestSupport.resetHome()

    @Test fun `registration is repeatable and reports each address`() {
        DaemonState.update { it.copy(repos = listOf(DaemonState.PersistedRepository(url = "https://first.invalid/repo.json"))) }
        val first = RepositoryService.registerRepositories(listOf(
            "https://first.invalid/repo.json", "https://backup.invalid/repo.json", "https://backup.invalid/repo.json",
            "http://insecure.invalid/repo.json", "https://user:pw@creds.invalid/repo.json", "not a url"))
        assertEquals(listOf("already_present", "applied", "already_present", "rejected", "rejected", "rejected"), first.map { it.status })
        assertTrue(first.filter { it.status == "rejected" }.all { !it.reason.isNullOrBlank() })
        val saved = DaemonState.snapshot().repos.single { it.url == "https://backup.invalid/repo.json" }
        assertEquals(DaemonState.PersistedRepository(url = saved.url), saved, "registration records the address only: no sync, trust or consent")
        assertTrue(DaemonState.snapshot().installations.isEmpty())

        // Repeating the restore, and restoring after the user removed it, both work.
        assertEquals(listOf("already_present"), RepositoryService.registerRepositories(listOf("https://backup.invalid/repo.json")).map { it.status })
        DaemonState.update { state -> state.copy(repos = state.repos.filter { it.url != "https://backup.invalid/repo.json" }) }
        assertEquals(listOf("applied"), RepositoryService.registerRepositories(listOf("https://backup.invalid/repo.json")).map { it.status })
    }

    @Test fun `registration honours managed policy and the route returns per-address outcomes`() {
        DaemonRuntime.resetForTest(LaunchOptions(ExtensionPolicy(allowedRepositories = listOf("https://ok.invalid/repo.json"), managed = true)))
        try {
            RouteHarness().use { http ->
                val response = http.post("/repos/register", """{"urls":["https://blocked.invalid/repo.json","https://ok.invalid/repo.json"]}""")
                assertEquals(200, response.status, response.body)
                val outcomes = response.json.jsonArray.map { it.jsonObject.getValue("status").jsonPrimitive.content }
                assertEquals(listOf("rejected", "applied"), outcomes)
                assertTrue(DaemonState.snapshot().repos.none { it.url == "https://blocked.invalid/repo.json" })
            }
        } finally { DaemonRuntime.resetForTest() }
    }
}
