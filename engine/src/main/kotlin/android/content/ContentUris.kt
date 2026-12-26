package android.content

import android.net.Uri

/** Android's helper for content addresses that end in a number. */
class ContentUris {
    companion object {
        @JvmStatic fun withAppendedId(contentUri: Uri, id: Long): Uri = contentUri.buildUpon().appendPath(id.toString()).build()
        @JvmStatic fun parseId(contentUri: Uri): Long = contentUri.getLastPathSegment()?.toLong() ?: -1L
    }
}
