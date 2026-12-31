package com.lagradost.macos

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardOpenOption.APPEND
import java.nio.file.StandardOpenOption.CREATE
import java.nio.file.StandardOpenOption.WRITE
import java.nio.file.attribute.PosixFilePermissions
import java.time.Instant

/**
 * Append-only record of security-relevant extension events (repository
 * add/remove/sync/consent/trust, install/update/rollback/uninstall,
 * enable/disable, revoke/quarantine), kept far longer than the engine's log,
 * which gets each of them too. Values are identifiers and digests only, never
 * credentials or cookies.
 */
object AuditLog {
    private const val MAX_BYTES = 4L * 1024 * 1024
    private val lock = Any()
    private val file: File get() = File(CloudDirs.stateDir, "audit.log")
    private val rotated: File get() = File(CloudDirs.stateDir, "audit.log.1")

    fun record(event: String, fields: Map<String, Any?> = emptyMap(), actor: String = "user") = synchronized(lock) {
        DaemonLog.info(event, fields.filterValues { it != null } + ("actor" to actor))
        try {
            AtomicFiles.privateDirectory(file.parentFile.toPath())
            if (file.exists() && file.length() > MAX_BYTES) {
                Files.move(file.toPath(), rotated.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING)
            }
            val entry = JsonObject(buildMap {
                put("at", JsonPrimitive(Instant.now().toString()))
                put("event", JsonPrimitive(event))
                put("actor", JsonPrimitive(actor))
                fields.forEach { (key, value) -> if (value != null) put(key, JsonPrimitive(value.toString())) }
            })
            val path = file.toPath()
            val created = !Files.exists(path)
            Files.write(path, "$entry\n".toByteArray(Charsets.UTF_8), CREATE, WRITE, APPEND)
            if (created) Files.setPosixFilePermissions(path, PosixFilePermissions.fromString("rw-------"))
        } catch (failure: Exception) {
            DaemonLog.error("audit.write_failed", mapOf("event" to event, "error" to failure.javaClass.simpleName))
        }
    }

    /** Newest entries first, bounded. */
    fun recent(limit: Int = 200): List<String> = synchronized(lock) {
        (readLines(rotated) + readLines(file)).takeLast(limit.coerceIn(1, 5_000)).reversed()
    }

    private fun readLines(target: File): List<String> =
        if (target.isFile) target.readLines(Charsets.UTF_8).filter { it.isNotBlank() } else emptyList()
}
