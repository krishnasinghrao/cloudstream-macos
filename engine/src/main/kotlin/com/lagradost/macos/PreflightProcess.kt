package com.lagradost.macos

import com.lagradost.macos.models.ExtensionPreflightDto
import com.lagradost.macos.worker.WorkerLauncher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.PrintStream
import java.nio.file.Files
import java.util.concurrent.TimeUnit

/**
 * Runs the static `.cs3` preflight ([ExtensionPreflight]) in a short-lived
 * JVM of its own (`daemon.jar --preflight`), never in the engine.
 *
 * Translating DEX takes several times the archive's size in memory, and the
 * engine runs with a small heap that exits on OutOfMemoryError, so one large
 * file checked in-process could stop playback, search and downloads. The
 * preflight process gets its own heap, the worker sandbox with no network
 * and no file access beyond its own temporary home, a wall-clock limit, and
 * runs one at a time. The engine reads the file (path, type and size
 * checks) and hands the bytes over on standard input; the process answers
 * one JSON line on standard output.
 */
internal object PreflightProcess {
    const val HEAP_MB = 512
    const val TIMEOUT_MS = 40_000L
    private const val MAX_OUTPUT_BYTES = 4 * 1024 * 1024
    private val gate = Semaphore(1)
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    @Serializable
    internal data class Outcome(val report: ExtensionPreflightDto? = null, val error: String? = null)

    suspend fun inspect(
        rawPath: String,
        launcher: () -> WorkerLauncher = { WorkerLauncher(heapMb = HEAP_MB, network = false) },
        timeoutMs: Long = TIMEOUT_MS,
    ): ExtensionPreflightDto = gate.withPermit {
        val bytes = withContext(Dispatchers.IO) { ExtensionPreflight.readFile(rawPath) }
        runInterruptible(Dispatchers.IO) { run(bytes, launcher(), timeoutMs) }
    }

    internal fun run(bytes: ByteArray, launcher: WorkerLauncher, timeoutMs: Long): ExtensionPreflightDto {
        val home = Files.createTempDirectory("cs-preflight-").toFile()
        try {
            File(home, "tmp").mkdirs()
            // The sandbox profile names one readable artifact; the bytes arrive on stdin instead.
            val command = launcher.command(home, File(home, "input.cs3"), HEAP_MB, entry = "--preflight", runsExtensionCode = false)
            val process = ProcessBuilder(command).directory(launcher.workingDirectory(home)).apply {
                environment().clear()
                environment().putAll(launcher.environment(home))
                redirectError(ProcessBuilder.Redirect.DISCARD)
            }.start()
            try {
                val writer = Thread {
                    runCatching { process.outputStream.use { it.write(bytes) } }
                }.apply { isDaemon = true; name = "cs-preflight-stdin"; start() }
                val output = ByteArrayOutputStream()
                val reader = Thread {
                    runCatching {
                        process.inputStream.use { input ->
                            val buffer = ByteArray(64 * 1024)
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                if (output.size() + count > MAX_OUTPUT_BYTES) { process.destroyForcibly(); break }
                                output.write(buffer, 0, count)
                            }
                        }
                    }
                }.apply { isDaemon = true; name = "cs-preflight-stdout"; start() }
                if (!process.waitFor(timeoutMs, TimeUnit.MILLISECONDS)) {
                    process.destroyForcibly()
                    throw IllegalArgumentException(
                        "Checking the extension took longer than ${timeoutMs / 1_000} seconds, so it was stopped. The file is too large or too complex to check."
                    )
                }
                reader.join(5_000)
                writer.join(1_000)
                return decode(output.toByteArray(), process.exitValue())
            } finally {
                if (process.isAlive) process.destroyForcibly()
            }
        } finally {
            home.deleteRecursively()
        }
    }

    internal fun decode(output: ByteArray, exitCode: Int): ExtensionPreflightDto {
        val line = output.toString(Charsets.UTF_8).lineSequence().map { it.trim() }.lastOrNull { it.startsWith("{") }
        val outcome = line?.let { runCatching { json.decodeFromString<Outcome>(it) }.getOrNull() }
        outcome?.report?.let { return it }
        outcome?.error?.let { throw IllegalArgumentException(it) }
        if (exitCode == OUT_OF_MEMORY_EXIT) {
            throw IllegalArgumentException("The extension is too large to check on this Mac.")
        }
        throw RuntimeException("The extension check stopped unexpectedly (exit code $exitCode).")
    }

    /** HotSpot's exit status after `-XX:+ExitOnOutOfMemoryError`. */
    private const val OUT_OF_MEMORY_EXIT = 3

    /**
     * `daemon.jar --preflight`: reads one archive from [input], writes one
     * [Outcome] line to [output] and returns the exit status. Anything else
     * the libraries print goes to standard error, never into the answer.
     */
    fun childMain(input: InputStream = System.`in`, output: PrintStream = System.out): Int {
        System.setOut(System.err)
        val outcome = try {
            val bytes = input.readNBytes(RepositoryTransport.MAX_ARTIFACT_BYTES + 1)
            require(bytes.size <= RepositoryTransport.MAX_ARTIFACT_BYTES) { "The file is larger than 32 MiB." }
            Outcome(report = ExtensionPreflight.inspectBytes(bytes))
        } catch (failure: IllegalArgumentException) {
            // Our own refusals; their messages name limits, never file contents.
            Outcome(error = ExtensionPreflight.bounded(failure.message ?: ExtensionPreflight.NOT_AN_ARCHIVE))
        } catch (failure: Exception) {
            // A translator's message can quote the archive, so it stays out.
            Outcome(error = "The extension's code could not be read (${failure.javaClass.simpleName}).")
        }
        output.println(json.encodeToString(outcome))
        output.flush()
        return 0
    }
}
