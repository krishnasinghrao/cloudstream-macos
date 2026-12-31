package com.lagradost.macos

import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS

/**
 * Content-addressed storage below the installation model. Presence of a file
 * never authorizes execution; receipts do. Collection only removes blobs no
 * receipt, rollback generation or pending migration references.
 */
internal object ArtifactStore {
    /** Blobs younger than this may belong to an operation that has not committed yet. */
    private const val GRACE_MS = 10 * 60 * 1000L

    fun source(hash: String): File {
        require(RepositoryService.normalizedHash(hash) == hash) { "Invalid artifact digest" }
        return File(CloudDirs.cs3StoreDir, "$hash.cs3")
    }

    fun storedSources(): Map<String, Long> =
        (CloudDirs.cs3StoreDir.listFiles() ?: emptyArray()).mapNotNull { file ->
            val hash = file.name.removeSuffix(".cs3")
            if (!file.name.endsWith(".cs3") || RepositoryService.normalizedHash(hash) != hash) return@mapNotNull null
            if (!Files.isRegularFile(file.toPath(), NOFOLLOW_LINKS)) return@mapNotNull null
            hash to file.length()
        }.toMap()

    fun translationKey(sourceHash: String): String =
        ArtifactDigest.sha256("$sourceHash:${PluginBridge.TRANSLATION_PROFILE}".toByteArray())

    data class Collected(val sources: Int, val translations: Int, val proofs: Int)

    fun collect(state: DaemonState.PersistedState, proofs: InstallationProofStore, now: Long = System.currentTimeMillis()): Collected {
        val records = state.installations.values
        val keepSources = records.flatMap { listOfNotNull(it.artifactHash, it.previous?.artifactHash) }.toSet() +
            state.unmatchedLegacyArtifacts.map { it.artifactHash }
        val keepProofs = records.flatMap { listOfNotNull(it.proofHash, it.previous?.proofHash) }.toSet()
        val keepKeys = keepSources.map(::translationKey).toSet()
        fun old(file: File) = now - file.lastModified() > GRACE_MS

        var sources = 0
        (CloudDirs.cs3StoreDir.listFiles() ?: emptyArray()).forEach { file ->
            if (file.name.startsWith(".")) { if (old(file)) file.delete(); return@forEach }
            val hash = file.name.removeSuffix(".cs3")
            if (hash !in keepSources && old(file) && file.delete()) sources++
        }
        var translations = 0
        (CloudDirs.pluginCacheDir.listFiles() ?: emptyArray()).forEach { file ->
            val key = file.name.removeSuffix(".jar").substringBefore('_')
            // Includes JARs from older translation profiles and legacy <hash>.jar names.
            if (key !in keepKeys && old(file) && file.delete()) translations++
        }
        var removedProofs = 0
        proofs.storedHashes().forEach { hash ->
            val file = File(CloudDirs.stateDir, "installation-proofs/$hash.json")
            if (hash !in keepProofs && old(file)) { proofs.delete(hash); removedProofs++ }
        }
        return Collected(sources, translations, removedProofs)
    }
}
