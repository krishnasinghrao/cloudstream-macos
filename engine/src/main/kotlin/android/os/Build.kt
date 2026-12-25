package android.os

/**
 * Android's Build identity, describing this Mac truthfully rather than
 * inventing an Android device. Every field Android declares is here: reading
 * one that isn't stops the extension with a NoSuchFieldError, often while it
 * loads. What a Mac has no value for is [UNKNOWN], as on Android.
 */
object Build {
    const val UNKNOWN: String = "unknown"
    @JvmField val BRAND: String = "Apple"
    @JvmField val MANUFACTURER: String = "Apple"
    @JvmField val MODEL: String = "Mac"
    @JvmField val DEVICE: String = "mac"
    @JvmField val PRODUCT: String = "macOS"
    @JvmField val BOARD: String = "mac"
    @JvmField val HARDWARE: String = "mac"
    @JvmField val ID: String = "REL"
    @JvmField val DISPLAY: String = ID
    @JvmField val TYPE: String = "user"
    @JvmField val TAGS: String = "release-keys"
    /** Android's form: brand/product/device:release/id/incremental:type/tags. */
    @JvmField val FINGERPRINT: String = "$BRAND/$PRODUCT/$DEVICE:15/$ID/0:$TYPE/$TAGS"
    @JvmField val BOOTLOADER: String = UNKNOWN
    @JvmField val HOST: String = UNKNOWN
    @JvmField val USER: String = UNKNOWN
    @JvmField val TIME: Long = 0
    @JvmField val SOC_MANUFACTURER: String = "Apple"
    @JvmField val SOC_MODEL: String = UNKNOWN
    @JvmField val SKU: String = UNKNOWN
    @JvmField val ODM_SKU: String = UNKNOWN
    @Deprecated("Android deprecated the field") @JvmField val RADIO: String = UNKNOWN
    @Deprecated("Android deprecated the field") @JvmField val SERIAL: String = UNKNOWN

    /** This engine's processor, under Android's names. */
    @JvmField val SUPPORTED_64_BIT_ABIS: Array<String> =
        arrayOf(if (System.getProperty("os.arch") in setOf("aarch64", "arm64")) "arm64-v8a" else "x86_64")
    @JvmField val SUPPORTED_32_BIT_ABIS: Array<String> = emptyArray()
    @JvmField val SUPPORTED_ABIS: Array<String> = SUPPORTED_64_BIT_ABIS.clone()
    @Deprecated("Android deprecated the field") @JvmField val CPU_ABI: String = SUPPORTED_ABIS[0]
    @Deprecated("Android deprecated the field") @JvmField val CPU_ABI2: String = ""

    /** Never this Mac's serial number: Android gives it to system apps only. */
    @JvmStatic fun getSerial(): String = UNKNOWN
    @JvmStatic fun getRadioVersion(): String? = null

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
