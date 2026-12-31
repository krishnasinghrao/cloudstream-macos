package com.lagradost.macos

import com.lagradost.cloudstream3.MainAPI
import com.lagradost.macos.models.OperationFailureDto
import com.lagradost.macos.worker.WorkerFailure
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import java.util.UUID

internal class OperationException(val failure: OperationFailureDto, cause: Throwable? = null) : RuntimeException(failure.publicMessage, cause)
internal class ProviderNoDataException : RuntimeException()
/** A non-success HTTP answer; [url] is the address that answered, when known. */
internal class RemoteHttpException(val status: Int, val url: String? = null) :
    java.io.IOException("HTTP $status" + (url?.let { " from $it" } ?: ""))
/**
 * A repository request that failed below HTTP (DNS, connect, TLS, reset), with
 * the address it was for, so the user-facing message can name the host and
 * the matching remedy. [cause] is the transport's own exception.
 */
internal class RepositoryNetworkException(val url: String, override val cause: java.io.IOException) :
    java.io.IOException(cause.message, cause)
/** Too many extension processes or routed extractions are busy to admit more work. */
internal class WorkerCapacityException : RuntimeException()

internal object OperationFailures {
    fun capture(provider: MainAPI?, operation: String, thrown: Throwable, elapsedMs: Long = 0): OperationException {
        if (thrown is OperationException) return thrown
        if (thrown is WorkerFailure && thrown.failure != null) return OperationException(thrown.failure.copy(
            installationId = provider?.sourcePlugin ?: thrown.failure.installationId,
            providerId = provider?.let(PluginBridge::providerId) ?: thrown.failure.providerId), thrown)
        if (thrown is CancellationException && thrown !is TimeoutCancellationException) throw thrown
        if (thrown is VirtualMachineError && thrown !is StackOverflowError) throw thrown
        val causes = generateSequence(thrown) { it.cause }.take(12).toList()
        val linkage = causes.filterIsInstance<LinkageError>().firstOrNull(::isHostLinkage)
        val missingPart = causes.firstNotNullOfOrNull { it as? MissingPartException }
        val remote = causes.filterIsInstance<RemoteHttpException>().firstOrNull()
        val code = when {
            causes.any { it is RejectedMediaResourceException } -> "rejected_media_resource"
            linkage != null -> linkageCode(linkage)
            missingPart != null -> "missing_host_member"
            causes.any { it is PluginBridge.UnsupportedExtensionException || it is NotImplementedError || TranslationGuard.isUntranslated(it) } -> "unsupported_capability"
            thrown is TimeoutCancellationException || (thrown is WorkerFailure && thrown.kind == WorkerFailure.Kind.TIMEOUT) -> "timeout"
            thrown is WorkerFailure && thrown.kind == WorkerFailure.Kind.CRASHED ->
                if (thrown.code == WorkerFailure.OUT_OF_MEMORY) "worker_out_of_memory" else "worker_terminated"
            thrown is ProviderNoDataException -> "provider_no_data"
            causes.any { it is WorkerCapacityException } -> "capacity"
            remote != null -> "remote_http_failure"
            causes.any(::isLocalStorageFailure) -> "worker_storage_error"
            else -> causes.firstOrNull { it is java.io.IOException }?.let(::networkCode) ?: "provider_failure"
        }
        val stage = when {
            operation.startsWith("getMainPage") -> "home"
            operation in setOf("load", "mapDetails") -> "details"
            operation == "loadLinks" -> "extraction"
            operation == "init" -> "initialization"
            else -> operation
        }
        // An extension may catch the failure of a part that was not converted; it then just finds nothing.
        val partMissing = causes.any(TranslationGuard::isUntranslated) ||
            (code == "provider_no_data" && operation in setOf("load", "loadLinks") &&
                PluginBridge.partsTooLarge(provider?.let(PluginBridge::ownerOf)?.unsupportedFeatures.orEmpty()).isNotEmpty())
        val message = if (partMissing) PART_MISSING_MESSAGE
            else if (causes.any { it.message == NEEDS_SCREEN_MESSAGE }) NEEDS_SCREEN_MESSAGE
            else messageFor(code, stage, remote?.status)
        val symbol = linkage?.let(::missingSymbol) ?: missingPart?.part?.take(240)
        val providerId = provider?.let(PluginBridge::providerId)
        return OperationException(OperationFailureDto(code, stage, UUID.randomUUID().toString(), message,
            retryable = isRetryable(code, remote?.status),
            installationId = provider?.sourcePlugin, providerId = providerId,
            redactedCause = symbol ?: (if (code == "tls_failure") tlsCause(causes) else null) ?: thrown.javaClass.simpleName.take(80),
            remoteStatus = remote?.status, elapsedMs = elapsedMs.coerceAtLeast(0),
            redactedDetail = if (linkage != null) null else redactedDetail(causes)), thrown)
    }

    /** What the user reads for [code]: always the engine's own words, whoever reported the failure. */
    private fun messageFor(code: String, stage: String, status: Int?): String = MESSAGES[code] ?: when (code) {
        "remote_http_failure" -> "The provider's server returned " + (status?.let { "HTTP $it." } ?: "an error.")
        else -> "The extension failed during $stage."
    }

    private fun isRetryable(code: String, status: Int?) = code in RETRYABLE || status != null && (status == 429 || status >= 500)

    /**
     * A failure as an extension's process reported it, which is the extension's
     * word: the sentence, the IDs and the shape are the engine's, and only a
     * known code and stage, the bounded cause and the redacted detail are taken
     * over.
     */
    fun fromWorker(raw: OperationFailureDto, installationId: String?, providerId: String?): OperationFailureDto {
        val code = raw.code.takeIf { it in MESSAGES || it in OTHER_CODES } ?: "provider_failure"
        val stage = raw.stage.takeIf { it in STAGES } ?: "this operation"
        val status = raw.remoteStatus?.takeIf { it in 100..599 }
        val skipped = if (code == "unsupported_sources") raw.redactedCause.orEmpty().split(',').filter { it in SKIP_REASONS }.toSet() else emptySet()
        return OperationFailureDto(code, stage,
            requestId = (runCatching { UUID.fromString(raw.requestId) }.getOrNull() ?: UUID.randomUUID()).toString(),
            publicMessage = when {
                raw.publicMessage == PART_MISSING_MESSAGE || raw.publicMessage == NEEDS_SCREEN_MESSAGE -> raw.publicMessage
                code == "unsupported_sources" -> unsupportedMessage(skipped)
                else -> messageFor(code, stage, status)
            },
            retryable = isRetryable(code, status), installationId = installationId, providerId = providerId,
            redactedCause = if (code == "unsupported_sources") skipped.sorted().joinToString(",")
                else raw.redactedCause?.let { plainLine(it.take(2_000), MAX_CAUSE_CHARS) },
            remoteStatus = status, elapsedMs = raw.elapsedMs.coerceAtLeast(0),
            redactedDetail = raw.redactedDetail?.let { sanitizedLine(it.take(2_000), MAX_DETAIL_CHARS) })
    }

    /**
     * The first message down the cause chain, for diagnosing a broken
     * extension: credentials, URL queries and websites removed as in the
     * engine log ([DiagnosticsExport.redactLogText]), control characters
     * dropped, one line, bounded. Null when no cause has a message.
     */
    internal fun redactedDetail(causes: List<Throwable>): String? {
        val message = causes.firstNotNullOfOrNull { it.message?.takeIf(String::isNotBlank) } ?: return null
        return sanitizedLine(message.take(2_000), MAX_DETAIL_CHARS)
    }

    /** [text] redacted like a log line, on one line, without control characters, at most [limit] characters. */
    internal fun sanitizedLine(text: String, limit: Int): String? = plainLine(DiagnosticsExport.redactLogText(text), limit)

    /** [text] on one line, without control characters, at most [limit] characters; null when nothing is left. */
    internal fun plainLine(text: String, limit: Int): String? =
        text.map { if (it == '\n' || it == '\r' || it == '\t') ' ' else it }
            .filter { !it.isISOControl() && Character.getType(it) != Character.FORMAT.toInt() }
            .joinToString("").trim().take(limit).ifEmpty { null }

    private const val MAX_DETAIL_CHARS = 300
    private const val MAX_CAUSE_CHARS = 240
    internal const val NEEDS_SCREEN_MESSAGE =
        "This extension needs an Android screen while it starts, which the Mac doesn't have. Try another extension."
    private const val PART_MISSING_MESSAGE =
        "Part of this extension is too large to convert for the Mac, so it can't do everything it does on Android. Try another provider."

    /**
     * What a TLS failure was, for logs and diagnostics, never the
     * host: the classes from the TLS exception down its causes, the alert the
     * server sent ("Received fatal alert: handshake_failure"), and the kind
     * of failure when JSSE's message names one (as [ExtensionErrors] reads it
     * for repositories). Only class names, a lowercase alert token and fixed
     * words leave here.
     */
    internal fun tlsCause(causes: List<Throwable>): String? {
        val start = causes.indexOfFirst { it is javax.net.ssl.SSLException }.takeIf { it >= 0 } ?: return null
        val chain = causes.drop(start).take(4)
        val text = chain.joinToString(" ") { it.message.orEmpty() }
        val alert = Regex("""Received fatal alert: ([a-z_]{1,40})(?!\S)""").find(text)?.groupValues?.get(1)
        val kind = when {
            text.contains("Unsupported or unrecognized SSL message", true) || text.contains("plaintext connection", true) -> "plaintext"
            chain.any { it is javax.net.ssl.SSLPeerUnverifiedException } || text.contains("No subject alternative", true) ||
                text.contains("No name matching", true) -> "hostname_mismatch"
            chain.any { it is java.security.cert.CertificateException || it is java.security.cert.CertPathValidatorException } ||
                text.contains("PKIX path", true) -> "untrusted_certificate"
            text.contains("terminated the handshake", true) || text.contains("peer shut down", true) -> "closed_by_peer"
            text.contains("No appropriate protocol", true) || text.contains("protocol version", true) -> "no_common_protocol"
            else -> null
        }
        val classes = chain.joinToString("<") { it.javaClass.simpleName.ifEmpty { it.javaClass.name.substringAfterLast('.') }.take(60) }
        return listOfNotNull(classes, alert?.let { "alert=$it" }, kind?.let { "kind=$it" }).joinToString("; ").take(240)
    }

    /**
     * The provider answered, but only with links the Mac app cannot play
     * (torrent or protected by DRM it cannot decrypt). Not a provider bug and
     * not retryable: say what was offered instead of "no data".
     */
    fun unsupportedSources(provider: MainAPI?, skipped: List<com.lagradost.macos.models.SkippedLinkDto>): OperationFailureDto {
        val reasons = skipped.map { it.reason }.toSet()
        if (reasons == setOf("invalid")) {
            // Only malformed links: the provider's bug, reported as before.
            return capture(provider, "loadLinks", RejectedMediaResourceException("url")).failure
        }
        return OperationFailureDto("unsupported_sources", "extraction", UUID.randomUUID().toString(),
            unsupportedMessage(reasons), retryable = false,
            installationId = provider?.sourcePlugin, providerId = provider?.let(PluginBridge::providerId),
            redactedCause = reasons.sorted().joinToString(","), remoteStatus = null, elapsedMs = 0)
    }

    private fun unsupportedMessage(reasons: Set<String>): String {
        val what = when {
            reasons == setOf("torrent") -> "torrent sources, which aren't supported on Mac"
            reasons == setOf("drm") -> "DRM-protected sources, which can't be played on Mac"
            reasons == setOf("torrent", "drm") -> "torrent or DRM-protected sources, which aren't supported on Mac"
            else -> "sources the Mac app can't play"
        }
        return "This provider only offered $what."
    }

    /**
     * A call during which the site's name didn't resolve reports a
     * DNS failure, whatever the extension made of it (an extension that
     * catches the error returns no data). An HTTP answer, a timeout or an
     * incompatible extension keeps its own code; the cause stays for
     * diagnostics.
     */
    fun unresolved(failure: OperationFailureDto): OperationFailureDto =
        if (failure.code !in UNRESOLVED_OVERRIDES) failure
        else failure.copy(code = "dns_failure", publicMessage = DNS_FAILURE_MESSAGE, retryable = true, remoteStatus = null)

    private val UNRESOLVED_OVERRIDES = setOf("provider_no_data", "provider_failure", "network_failure")
    private val SKIP_REASONS = setOf("torrent", "drm", "invalid")
    private const val DNS_FAILURE_MESSAGE = "The provider's site address couldn't be found. The site may be down, or blocked by your DNS; try another DNS server in Settings ▸ Network, or a VPN."

    /** The engine was quitting and stopped the extension itself: that says nothing about the provider. */
    fun stoppedByQuitting(failure: OperationFailureDto): Boolean =
        // The code first: only the control plane sees it, and a worker has no pool to ask.
        failure.code == "worker_terminated" && com.lagradost.macos.worker.WorkerPool.isShuttingDown

    fun status(failure: OperationFailureDto): Int = when (failure.code) {
        in INCOMPATIBLE, "unsupported_capability", "rejected_media_resource", "unsupported_sources" -> 422
        "timeout" -> 504
        "worker_terminated", "worker_out_of_memory", "capacity", "worker_storage_error" -> 503
        "provider_no_data" -> 404
        else -> 502
    }

    /** Codes that mean the extension's code does not fit this host (formerly one `runtime_incompatibility`). */
    val INCOMPATIBLE = setOf("missing_host_class", "missing_host_member", "translation_rejected", "host_abi_mismatch")
    private val RETRYABLE = setOf("timeout", "worker_terminated", "worker_out_of_memory", "capacity", "worker_storage_error", "network_failure",
        "dns_failure", "network_timeout", "connection_refused", "connection_reset")

    private val MESSAGES = mapOf(
        "rejected_media_resource" to "The provider returned an unsupported or invalid media resource.",
        "missing_host_class" to "This extension needs part of Android or the CloudStream app that the Mac version does not provide.",
        "missing_host_member" to "This extension calls a function the Mac version of CloudStream does not provide.",
        "translation_rejected" to "This extension's code could not be converted to run on Mac.",
        "host_abi_mismatch" to "This extension was built against a different version of the CloudStream API.",
        "unsupported_capability" to "This extension requires a capability that is unavailable for this operation.",
        "timeout" to "The extension did not finish this operation in time.",
        "worker_terminated" to "The extension process stopped while handling this operation.",
        "worker_out_of_memory" to "The extension ran out of memory while handling this operation.",
        "provider_no_data" to "The provider returned no data for this operation.",
        "capacity" to "Too many extensions are busy right now. Try again shortly.",
        "dns_failure" to DNS_FAILURE_MESSAGE,
        "tls_failure" to "A secure connection to the provider's server could not be established. The site's certificate may be invalid, or your network may be blocking it; try another DNS server in Settings ▸ Network, or a VPN.",
        "network_timeout" to "The provider's server did not respond in time.",
        "connection_refused" to "The provider's server refused the connection. The site may be down.",
        "connection_reset" to "The connection to the provider's server was cut off. The site may be blocking this network; a VPN may help.",
        "network_failure" to "The provider could not connect to its server.",
        "worker_storage_error" to "The extension's files on this Mac were missing or could not be read. Try again.",
    )
    /** Known codes whose sentence depends on more than the code. */
    private val OTHER_CODES = setOf("provider_failure", "remote_http_failure", "unsupported_sources")
    /** What [capture] calls a stage, the worker's own requests included. */
    private val STAGES = setOf("search", "home", "details", "extraction", "initialization", "links", "extract", "init",
        "verify", "configure", "prefs_get", "prefs_set", "network", "http_cache_clear")

    /**
     * Linkage errors that describe this host's API surface. An extension's own
     * static initializer failing ([ExceptionInInitializerError], or the later
     * "Could not initialize class" [NoClassDefFoundError]) is the extension's
     * bug, not a missing host type, so it is classified by its cause instead.
     */
    private fun isHostLinkage(error: LinkageError): Boolean =
        error !is ExceptionInInitializerError &&
            !(error is NoClassDefFoundError && error.message?.startsWith("Could not initialize class") == true)

    /**
     * The class or member a linkage error says is missing. The messages can
     * hold URLs or user data, so only the identifier leaves here, bounded.
     * Java names a missing field alone ("BOARD"), so the code that read it is
     * added, and a missing method after its return type
     * ("'java.lang.String a.B.c(int)'"), so the name before the bracket counts.
     */
    internal fun missingSymbol(error: LinkageError): String? {
        val message = error.message ?: return null
        val symbol = when {
            error is NoSuchFieldError && FIELD_NAME.matches(message) -> "field $message" + error.stackTrace.firstOrNull()
                ?.let { "${it.className}.${it.methodName}" }?.takeIf(READER_NAME::matches)?.let { " read in $it" }.orEmpty()
            error is NoSuchMethodError -> CALLED_METHOD.find(message)?.groupValues?.get(1)
            else -> null
        }
        return (symbol ?: QUALIFIED_NAME.find(message)?.value)?.take(240)
    }

    private val FIELD_NAME = Regex("[A-Za-z_$][A-Za-z0-9_$]*")
    private val READER_NAME = Regex("[A-Za-z0-9_$.<>-]+")
    private val CALLED_METHOD = Regex("""([A-Za-z_$][A-Za-z0-9_$]*(?:[./][A-Za-z_$][A-Za-z0-9_$-]*)*\.(?:<init>|[A-Za-z_$][A-Za-z0-9_$-]*))\(""")
    private val QUALIFIED_NAME = Regex("[A-Za-z_$][A-Za-z0-9_$]*(?:[./][A-Za-z_$][A-Za-z0-9_$-]*)+")

    internal fun linkageCode(error: LinkageError): String = when (error) {
        is NoClassDefFoundError -> "missing_host_class"
        is NoSuchMethodError, is NoSuchFieldError, is AbstractMethodError -> "missing_host_member"
        // dex2jar output the verifier refuses, or a malformed/too-new class file.
        is VerifyError, is ClassFormatError -> "translation_rejected"
        else -> "host_abi_mismatch"
    }

    /**
     * A local file that is missing or unreadable (e.g. a worker home removed
     * under a running operation) is not a network failure, though both are
     * IOExceptions. `java.net.URL` also reports an HTTP 404 as
     * [java.io.FileNotFoundException], with the address as its message: that
     * one stays remote.
     */
    internal fun isLocalStorageFailure(error: Throwable): Boolean = when (error) {
        is java.nio.file.FileSystemException -> true
        is java.io.FileNotFoundException -> error.message?.let { Regex("^[a-zA-Z][a-zA-Z0-9+.-]*://").containsMatchIn(it) } != true
        else -> false
    }

    private fun networkCode(error: Throwable): String = when (error) {
        is java.net.UnknownHostException -> "dns_failure"
        is javax.net.ssl.SSLException -> "tls_failure"
        is java.net.SocketTimeoutException -> "network_timeout"
        is java.net.ConnectException -> if (error.message?.contains("timed out", ignoreCase = true) == true) "network_timeout" else "connection_refused"
        is java.net.SocketException -> if (error.message?.contains("reset", ignoreCase = true) == true) "connection_reset" else "network_failure"
        is java.io.InterruptedIOException -> if (error.message == "timeout") "network_timeout" else "network_failure"
        else -> "network_failure"
    }
}

internal object OperationBudget {
    const val DEFAULT_MS = 120_000L
    const val WORKER_MARGIN_MS = 2_000L
    fun forHint(hint: Long?): Long = (hint ?: DEFAULT_MS).coerceIn(5_000L, 480_000L)

    /**
     * A search's budget when the extension names none. Results stream in as
     * each extension answers, but one that never answers held a search slot
     * and the search's end for two minutes; extensions that need longer
     * still say so themselves.
     */
    const val SEARCH_DEFAULT_MS = 20_000L

    fun forSearch(hint: Long?): Long = forHint(hint ?: SEARCH_DEFAULT_MS)
}
