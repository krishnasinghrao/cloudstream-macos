package android.os

import java.io.File

/** Space on the volume that holds a path, or on the Mac's own for a path of Android's that isn't here. */
open class StatFs(path: String) {
    private var file = volume(path)

    private fun volume(path: String): File = generateSequence(File(path).absoluteFile) { it.parentFile }.first { it.exists() }

    open fun restat(path: String) { file = volume(path) }
    open fun getBlockSizeLong(): Long = BLOCK
    open fun getBlockCountLong(): Long = file.totalSpace / BLOCK
    open fun getFreeBlocksLong(): Long = file.freeSpace / BLOCK
    open fun getAvailableBlocksLong(): Long = file.usableSpace / BLOCK
    open fun getTotalBytes(): Long = file.totalSpace
    open fun getFreeBytes(): Long = file.freeSpace
    open fun getAvailableBytes(): Long = file.usableSpace

    private companion object { const val BLOCK = 4096L }
}
