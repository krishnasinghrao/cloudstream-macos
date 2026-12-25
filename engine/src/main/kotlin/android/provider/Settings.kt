package android.provider

import android.content.ContentResolver
import java.io.File

/**
 * Android's settings tables. The Mac has none of them, so every setting is
 * unset, except the ID Android makes up for each app: [Secure.ANDROID_ID] is a
 * random number for one extension, kept with its data. It says nothing about
 * the Mac or the person, and removing the extension removes it.
 */
class Settings private constructor() {
    open class SettingNotFoundException(msg: String?) : android.util.AndroidException(msg)

    class Secure private constructor() {
        companion object {
            const val ANDROID_ID: String = "android_id"

            @JvmStatic fun getString(resolver: ContentResolver?, name: String?): String? =
                if (name == ANDROID_ID) resolver?.context?.let(::androidId) else null
            @JvmStatic fun getInt(@Suppress("UNUSED_PARAMETER") cr: ContentResolver?, @Suppress("UNUSED_PARAMETER") name: String?, def: Int): Int = def
            @JvmStatic fun getInt(@Suppress("UNUSED_PARAMETER") cr: ContentResolver?, name: String?): Int = throw SettingNotFoundException(name)

            @Synchronized private fun androidId(context: android.content.Context): String {
                val file = File(context.getNoBackupFilesDir(), "android_id")
                runCatching { file.readText() }.getOrNull()?.takeIf { it.matches(Regex("[0-9a-f]{16}")) }?.let { return it }
                return "%016x".format(java.security.SecureRandom().nextLong()).also { file.writeText(it) }
            }
        }
    }

    class Global private constructor() {
        companion object {
            @JvmStatic fun getString(@Suppress("UNUSED_PARAMETER") resolver: ContentResolver?, @Suppress("UNUSED_PARAMETER") name: String?): String? = null
            @JvmStatic fun getInt(@Suppress("UNUSED_PARAMETER") cr: ContentResolver?, @Suppress("UNUSED_PARAMETER") name: String?, def: Int): Int = def
            @JvmStatic fun getInt(@Suppress("UNUSED_PARAMETER") cr: ContentResolver?, name: String?): Int = throw SettingNotFoundException(name)
        }
    }

    class System private constructor() {
        companion object {
            @JvmStatic fun getString(@Suppress("UNUSED_PARAMETER") resolver: ContentResolver?, @Suppress("UNUSED_PARAMETER") name: String?): String? = null
            @JvmStatic fun getInt(@Suppress("UNUSED_PARAMETER") cr: ContentResolver?, @Suppress("UNUSED_PARAMETER") name: String?, def: Int): Int = def
            @JvmStatic fun getInt(@Suppress("UNUSED_PARAMETER") cr: ContentResolver?, name: String?): Int = throw SettingNotFoundException(name)
        }
    }
}
