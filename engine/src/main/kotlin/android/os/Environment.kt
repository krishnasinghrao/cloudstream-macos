package android.os

import java.io.File

/**
 * Android's shared storage. The Mac has none for an extension: it reads as
 * not mounted, and its folders keep Android's usual paths, which don't exist
 * here. An extension's own files are in the folders its Context gives.
 */
open class Environment {
    companion object {
        const val MEDIA_MOUNTED: String = "mounted"
        const val MEDIA_REMOVED: String = "removed"
        @JvmField var DIRECTORY_DOWNLOADS: String = "Download"
        @JvmField var DIRECTORY_DOCUMENTS: String = "Documents"
        @JvmField var DIRECTORY_MOVIES: String = "Movies"
        @JvmField var DIRECTORY_MUSIC: String = "Music"
        @JvmField var DIRECTORY_PICTURES: String = "Pictures"
        @JvmField var DIRECTORY_DCIM: String = "DCIM"
        private val storage = File("/storage/emulated/0")

        @JvmStatic fun getExternalStorageState(): String = MEDIA_REMOVED
        @JvmStatic fun getExternalStorageState(@Suppress("UNUSED_PARAMETER") path: File?): String = MEDIA_REMOVED
        @JvmStatic fun getExternalStorageDirectory(): File = storage
        @JvmStatic fun getDataDirectory(): File = File("/data")
        @JvmStatic fun getExternalStoragePublicDirectory(type: String?): File = File(storage, type.orEmpty())
        @JvmStatic fun isExternalStorageManager(): Boolean = false
        @JvmStatic fun isExternalStorageRemovable(): Boolean = false
        @JvmStatic fun isExternalStorageEmulated(): Boolean = true
    }
}
