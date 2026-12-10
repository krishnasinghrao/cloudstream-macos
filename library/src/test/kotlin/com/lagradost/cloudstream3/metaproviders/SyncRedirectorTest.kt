package com.lagradost.cloudstream3.metaproviders

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.cloudstream3.syncproviders.SyncIdName
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals

/** LIB-06: extensions get what upstream passes to `getLoadUrl`, the whole match. */
class SyncRedirectorTest {
    private class Provider(names: Set<SyncIdName>) : MainAPI() {
        override var name = "Fixture"
        override var mainUrl = "https://example.com"
        override val supportedSyncNames = names
        val received = mutableListOf<Pair<SyncIdName, String>>()
        override suspend fun getLoadUrl(name: SyncIdName, id: String): String {
            received += name to id
            return "https://example.com/load/$id"
        }
    }

    @Test fun `a sync page url reaches getLoadUrl as upstream passes it`() = runBlocking {
        val provider = Provider(setOf(SyncIdName.Anilist, SyncIdName.MyAnimeList))
        assertEquals("https://example.com/load/anilist.co/anime/1234",
            SyncRedirector.redirect("https://anilist.co/anime/1234/some-title", provider))
        assertEquals("https://example.com/load/myanimelist.net/anime/77",
            SyncRedirector.redirect("https://myanimelist.net/anime/77", provider))
        assertEquals(listOf(SyncIdName.Anilist to "anilist.co/anime/1234", SyncIdName.MyAnimeList to "myanimelist.net/anime/77"),
            provider.received)
    }

    @Test fun `a provider without the sync name keeps the url`() = runBlocking {
        val provider = Provider(emptySet())
        assertEquals("https://anilist.co/anime/1234", SyncRedirector.redirect("https://anilist.co/anime/1234", provider))
        assertEquals(emptyList(), provider.received)
    }
}
