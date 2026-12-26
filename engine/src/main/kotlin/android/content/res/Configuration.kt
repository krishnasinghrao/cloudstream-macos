package android.content.res

/** Android's Configuration of an ordinary device in landscape: no TV, no car. */
open class Configuration() {
    @JvmField var orientation: Int = ORIENTATION_LANDSCAPE
    @JvmField var uiMode: Int = UI_MODE_TYPE_NORMAL
    @JvmField var screenLayout: Int = SCREENLAYOUT_SIZE_XLARGE
    @JvmField var screenWidthDp: Int = 1280
    @JvmField var screenHeightDp: Int = 800
    @JvmField var smallestScreenWidthDp: Int = 800
    @JvmField var densityDpi: Int = 320
    @JvmField var fontScale: Float = 1f
    @JvmField var touchscreen: Int = TOUCHSCREEN_NOTOUCH
    @JvmField var locale: java.util.Locale? = java.util.Locale.getDefault()

    constructor(o: Configuration) : this() {
        orientation = o.orientation; uiMode = o.uiMode; screenLayout = o.screenLayout; screenWidthDp = o.screenWidthDp
        screenHeightDp = o.screenHeightDp; smallestScreenWidthDp = o.smallestScreenWidthDp; densityDpi = o.densityDpi
        fontScale = o.fontScale; touchscreen = o.touchscreen; locale = o.locale
    }

    open fun setLocale(loc: java.util.Locale?) { locale = loc }

    companion object {
        const val ORIENTATION_LANDSCAPE: Int = 2
        const val UI_MODE_TYPE_NORMAL: Int = 1
        const val SCREENLAYOUT_SIZE_XLARGE: Int = 4
        const val TOUCHSCREEN_NOTOUCH: Int = 1
    }
}
