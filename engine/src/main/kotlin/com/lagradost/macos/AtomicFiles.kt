package com.lagradost.macos

import java.io.File
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.channels.FileLock
import java.nio.channels.OverlappingFileLockException
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import java.nio.file.StandardOpenOption.*
import java.nio.file.attribute.BasicFileAttributes
import java.nio.file.attribute.PosixFilePermissions

/** The new file may or may not have taken its place, or may not survive a power cut. */
internal class UncertainCommitException(cause: Exception) : IOException(cause.message, cause)

/** Publication on the destination filesystem; readers never see a partial file. */
internal object AtomicFiles {
    fun privateDirectory(path: Path) {
        Files.createDirectories(path)
        require(Files.isDirectory(path, NOFOLLOW_LINKS)) { "Expected a real directory: $path" }
        Files.setPosixFilePermissions(path, PosixFilePermissions.fromString("rwx------"))
    }

    /**
     * Any failure but an [UncertainCommitException] leaves the old file as it
     * was. The write waits for the drive (on macOS Java's `force` is
     * F_FULLFSYNC, a flush of the whole drive's cache), so that it survives a
     * power cut; one that isn't [durable] survives the end of the process,
     * which is enough for what can be made or set again.
     */
    fun write(path: Path, bytes: ByteArray, durable: Boolean = true) {
        // An interrupted thread's file channels close at the next write. A commit
        // is never abandoned halfway for that: the caller hears of it afterwards.
        val interrupted = Thread.interrupted()
        try { commit(path, bytes, durable) } finally { if (interrupted) Thread.currentThread().interrupt() }
    }

    private fun commit(path: Path, bytes: ByteArray, durable: Boolean) {
        privateDirectory(path.parent)
        require(!Files.isSymbolicLink(path)) { "Refusing symbolic-link destination: $path" }
        val temp = Files.createTempFile(path.parent, ".${path.fileName}-", ".tmp",
            PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------")))
        try {
            FileChannel.open(temp, WRITE).use { channel ->
                val buffer = ByteBuffer.wrap(bytes)
                while (buffer.hasRemaining()) channel.write(buffer)
                if (durable) channel.force(true)
            }
            // No non-atomic fallback: inability to publish safely is a failed operation.
            try {
                Files.move(temp, path, ATOMIC_MOVE, REPLACE_EXISTING)
                if (durable) FileChannel.open(path.parent, READ).use { it.force(true) }
            } catch (failure: Exception) {
                throw UncertainCommitException(failure)
            }
        } finally {
            Files.deleteIfExists(temp)
        }
    }
}

/**
 * Checks and deletions in folders an extension can write to. It may leave
 * symbolic links there that point at the user's files; `java.io.File` follows
 * them (`isDirectory`, `listFiles`, `deleteRecursively`), these never do.
 */
internal object SafeFiles {
    /** A folder itself, not a link to one. */
    fun isRealDirectory(file: File): Boolean = Files.isDirectory(file.toPath(), NOFOLLOW_LINKS)

    /** Removes whatever stands where a folder is expected (a link itself, never its target); true when something was removed. */
    fun dropUnlessRealDirectory(file: File): Boolean {
        val path = file.toPath()
        if (!Files.exists(path, NOFOLLOW_LINKS) || Files.isDirectory(path, NOFOLLOW_LINKS)) return false
        return Files.deleteIfExists(path)
    }

    /** Bytes in [file] and everything below it, links as links; the highest number when it can't be read. */
    fun size(file: File): Long = runCatching {
        Files.walk(file.toPath()).use { entries ->
            entries.mapToLong { runCatching { Files.readAttributes(it, BasicFileAttributes::class.java, NOFOLLOW_LINKS).size() }.getOrDefault(0L) }.sum()
        }
    }.getOrDefault(Long.MAX_VALUE)

    /** Deletes [file] and everything below it, links as links. False when something could not be deleted; the rest still is. */
    fun deleteTree(file: File): Boolean {
        val root = file.toPath()
        if (!Files.exists(root, NOFOLLOW_LINKS)) return true
        var complete = true
        fun delete(path: Path) {
            try { Files.deleteIfExists(path) } catch (_: IOException) { complete = false }
        }
        try {
            Files.walkFileTree(root, object : SimpleFileVisitor<Path>() {
                override fun visitFile(entry: Path, attrs: BasicFileAttributes): FileVisitResult {
                    delete(entry)
                    return FileVisitResult.CONTINUE
                }

                // A folder that can't be read may still be empty, and one that is gone needs nothing.
                override fun visitFileFailed(entry: Path, exc: IOException): FileVisitResult {
                    delete(entry)
                    return FileVisitResult.CONTINUE
                }

                override fun postVisitDirectory(dir: Path, exc: IOException?): FileVisitResult {
                    delete(dir)
                    return FileVisitResult.CONTINUE
                }
            })
        } catch (_: IOException) {
            complete = false
        }
        return complete
    }
}

/** OS lock lives as long as the process's channel, including abnormal termination. */
internal class DataRootLock private constructor(
    private val channel: FileChannel,
    private val lock: FileLock,
) : AutoCloseable {
    override fun close() { try { lock.release() } finally { channel.close() } }

    companion object {
        /** EX_TEMPFAIL; mirrored by DaemonSupervisor.dataRootInUseStatus. */
        const val IN_USE_EXIT_STATUS = 75

        fun acquire(root: Path): DataRootLock {
            AtomicFiles.privateDirectory(root)
            val path = root.resolve("daemon.lock")
            require(!Files.isSymbolicLink(path)) { "Refusing symbolic-link lock file" }
            val channel = FileChannel.open(path, CREATE, WRITE, NOFOLLOW_LINKS)
            try {
                Files.setPosixFilePermissions(path, PosixFilePermissions.fromString("rw-------"))
                val lock = try { channel.tryLock() } catch (_: OverlappingFileLockException) { null }
                checkNotNull(lock) { "Another daemon owns this data root" }
                // The owner's pid, so the app can identify an orphaned engine
                // that still holds the lock after its app went away.
                channel.truncate(0)
                channel.write(ByteBuffer.wrap("${ProcessHandle.current().pid()}\n".toByteArray()), 0)
                channel.force(false)
                return DataRootLock(channel, lock)
            } catch (failure: Throwable) {
                channel.close()
                throw failure
            }
        }
    }
}
