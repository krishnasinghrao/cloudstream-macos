package com.lagradost.macos

import com.lagradost.macos.models.DetailsDto
import com.lagradost.macos.models.LinksResponseDto
import com.lagradost.macos.models.SearchResultDto
import com.lagradost.macos.models.StreamLinkDto
import com.lagradost.macos.models.SubtitleDto

/**
 * Provider answers kept in memory, the least recently used out first: at most
 * [maxEntries], and at most [maxText] characters of text together, since an
 * extension decides how long its titles and addresses are. An answer over a
 * quarter of that isn't kept, or a few would push out all the others.
 *
 * Not thread-safe: callers synchronize on the cache.
 */
internal class AnswerCache<T : Any>(
    private val maxEntries: Int,
    private val maxText: Long = MAX_TEXT,
    private val textOf: (T) -> Long,
) {
    private class Entry<T>(val answer: T, val text: Long)

    private val entries = LinkedHashMap<String, Entry<T>>(16, 0.75f, true)

    /** Characters kept now, keys included. */
    var text = 0L
        private set

    operator fun get(key: String): T? = entries[key]?.answer

    operator fun set(key: String, answer: T) {
        remove(key)
        val added = key.length + textOf(answer)
        if (added > maxText / 4) return
        entries[key] = Entry(answer, added)
        text += added
        val oldest = entries.values.iterator()
        while (entries.size > maxEntries || text > maxText) {
            text -= oldest.next().text
            oldest.remove()
        }
    }

    fun remove(key: String) {
        entries.remove(key)?.let { text -= it.text }
    }

    fun removeAll(matches: (String) -> Boolean) = entries.keys.filter(matches).forEach(::remove)

    fun clear() {
        entries.clear()
        text = 0
    }

    companion object {
        const val MAX_TEXT = 16L * 1024 * 1024
    }
}

/** How much text the links and subtitles of one answer may hold: an extension decides how long each is. */
internal object AnswerText {
    const val MAX_LINK_CHARS = 512 * 1024
    const val MAX_ANSWER_CHARS = 4 * 1024 * 1024
}

/** Characters of all text in the link. */
internal fun StreamLinkDto.textLength(): Int =
    (length(url, name, source, type, extractorData, drm?.kid, drm?.key) + headers.textLength() + playlist.sumOf { length(it) } +
        audioTracks.sumOf { length(it.url, it.label, it.language) + it.headers.textLength() }).toInt()

/** Characters of all text in the subtitle. */
internal fun SubtitleDto.textLength(): Int = (length(url, language, label, mimeType) + headers.textLength()).toInt()

/** Characters of all text in the answer. */
internal fun LinksResponseDto.textLength(): Long =
    links.sumOf { it.textLength().toLong() } + subtitles.sumOf { it.textLength().toLong() } + skipped.sumOf { length(it.source, it.name) }

private fun length(vararg texts: String?): Long = texts.sumOf { (it?.length ?: 0).toLong() }

private fun Map<String, String>?.textLength(): Long = this?.entries?.sumOf { length(it.key, it.value) } ?: 0L

/** Characters of all text in the result. */
internal fun SearchResultDto.textLength(): Long =
    length(name, url, provider, providerId, type, posterUrl, quality, language) + posterHeaders.textLength()

/** Characters of all text on the page. */
internal fun DetailsDto.textLength(): Long =
    length(provider, providerId, url, name, type, posterUrl, backgroundPosterUrl, logoUrl, plot, contentRating, movieData, showStatus, uniqueUrl) +
        tags.sumOf { length(it) } +
        actors.sumOf { length(it.name, it.role, it.image, it.voiceActor, it.voiceActorImage) } +
        episodes.sumOf { length(it.data, it.name, it.posterUrl, it.description, it.audio) } +
        recommendations.orEmpty().sumOf { it.textLength() } +
        trailers.orEmpty().sumOf { length(it.url, it.referer) + it.headers.textLength() } +
        seasonNames.orEmpty().sumOf { length(it.name) } +
        syncIds.textLength() + posterHeaders.textLength()
