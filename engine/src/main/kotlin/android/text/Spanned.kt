package android.text

/** Text with styles. The Mac shows none of an extension's own text views, so only the text is kept. */
interface Spanned : CharSequence {
    fun <T> getSpans(start: Int, end: Int, type: Class<T>): Array<T>
    fun getSpanStart(tag: Any?): Int
    fun getSpanEnd(tag: Any?): Int
    fun getSpanFlags(tag: Any?): Int
    fun nextSpanTransition(start: Int, limit: Int, type: Class<*>?): Int
}

interface Spannable : Spanned {
    fun setSpan(what: Any?, start: Int, end: Int, flags: Int)
    fun removeSpan(what: Any?)
}

interface Editable : Spannable, Appendable {
    fun replace(start: Int, end: Int, text: CharSequence): Editable
    fun replace(start: Int, end: Int, source: CharSequence, from: Int, to: Int): Editable
    fun insert(where: Int, text: CharSequence): Editable
    fun insert(where: Int, text: CharSequence, start: Int, end: Int): Editable
    fun delete(start: Int, end: Int): Editable
    override fun append(text: CharSequence?): Editable
    override fun append(text: CharSequence?, start: Int, end: Int): Editable
    override fun append(text: Char): Editable
    fun clear()
    fun clearSpans()
}

abstract class SpannableStringInternal internal constructor(private val text: CharSequence) : CharSequence {
    override val length: Int get() = text.length
    override fun get(index: Int): Char = text[index]
    override fun toString(): String = text.toString()
    override fun equals(other: Any?): Boolean = other is Spanned && other.toString() == toString()
    override fun hashCode(): Int = toString().hashCode()
    @Suppress("UNCHECKED_CAST")
    fun <T> getSpans(start: Int, end: Int, type: Class<T>): Array<T> = java.lang.reflect.Array.newInstance(type, 0) as Array<T>
    fun getSpanStart(tag: Any?): Int = -1
    fun getSpanEnd(tag: Any?): Int = -1
    fun getSpanFlags(tag: Any?): Int = 0
    fun nextSpanTransition(start: Int, limit: Int, type: Class<*>?): Int = limit
}

class SpannedString(source: CharSequence) : SpannableStringInternal(source.toString()), Spanned {
    override fun subSequence(startIndex: Int, endIndex: Int): CharSequence = SpannedString(toString().substring(startIndex, endIndex))
    companion object { @JvmStatic fun valueOf(source: CharSequence): SpannedString = source as? SpannedString ?: SpannedString(source) }
}

open class SpannableString(source: CharSequence) : SpannableStringInternal(source.toString()), Spannable {
    override fun subSequence(startIndex: Int, endIndex: Int): CharSequence = SpannableString(toString().substring(startIndex, endIndex))
    override fun setSpan(what: Any?, start: Int, end: Int, flags: Int) = Unit
    override fun removeSpan(what: Any?) = Unit
    companion object { @JvmStatic fun valueOf(source: CharSequence): SpannableString = source as? SpannableString ?: SpannableString(source) }
}

open class SpannableStringBuilder private constructor(private val text: StringBuilder) : SpannableStringInternal(text), Editable {
    constructor() : this(StringBuilder())
    constructor(text: CharSequence) : this(StringBuilder(text))
    constructor(text: CharSequence, start: Int, end: Int) : this(StringBuilder().append(text, start, end))

    override fun subSequence(startIndex: Int, endIndex: Int): CharSequence = SpannableStringBuilder(text, startIndex, endIndex)
    override fun setSpan(what: Any?, start: Int, end: Int, flags: Int) = Unit
    override fun removeSpan(what: Any?) = Unit
    override fun clearSpans() = Unit
    override fun clear() = text.setLength(0)
    override fun replace(start: Int, end: Int, text: CharSequence): SpannableStringBuilder = apply { this.text.replace(start, end, text.toString()) }
    override fun replace(start: Int, end: Int, source: CharSequence, from: Int, to: Int): SpannableStringBuilder =
        replace(start, end, source.subSequence(from, to))
    override fun insert(where: Int, text: CharSequence): SpannableStringBuilder = replace(where, where, text)
    override fun insert(where: Int, text: CharSequence, start: Int, end: Int): SpannableStringBuilder = replace(where, where, text, start, end)
    override fun delete(start: Int, end: Int): SpannableStringBuilder = replace(start, end, "")
    override fun append(text: CharSequence?): SpannableStringBuilder = apply { this.text.append(text) }
    override fun append(text: CharSequence?, start: Int, end: Int): SpannableStringBuilder = apply { this.text.append(text, start, end) }
    override fun append(text: Char): SpannableStringBuilder = apply { this.text.append(text) }
    open fun append(text: CharSequence?, what: Any?, flags: Int): SpannableStringBuilder = append(text)
    companion object { @JvmStatic fun valueOf(source: CharSequence): SpannableStringBuilder = source as? SpannableStringBuilder ?: SpannableStringBuilder(source) }
}
