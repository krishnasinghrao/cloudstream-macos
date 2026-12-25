package android.graphics

/**
 * Android's packed ARGB color arithmetic. Extensions keep the colors of their
 * settings screens in fields that are set while they load. Nothing is drawn:
 * these are the numbers Android computes.
 */
open class Color {
    companion object {
        const val BLACK: Int = 0xFF000000.toInt()
        const val DKGRAY: Int = 0xFF444444.toInt()
        const val GRAY: Int = 0xFF888888.toInt()
        const val LTGRAY: Int = 0xFFCCCCCC.toInt()
        const val WHITE: Int = 0xFFFFFFFF.toInt()
        const val RED: Int = 0xFFFF0000.toInt()
        const val GREEN: Int = 0xFF00FF00.toInt()
        const val BLUE: Int = 0xFF0000FF.toInt()
        const val YELLOW: Int = 0xFFFFFF00.toInt()
        const val CYAN: Int = 0xFF00FFFF.toInt()
        const val MAGENTA: Int = 0xFFFF00FF.toInt()
        const val TRANSPARENT: Int = 0

        private val names = mapOf(
            "black" to BLACK, "darkgray" to DKGRAY, "gray" to GRAY, "lightgray" to LTGRAY, "white" to WHITE, "red" to RED,
            "green" to GREEN, "blue" to BLUE, "yellow" to YELLOW, "cyan" to CYAN, "magenta" to MAGENTA, "aqua" to CYAN,
            "fuchsia" to MAGENTA, "darkgrey" to DKGRAY, "grey" to GRAY, "lightgrey" to LTGRAY, "lime" to GREEN,
            "maroon" to 0xFF800000.toInt(), "navy" to 0xFF000080.toInt(), "olive" to 0xFF808000.toInt(),
            "purple" to 0xFF800080.toInt(), "silver" to 0xFFC0C0C0.toInt(), "teal" to 0xFF008080.toInt(),
        )

        @JvmStatic fun alpha(color: Int): Int = color ushr 24
        @JvmStatic fun red(color: Int): Int = color shr 16 and 0xFF
        @JvmStatic fun green(color: Int): Int = color shr 8 and 0xFF
        @JvmStatic fun blue(color: Int): Int = color and 0xFF

        @JvmStatic fun rgb(red: Int, green: Int, blue: Int): Int = argb(0xFF, red, green, blue)
        @JvmStatic fun rgb(red: Float, green: Float, blue: Float): Int = argb(1f, red, green, blue)
        @JvmStatic fun argb(alpha: Int, red: Int, green: Int, blue: Int): Int =
            (alpha shl 24) or (red shl 16) or (green shl 8) or blue
        @JvmStatic fun argb(alpha: Float, red: Float, green: Float, blue: Float): Int {
            fun part(value: Float) = (value * 255f + 0.5f).toInt()
            return argb(part(alpha), part(red), part(green), part(blue))
        }

        /** `#RRGGBB`, `#AARRGGBB` or one of Android's color names. */
        @JvmStatic fun parseColor(colorString: String): Int {
            if (!colorString.startsWith("#")) {
                return names[colorString.lowercase(java.util.Locale.ROOT)] ?: throw IllegalArgumentException("Unknown color")
            }
            val value = colorString.substring(1).toLong(16)
            return when (colorString.length) {
                7 -> (value or 0xFF000000).toInt()
                9 -> value.toInt()
                else -> throw IllegalArgumentException("Unknown color")
            }
        }
    }
}
