package com.lagradost.macos

import java.util.concurrent.ConcurrentHashMap

/** An extension called a part of Android or of the Android app that the Mac doesn't have, named by [part]. */
class MissingPartException internal constructor(val part: String) :
    UnsupportedOperationException("$part is not available on the Mac.")

/** Called by the code [StandIns] generates; public because that code runs in the extension's class loader. */
object MissingPart {
    private const val MAX_LOGGED = 64
    private val logged = ConcurrentHashMap.newKeySet<String>()

    /**
     * What a missing member that does real work throws. An extension that
     * expects such a call to fail can carry on, as on Android. A check of the
     * app's signature must not be able to: it gets the linkage error it would
     * get without a stand-in.
     */
    @JvmStatic fun failure(part: String): Throwable {
        if (logged.size < MAX_LOGGED && logged.add(part)) DaemonLog.warn("extension.missing_part", mapOf("part" to part))
        return if ((part.startsWith("android.content.pm.") || part.startsWith("androidx.core.content.pm."))) NoSuchMethodError("$part()") else MissingPartException(part)
    }
}
