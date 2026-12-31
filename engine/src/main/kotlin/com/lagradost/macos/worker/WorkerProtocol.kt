package com.lagradost.macos.worker

import com.lagradost.macos.DaemonState
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException

/**
 * Control plane ⇄ worker protocol (ADR-0016): length-prefixed JSON frames on
 * the worker's stdin/stdout, multiplexed by request ID. Control-plane request
 * IDs are positive; worker-initiated requests (`solve`, nested `extract`) use
 * negative IDs.
 */
@Serializable
internal data class Frame(
    val id: Long,
    val type: String,
    val payload: JsonElement = JsonNull,
    /** Set on `error` frames. */
    val error: String? = null,
    /** Machine-readable error kind on `error` frames (e.g. `unsupported`). */
    val code: String? = null,
    val failure: com.lagradost.macos.models.OperationFailureDto? = null,
    val protocolVersion: Int = 2,
)

internal object FrameCodec {
    /** An answer past this fails its own call: the side that made it refuses to send it. */
    const val MAX_FRAME_BYTES = 8 * 1024 * 1024
    /**
     * Values one frame may hold. Decoded, each costs some hundred bytes, so a
     * few megabytes of tiny ones could exhaust the engine's heap and end it
     * for every extension. The largest answer the engine accepts (20,000
     * episodes) has about 300,000.
     */
    const val MAX_FRAME_VALUES = 500_000
    /**
     * A challenge, extraction or page request may be this large; an honest one
     * (an address, a few patterns, a script) is far below, and so is a WebView
     * request that carries neither a page nor a script. The engine holds up
     * to [WorkerClient.MAX_WORKER_REQUESTS] of them while they wait their turn.
     */
    const val MAX_REQUEST_BYTES = 256 * 1024
    /** Values such a request, or any WebView request, may hold: more is padding, or patterns no page needs. */
    const val MAX_REQUEST_VALUES = 4_000
    private val SMALL_REQUESTS = setOf(Op.SOLVE, Op.EXTRACT, Op.MEDIA)
    /** The WebView requests that carry a page or a script. */
    private val WEBVIEW_CONTENT = setOf("load", "eval")
    val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    fun encode(frame: Frame): ByteArray {
        val bytes = json.encodeToString(Frame.serializer(), frame).toByteArray(Charsets.UTF_8)
        require(bytes.size <= MAX_FRAME_BYTES) { "Frame exceeds ${MAX_FRAME_BYTES} bytes" }
        requireRequestSize(frame, bytes.size, requireDecodable(bytes))
        return bytes
    }

    private fun requireRequestSize(frame: Frame, size: Int, values: Int) {
        val small = frame.type in SMALL_REQUESTS
        if (!small && frame.type != Op.WEBVIEW) return
        require(values <= MAX_REQUEST_VALUES) { "Request holds more than $MAX_REQUEST_VALUES values" }
        if (size <= MAX_REQUEST_BYTES) return
        val op = ((frame.payload as? JsonObject)?.get("op") as? JsonPrimitive)?.content
        require(!small && op in WEBVIEW_CONTENT) { "Request exceeds $MAX_REQUEST_BYTES bytes" }
    }

    /** How many values the frame holds; throws when they are too many to decode. */
    private fun requireDecodable(bytes: ByteArray): Int = valueCount(bytes).also {
        require(it <= MAX_FRAME_VALUES) { "Frame holds more than $MAX_FRAME_VALUES values" }
    }

    /** How many values the JSON text [bytes] holds, near enough, without decoding it: one per comma and opening bracket outside strings. */
    internal fun valueCount(bytes: ByteArray): Int {
        var count = 0
        var inString = false
        var index = 0
        while (index < bytes.size) {
            when (bytes[index].toInt().toChar()) {
                '"' -> inString = !inString
                '\\' -> if (inString) index++ // the escaped character is never the closing quote
                ',', '[', '{' -> if (!inString) count++
                else -> {}
            }
            index++
        }
        return count
    }

    /** Callers serialize writes on [out]. */
    fun write(out: DataOutputStream, frame: Frame) = write(out, encode(frame))

    /**
     * Marks the start of every frame. 0xFE never occurs in UTF-8 text, so
     * output that reaches the pipe outside the protocol (a JVM message, a
     * native library writing to fd 1) can never look like a frame start and
     * is skipped instead of being read as a length.
     */
    val MAGIC = byteArrayOf(0xFE.toByte(), 0xC5.toByte(), 0x33, 0x46)

    fun write(out: DataOutputStream, bytes: ByteArray) {
        out.write(MAGIC)
        out.writeInt(bytes.size)
        out.write(bytes)
        out.flush()
    }

    /**
     * Returns null at end of stream; throws on a malformed or oversized frame.
     * Bytes before a frame's [MAGIC] are discarded and their count reported
     * to [onSkipped]; damage after the marker is still a protocol error.
     */
    fun read(input: DataInputStream, onSkipped: (Long) -> Unit = {}): Frame? {
        if (!synchronize(input, onSkipped)) return null
        val size = input.readInt()
        require(size in 0..MAX_FRAME_BYTES) { "Invalid frame length $size" }
        val bytes = ByteArray(size)
        input.readFully(bytes)
        val values = requireDecodable(bytes)
        return json.decodeFromString(Frame.serializer(), bytes.toString(Charsets.UTF_8)).also {
            require(it.protocolVersion == 2) { "Incompatible worker protocol" }
            requireRequestSize(it, size, values)
        }
    }

    /** Consumes input through the next [MAGIC]; false at end of stream. */
    private fun synchronize(input: DataInputStream, onSkipped: (Long) -> Unit): Boolean {
        var matched = 0
        var skipped = 0L
        try {
            while (matched < MAGIC.size) {
                val value = input.read()
                if (value < 0) {
                    skipped += matched
                    return false
                }
                if (value.toByte() == MAGIC[matched]) {
                    matched++
                } else {
                    // The marker's first byte occurs only once in it, so a
                    // mismatch restarts the match at this byte.
                    skipped += matched
                    matched = if (value.toByte() == MAGIC[0]) 1 else 0
                    if (matched == 0) skipped++
                }
            }
            return true
        } catch (_: EOFException) {
            return false
        } finally {
            if (skipped > 0) onSkipped(skipped)
        }
    }
}

/** Frame types. */
internal object Op {
    const val INIT = "init"
    const val SEARCH = "search"
    const val HOME = "home"
    const val DETAILS = "details"
    const val LINKS = "links"
    const val EXTRACT = "extract"
    const val VERIFY = "verify"
    const val CONFIGURE = "configure"
    /** Read / edit the extension's own preferences. */
    const val PREFS_GET = "prefs_get"
    const val PREFS_SET = "prefs_set"
    const val NETWORK = "network"
    /** Empties the worker's HTTP cache; answers the cache's limit in bytes. */
    const val HTTP_CACHE_CLEAR = "http_cache_clear"
    const val CANCEL = "cancel"
    const val SHUTDOWN = "shutdown"
    const val SOLVE = "solve"
    /** Worker-initiated WebViewResolver page load. */
    const val MEDIA = "resolve_media"
    /** Worker-initiated operation on an extension-created WebView. */
    const val WEBVIEW = "webview"
    const val RESULT = "result"
    const val EVENT = "event"
    const val ERROR = "error"
}

/** Metadata the control plane needs to present and route a provider without running it. */
@Serializable
data class ProviderDescriptor(
    val name: String,
    val mainUrl: String,
    val lang: String = "en",
    val supportedTypes: List<String> = emptyList(),
    val hasMainPage: Boolean = false,
    val hasQuickSearch: Boolean = false,
    val vpnStatus: String = "None",
    val canBeOverridden: Boolean = true,
    val searchTimeoutMs: Long? = null,
    val loadTimeoutMs: Long? = null,
    val loadLinksTimeoutMs: Long? = null,
    val mainPageTimeoutMs: Long? = null,
)

/** An extractor an extension registered; lets the control plane route hosts to it without running it. */
@Serializable
data class ExtractorDescriptor(
    val name: String,
    val mainUrl: String,
    val requiresReferer: Boolean = false,
)

@Serializable
internal data class ProviderConfig(val url: String? = null, val credentials: String? = null)

@Serializable
internal data class InitRequest(
    val record: DaemonState.InstalledExtension,
    val artifactPath: String,
    /** Reuse a cached translation only when it matches these digests. */
    val reuseTranslation: Boolean,
    val network: DaemonState.NetworkSettings,
    /** Provider name → clone-site URL / credentials to apply after load. */
    val providerConfig: Map<String, ProviderConfig> = emptyMap(),
    /** The engine's egress proxy: the worker's only route to the network. */
    val egress: EgressSettings? = null,
)

@Serializable
internal data class InitResult(
    val providers: List<ProviderDescriptor>,
    val extractorCount: Int,
    val jarHashes: List<String>,
    val unsupportedFeatures: List<String> = emptyList(),
    val compatibility: com.lagradost.macos.CapabilityReport? = null,
    val extractors: List<ExtractorDescriptor> = emptyList(),
    /**
     * Where the worker's own start went, in ms (for the log): `boot`, from
     * the process starting to INIT arriving (the JVM and the worker's own
     * classes); `network`, its network setup; `load`, verifying, translating
     * and loading the extension.
     */
    val phasesMs: Map<String, Long> = emptyMap(),
)

/** A line for the engine's log: an `event` frame that belongs to no call (id 0). */
@Serializable
internal data class WorkerLogLine(val event: String, val fields: Map<String, String?> = emptyMap()) {
    companion object {
        /** The only ones a worker may write: what an extension lacks here, how a passed site check went, a translation made again. */
        val EVENTS = setOf("extension.missing_part", "solve.retry", "solve.clearance_rejected", "plugin.jar_rebuilt")
        private val FIELDS = setOf("part", "artifact")
        fun fields(line: WorkerLogLine): Map<String, String?> = line.fields.filterKeys { it in FIELDS }.mapValues { it.value?.take(200) }
    }
}

@Serializable internal data class SearchRequest(val provider: String, val query: String)
@Serializable internal data class HomeRequest(val provider: String, val page: Int)
@Serializable internal data class DetailsRequest(val provider: String, val url: String)
@Serializable internal data class LinksRequest(val provider: String, val data: String, val refresh: Boolean = false, val budgetMs: Long? = null)
/**
 * Runs extractors on one URL. For routed extraction [visited] holds the
 * installations already on the route, [hops] its depth and [budgetMs] the time
 * left; the control plane re-checks all three.
 */
@Serializable
internal data class ExtractRequest(
    val url: String,
    val referer: String? = null,
    val visited: List<String> = emptyList(),
    val hops: Int = 0,
    val budgetMs: Long? = null,
    /** Only an extractor that names the address's own host may answer; none is no failure. */
    val exactOnly: Boolean = false,
)
@Serializable internal data class VerifyRequest(val provider: String, val data: String)
@Serializable internal data class ConfigureRequest(val provider: String, val url: String? = null, val credentials: String? = null,
    /** Removes the live credential; a null [credentials] alone means unchanged. */
    val clearCredentials: Boolean = false)
@Serializable internal data class CancelRequest(val target: Long)
@Serializable internal data class SolveRequest(val targetUrl: String, val userAgent: String? = null)
@Serializable internal data class SolveResult(val cookies: String? = null)

/** One streamed link or subtitle for a `links` request. */
@Serializable
internal data class LinkEvent(
    val link: com.lagradost.macos.models.StreamLinkDto? = null,
    val subtitle: com.lagradost.macos.models.SubtitleDto? = null,
)

@Serializable
internal data class SearchResponsePayload(val results: List<com.lagradost.macos.models.SearchResultDto>? = null, val error: String? = null,
    val failure: com.lagradost.macos.models.OperationFailureDto? = null)

@Serializable
internal data class DetailsResponsePayload(val details: com.lagradost.macos.models.DetailsDto? = null)
