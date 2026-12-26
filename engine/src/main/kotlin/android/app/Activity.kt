package android.app

import android.content.ContextWrapper

/**
 * Inert Android UI type. Extensions reference Activity in code paths that show
 * their own settings screens; macOS never presents Android UI, so those paths
 * are unreachable here. The type must exist so the extension's load() links.
 */
open class Activity : ContextWrapper(null) {
    fun runOnUiThread(action: Runnable) {
        val main = android.os.Looper.getMainLooper()
        if (android.os.Looper.myLooper() === main) action.run() else android.os.Handler(main).post(action)
    }
}
