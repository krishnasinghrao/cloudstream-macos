package android.content.pm

import android.content.Intent

/**
 * Android's PackageManager as extensions query it. Extensions ask it about
 * their host app (its version, whether a feature such as a TV interface is
 * present) or about other apps (an external player). On macOS the only
 * package is the CloudStream host the extension runs in. Other packages are
 * absent, as on a device without them: lookups throw [NameNotFoundException],
 * launch intents are null, and no Android system feature is present.
 * Descriptors follow API 35.
 */
abstract class PackageManager {
    @Throws(NameNotFoundException::class)
    abstract fun getPackageInfo(packageName: String, flags: Int): PackageInfo
    @Throws(NameNotFoundException::class)
    abstract fun getApplicationInfo(packageName: String, flags: Int): ApplicationInfo
    abstract fun getInstalledPackages(flags: Int): List<PackageInfo>
    abstract fun getInstalledApplications(flags: Int): List<ApplicationInfo>
    abstract fun getLaunchIntentForPackage(packageName: String): Intent?
    abstract fun hasSystemFeature(featureName: String): Boolean
    abstract fun hasSystemFeature(featureName: String, version: Int): Boolean
    abstract fun getApplicationLabel(info: ApplicationInfo): CharSequence
    /** No other app can be asked, and no file is an Android package here. */
    open fun queryIntentActivities(@Suppress("UNUSED_PARAMETER") intent: Intent, @Suppress("UNUSED_PARAMETER") flags: Int): List<ResolveInfo> = emptyList()
    open fun resolveActivity(@Suppress("UNUSED_PARAMETER") intent: Intent, @Suppress("UNUSED_PARAMETER") flags: Int): ResolveInfo? = null
    open fun getPackageArchiveInfo(@Suppress("UNUSED_PARAMETER") archiveFilePath: String, @Suppress("UNUSED_PARAMETER") flags: Int): PackageInfo? = null
    abstract fun checkPermission(permName: String, packageName: String): Int

    open class NameNotFoundException : android.util.AndroidException {
        constructor() : super()
        constructor(name: String?) : super(name)
    }

    companion object {
        const val GET_ACTIVITIES: Int = 0x00000001
        const val GET_SIGNATURES: Int = 0x00000040
        const val GET_META_DATA: Int = 0x00000080
        const val MATCH_DEFAULT_ONLY: Int = 0x00010000
        const val PERMISSION_GRANTED: Int = 0
        const val PERMISSION_DENIED: Int = -1
        const val FEATURE_LEANBACK: String = "android.software.leanback"
        const val FEATURE_TOUCHSCREEN: String = "android.hardware.touchscreen"
    }
}

/**
 * The PackageManager a host [android.content.Context] returns. It knows one
 * package, the context's own, reported with the extension's own data
 * directory as Context.getApplicationInfo describes it.
 */
internal class HostPackageManager(private val context: android.content.Context) : PackageManager() {
    private fun isHost(packageName: String?) = packageName == context.getPackageName()

    override fun getPackageInfo(packageName: String, flags: Int): PackageInfo {
        if (!isHost(packageName)) throw NameNotFoundException(packageName)
        return PackageInfo().also {
            it.packageName = packageName
            it.versionName = HOST_VERSION_NAME
            it.versionCode = HOST_VERSION_CODE
            it.applicationInfo = context.getApplicationInfo()
        }
    }

    override fun getApplicationInfo(packageName: String, flags: Int): ApplicationInfo {
        if (!isHost(packageName)) throw NameNotFoundException(packageName)
        return context.getApplicationInfo()
    }

    override fun getInstalledPackages(flags: Int): List<PackageInfo> = listOf(getPackageInfo(context.getPackageName(), flags))
    override fun getInstalledApplications(flags: Int): List<ApplicationInfo> = listOf(context.getApplicationInfo())
    override fun getLaunchIntentForPackage(packageName: String): Intent? = null
    override fun hasSystemFeature(featureName: String): Boolean = false
    override fun hasSystemFeature(featureName: String, version: Int): Boolean = false
    override fun getApplicationLabel(info: ApplicationInfo): CharSequence = if (isHost(info.packageName)) "CloudStream" else info.packageName.orEmpty()
    override fun checkPermission(permName: String, packageName: String): Int = PERMISSION_DENIED

    companion object {
        /**
         * The upstream CloudStream release whose extension behaviour this engine
         * follows, the one library/ is brought up to (docs/Maintenance.md). Android version codes aren't
         * comparable across builds, so none is claimed.
         */
        const val HOST_VERSION_NAME: String = "4.9.1"
        const val HOST_VERSION_CODE: Int = 0
    }
}
