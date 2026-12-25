package android.os

/** Android's process calls. An extension can't end the engine's process or change its priority: those do nothing. */
open class Process {
    companion object {
        const val THREAD_PRIORITY_BACKGROUND: Int = 10

        @JvmStatic fun myPid(): Int = ProcessHandle.current().pid().toInt()
        @JvmStatic fun myTid(): Int = Thread.currentThread().id.toInt()
        /** The first ID Android gives an app. */
        @JvmStatic fun myUid(): Int = 10_000
        @JvmStatic fun is64Bit(): Boolean = true
        @JvmStatic fun setThreadPriority(@Suppress("UNUSED_PARAMETER") priority: Int) {}
        @JvmStatic fun setThreadPriority(@Suppress("UNUSED_PARAMETER") tid: Int, @Suppress("UNUSED_PARAMETER") priority: Int) {}
        @JvmStatic fun killProcess(@Suppress("UNUSED_PARAMETER") pid: Int) = com.lagradost.macos.DaemonLog.info("android.kill_process_ignored", emptyMap())
    }
}
