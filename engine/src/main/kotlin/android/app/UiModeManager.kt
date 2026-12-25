package android.app

/**
 * Android's UiModeManager, which extensions ask whether they run on a TV. A
 * Mac is an ordinary device: not a TV, a car or a watch. Values follow
 * `android.content.res.Configuration`.
 */
open class UiModeManager internal constructor() {
    open fun getCurrentModeType(): Int = UI_MODE_TYPE_NORMAL
    open fun getNightMode(): Int = MODE_NIGHT_AUTO

    companion object {
        const val MODE_NIGHT_AUTO: Int = 0
        const val MODE_NIGHT_NO: Int = 1
        const val MODE_NIGHT_YES: Int = 2
        private const val UI_MODE_TYPE_NORMAL: Int = 1
    }
}
