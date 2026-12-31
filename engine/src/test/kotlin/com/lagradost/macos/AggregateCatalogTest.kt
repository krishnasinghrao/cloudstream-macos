package com.lagradost.macos

import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlin.test.*

/** T3.13 / F33: an HTML discovery page aggregates child catalogs with per-entry provenance and the direct path's status rules. */
class AggregateCatalogTest {
    @BeforeTest fun before() = ExtensionTestSupport.resetHome()
    @AfterTest fun after() = ExtensionTestSupport.resetHome()

    private val page = "https://aggregate.invalid/list.html"
    private val childA = "https://a.invalid/repo.json"
    private val childB = "https://b.invalid/repo.json"

    private fun list(vararg entries: Pair<String, Int>) = entries.joinToString(",", "[", "]") { (name, status) ->
        """{"name":"$name","internalName":"$name","url":"$name.cs3","status":$status,"version":1,"fileHash":"${"a".repeat(64)}"}"""
    }

    @Test fun `aggregate keeps statuses 1 and 2, drops 0 and keeps provenance per child`() = runBlocking<Unit> {
        val fetcher = RepositoryFetcher { url, _ ->
            val body = when (url) {
                page -> """<html><body><a href="$childA">A</a><a href="$childB">B</a></body></html>"""
                childA, childB -> """{"name":"child","manifestVersion":1,"pluginLists":["list.json"]}"""
                RepositoryService.resolveUrl(childA, "list.json") -> list("Shared" to 1, "Slow" to 2, "Down" to 0)
                RepositoryService.resolveUrl(childB, "list.json") -> list("Shared" to 1)
                else -> error("unexpected $url")
            }
            RepositoryDocument(body.toByteArray(), url)
        }
        val outcome = RepositoryService.sync(page, fetcher)
        val entries = outcome.plugins.map { it.repositoryUrl to it.internalName }.toSet()
        assertEquals(setOf(childA to "Shared", childA to "Slow", childB to "Shared"), entries)
        assertTrue(outcome.plugins.none { it.status == 0 })
        assertEquals(setOf(page, childA, childB), DaemonState.snapshot().repos.map { it.url }.toSet())
        assertEquals(page, DaemonState.snapshot().repos.single { it.url == childA }.discoveredVia)
        // Installation is offered from the child repository that owns the entry.
        val shared = RepositoryService.getRepoPlugins(page).filter { it.internalName == "Shared" }
        assertEquals(setOf(childA, childB), shared.map { it.repositoryUrl }.toSet())
    }

    @Test fun `a repository whose text mentions a page's tags is no web page`() = runBlocking<Unit> {
        val outcome = RepositoryService.sync(childA, RepositoryFetcher { url, _ ->
            RepositoryDocument((if (url == childA) """{"name":"child","description":"fills <body> and <head>","manifestVersion":1,"pluginLists":["list.json"]}"""
                else list("E" to 1)).toByteArray(), url)
        })
        assertEquals(listOf("E"), outcome.plugins.map { it.internalName })
    }

    private fun aggregate(children: () -> List<String>, broken: () -> Set<String> = { emptySet() }) = RepositoryFetcher { url, _ ->
        val body = when {
            url == page -> children().joinToString("", "<html><body>", "</body></html>") { """<a href="$it">x</a>""" }
            url in broken() -> throw java.io.IOException("offline")
            url == childA || url == childB -> """{"name":"child","manifestVersion":1,"pluginLists":["list.json"]}"""
            url.endsWith("/list.json") -> list("E" to 1)
            else -> error("unexpected $url")
        }
        RepositoryDocument(body.toByteArray(), url)
    }

    private fun parentOf(url: String) = DaemonState.snapshot().repos.single { it.url == url }.discoveredVia

    private suspend fun refreshed(): Set<String> {
        val synced = mutableSetOf<String>()
        try { BackgroundRefresh.runOnce(System.currentTimeMillis() + BackgroundRefresh.INTERVAL_MS) { synced += it } } finally { BackgroundRefresh.resetForTest() }
        return synced
    }

    @Test fun `repositories found through a page are refreshed on their own once the page is removed`() = runBlocking<Unit> {
        RepositoryService.sync(page, aggregate({ listOf(childA, childB) }))
        assertEquals(setOf(page), refreshed(), "the page refreshes its children")
        assertTrue(ExtensionTestSupport.removeRepository(page))
        assertNull(parentOf(childA))
        assertNull(parentOf(childB))
        assertEquals(setOf(childA, childB), refreshed())

        // Saved by an earlier version: still naming a page that is gone.
        DaemonState.update { state -> state.copy(repos = state.repos.map { it.copy(discoveredVia = page) }) }
        assertEquals(setOf(childA, childB), refreshed())
    }

    @Test fun `a repository its page no longer lists is refreshed on its own until it is listed again`() = runBlocking<Unit> {
        var children = listOf(childA, childB)
        var broken = emptySet<String>()
        val fetcher = aggregate({ children }, { broken })
        RepositoryService.sync(page, fetcher)

        broken = setOf(childB)
        RepositoryService.sync(page, fetcher)
        assertEquals(page, parentOf(childB), "a listed repository that failed still belongs to its page")

        broken = emptySet()
        children = listOf(childA)
        RepositoryService.sync(page, fetcher)
        assertEquals(page, parentOf(childA))
        assertNull(parentOf(childB))
        assertEquals(setOf(page, childB), refreshed())

        children = listOf(childA, childB)
        RepositoryService.sync(page, fetcher)
        assertEquals(setOf(page), refreshed())
    }

    @Test fun `a page linking a repository twice syncs it once and both link forms are one repository`() = runBlocking<Unit> {
        val fetcher = RepositoryFetcher { url, _ ->
            val body = when (url) {
                page -> """<html><body><a href="cloudstreamrepo://a.invalid/repo.json">A</a><a href="$childA">A again</a></body></html>"""
                childA -> """{"name":"child","manifestVersion":1,"pluginLists":["list.json"]}"""
                RepositoryService.resolveUrl(childA, "list.json") -> list("Only" to 1)
                else -> error("unexpected $url")
            }
            RepositoryDocument(body.toByteArray(), url)
        }
        assertEquals(listOf(childA), RepositoryService.extractRepositoriesFromHtml(
            """<a href="cloudstreamrepo://a.invalid/repo.json">A</a><a href="$childA">A again</a>"""))
        val outcome = RepositoryService.sync(page, fetcher)
        assertEquals(listOf(childA to "Only"), outcome.plugins.map { it.repositoryUrl to it.internalName })
        assertEquals(emptyList(), outcome.repository.skippedRepositories)
    }

    @Test fun `pages listing more repositories than the cap load the first ones and report the rest`() = runBlocking<Unit> {
        val children = (1..RepositoryService.MAX_DISCOVERED_REPOSITORIES + 3).map { "https://c$it.invalid/repo.json" }
        val fetcher = RepositoryFetcher { url, _ ->
            val body = when {
                url == page -> children.joinToString("", "<html><body>", "</body></html>") { """<a href="$it">x</a>""" }
                url in children -> """{"name":"child","manifestVersion":1,"pluginLists":["list.json"]}"""
                url.endsWith("/list.json") -> list("E" to 1)
                else -> error("unexpected $url")
            }
            RepositoryDocument(body.toByteArray(), url)
        }
        val outcome = RepositoryService.sync(page, fetcher)
        assertEquals(RepositoryService.MAX_DISCOVERED_REPOSITORIES, outcome.plugins.map { it.repositoryUrl }.distinct().size)
        assertEquals(children.takeLast(3), outcome.repository.skippedRepositories.map { it.url })
    }

    /** A slow page keeps what loaded; failed, timed-out and never-admitted children are reported, not dropped silently. */
    @Test fun `discovery commits loaded children and reports the rest within one deadline`() = runBlocking<Unit> {
        // More hanging children than transport lanes, so some are never admitted.
        val hanging = (1..RepositoryTransport.LANES + 2).map { "https://hang$it.invalid/repo.json" }
        val broken = "https://broken.invalid/repo.json"
        val fetcher = RepositoryFetcher { url, _ ->
            val body = when {
                url == page -> (listOf(childA, broken) + hanging).joinToString("", "<html><body>", "</body></html>") { """<a href="$it">x</a>""" }
                url == childA -> """{"name":"child","manifestVersion":1,"pluginLists":["list.json"]}"""
                url == RepositoryService.resolveUrl(childA, "list.json") -> list("Loaded" to 1)
                url == broken -> "not json"
                url in hanging -> awaitCancellation()
                else -> error("unexpected $url")
            }
            RepositoryDocument(body.toByteArray(), url)
        }
        val started = System.nanoTime()
        val outcome = RepositoryService.sync(page, fetcher, timeoutMs = 8_000)
        assertTrue((System.nanoTime() - started) / 1_000_000 < 8_000, "the outer sync deadline is never reached")
        assertEquals(listOf(childA to "Loaded"), outcome.plugins.map { it.repositoryUrl to it.internalName })
        val skipped = outcome.repository.skippedRepositories.associate { it.url to it.reason }
        assertEquals((listOf(broken) + hanging).toSet(), skipped.keys)
        assertTrue(skipped.getValue(broken).isNotBlank())
        assertEquals(setOf("Timed out", "Not reached before the discovery deadline"),
            hanging.map { skipped.getValue(it) }.toSet(), "admitted children time out; queued ones are never started")
        assertTrue("${hanging.size + 1} could not be loaded" in outcome.repository.description.orEmpty())
        assertEquals(setOf(page, childA), DaemonState.snapshot().repos.map { it.url }.toSet())
    }
}
