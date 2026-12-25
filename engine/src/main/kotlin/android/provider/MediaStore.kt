package android.provider

import android.net.Uri

/** Addresses of Android's media library. The Mac has no such library, so a query for them finds nothing. */
class MediaStore private constructor() {
    class Video private constructor() {
        class Media private constructor() {
            companion object {
                @JvmField val EXTERNAL_CONTENT_URI: Uri = Uri.parse("content://media/external/video/media")
                @JvmField val INTERNAL_CONTENT_URI: Uri = Uri.parse("content://media/internal/video/media")
            }
        }
    }
}
