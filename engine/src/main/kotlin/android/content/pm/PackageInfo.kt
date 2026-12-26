package android.content.pm

/** Android's PackageInfo, with the fields extensions read. Descriptors follow API 35. */
open class PackageInfo {
    @JvmField var packageName: String? = null
    @JvmField var versionName: String? = null
    @JvmField var versionCode: Int = 0
    @JvmField var applicationInfo: ApplicationInfo? = null
    @JvmField var firstInstallTime: Long = 0
    @JvmField var lastUpdateTime: Long = 0
    @JvmField var requestedPermissions: Array<String>? = null

    open fun getLongVersionCode(): Long = versionCode.toLong()
    open fun setLongVersionCode(longVersionCode: Long) { versionCode = longVersionCode.toInt() }
}

/** Which app answers an intent. None does on the Mac, so there is never one ([PackageManager.queryIntentActivities]). */
open class ResolveInfo {
    @JvmField var activityInfo: ActivityInfo? = null
}

open class ActivityInfo {
    @JvmField var packageName: String? = null
    @JvmField var name: String? = null
}
