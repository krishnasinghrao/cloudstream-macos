package android.os

/**
 * Android's Build identity, describing this Mac truthfully rather than
 * inventing an Android device (plan RT-14).
 */
object Build {
    @JvmField val BRAND: String = "Apple"
    @JvmField val MANUFACTURER: String = "Apple"
    @JvmField val MODEL: String = "Mac"
    @JvmField val DEVICE: String = "mac"
    @JvmField val PRODUCT: String = "macOS"

    /**
     * The Android version whose API the host types follow (API 35), not the
     * Mac's own. Extensions compare [SDK_INT] to choose between Android's
     * newer classes, which are Java's own (`java.time`, `java.util.Base64`),
     * and older ones that may not exist here.
     */
    object VERSION {
        @JvmField val SDK_INT: Int = 35
        @JvmField val SDK: String = "35"
        @JvmField val RELEASE: String = "15"
        @JvmField val RELEASE_OR_CODENAME: String = "15"
        @JvmField val CODENAME: String = "REL"
        @JvmField val INCREMENTAL: String = ""
        @JvmField val PREVIEW_SDK_INT: Int = 0
        @JvmField val SECURITY_PATCH: String = ""
    }

    /** Compilers copy these numbers into the extension; only a lookup by name needs the class. */
    object VERSION_CODES {
        const val LOLLIPOP: Int = 21
        const val LOLLIPOP_MR1: Int = 22
        const val M: Int = 23
        const val N: Int = 24
        const val N_MR1: Int = 25
        const val O: Int = 26
        const val O_MR1: Int = 27
        const val P: Int = 28
        const val Q: Int = 29
        const val R: Int = 30
        const val S: Int = 31
        const val S_V2: Int = 32
        const val TIRAMISU: Int = 33
        const val UPSIDE_DOWN_CAKE: Int = 34
        const val VANILLA_ICE_CREAM: Int = 35
    }
}
