package android.content

import android.net.Uri
import java.io.File
import java.io.FileNotFoundException
import java.io.InputStream
import java.io.OutputStream

/**
 * Android's ContentResolver. No other app shares content with an extension on
 * the Mac, so an address of a content provider finds none, with Android's own
 * answers for that; `file:` addresses open the file, within what the
 * extension's sandbox allows. Descriptors follow API 35.
 */
open class ContentResolver(internal val context: Context?) {
    /** Android too answers null when no provider is there. */
    fun query(@Suppress("UNUSED_PARAMETER") uri: Uri, @Suppress("UNUSED_PARAMETER") projection: Array<String>?,
        @Suppress("UNUSED_PARAMETER") selection: String?, @Suppress("UNUSED_PARAMETER") selectionArgs: Array<String>?,
        @Suppress("UNUSED_PARAMETER") sortOrder: String?): android.database.Cursor? = null
    fun getType(@Suppress("UNUSED_PARAMETER") url: Uri): String? = null

    @Throws(FileNotFoundException::class)
    fun openInputStream(uri: Uri): InputStream? = file(uri).inputStream()
    @Throws(FileNotFoundException::class)
    fun openOutputStream(uri: Uri): OutputStream? = openOutputStream(uri, "w")
    @Throws(FileNotFoundException::class)
    fun openOutputStream(uri: Uri, mode: String): OutputStream? = java.io.FileOutputStream(file(uri), "a" in mode)

    private fun file(uri: Uri): File =
        if (uri.getScheme() == "file") File(uri.getPath().orEmpty()) else throw FileNotFoundException("No content provider: ${uri.getScheme()}")
}
