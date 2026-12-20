package android.graphics

import android.content.res.AssetManager
import java.io.File

/**
 * Inert Android `android.graphics.Typeface`. Extensions keep typefaces in
 * fields of their settings screens, often set when the plugin class loads.
 * macOS never draws Android text, so a typeface here only remembers its
 * family and style. Descriptors follow API 35.
 */
open class Typeface private constructor(private val family: String?, private val style: Int) {
    open fun getStyle(): Int = style
    open fun getWeight(): Int = if (isBold()) 700 else 400
    fun isBold(): Boolean = style and BOLD != 0
    fun isItalic(): Boolean = style and ITALIC != 0

    override fun equals(other: Any?): Boolean = other is Typeface && other.family == family && other.style == style
    override fun hashCode(): Int = (family?.hashCode() ?: 0) * 31 + style

    companion object {
        const val NORMAL: Int = 0
        const val BOLD: Int = 1
        const val ITALIC: Int = 2
        const val BOLD_ITALIC: Int = 3

        @JvmField val DEFAULT: Typeface = Typeface(null, NORMAL)
        @JvmField val DEFAULT_BOLD: Typeface = Typeface(null, BOLD)
        @JvmField val SANS_SERIF: Typeface = Typeface("sans-serif", NORMAL)
        @JvmField val SERIF: Typeface = Typeface("serif", NORMAL)
        @JvmField val MONOSPACE: Typeface = Typeface("monospace", NORMAL)

        @JvmStatic fun create(familyName: String?, style: Int): Typeface = Typeface(familyName, style and BOLD_ITALIC)
        @JvmStatic fun create(family: Typeface?, style: Int): Typeface = Typeface(family?.family, style and BOLD_ITALIC)
        @JvmStatic fun create(family: Typeface?, weight: Int, italic: Boolean): Typeface =
            Typeface(family?.family, (if (weight >= 600) BOLD else NORMAL) or (if (italic) ITALIC else NORMAL))
        @JvmStatic fun defaultFromStyle(style: Int): Typeface = when (style and BOLD_ITALIC) {
            BOLD -> DEFAULT_BOLD
            NORMAL -> DEFAULT
            else -> Typeface(null, style and BOLD_ITALIC)
        }
        /** No font file is read: the name stands in for the family. */
        @JvmStatic fun createFromAsset(mgr: AssetManager?, path: String?): Typeface = Typeface(path, NORMAL)
        @JvmStatic fun createFromFile(file: File?): Typeface = Typeface(file?.name, NORMAL)
        @JvmStatic fun createFromFile(path: String?): Typeface = Typeface(path?.substringAfterLast('/'), NORMAL)
    }
}
