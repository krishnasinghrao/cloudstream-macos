package android.util

/** Android's DisplayMetrics, with the values of an ordinary Retina display. Nothing is laid out with them. */
open class DisplayMetrics {
    @JvmField var widthPixels: Int = 2560
    @JvmField var heightPixels: Int = 1600
    @JvmField var density: Float = 2f
    @JvmField var densityDpi: Int = 320
    @JvmField var scaledDensity: Float = 2f
    @JvmField var xdpi: Float = 320f
    @JvmField var ydpi: Float = 320f
}
