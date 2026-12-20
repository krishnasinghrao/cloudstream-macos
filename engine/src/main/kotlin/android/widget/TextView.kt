package android.widget

import android.content.Context
import android.graphics.Typeface
import android.view.View

/**
 * Inert Android `android.widget.TextView`. Extensions create text views for
 * their settings screens, some of them while the plugin initializes. macOS
 * never shows Android UI, so a text view only keeps what it is given.
 * Descriptors follow API 35.
 */
open class TextView(context: Context?) : View(context) {
    private var currentText: CharSequence = ""
    private var currentHint: CharSequence? = null
    private var currentTypeface: Typeface? = null
    private var textColor: Int = 0xFF000000.toInt()
    private var textSize: Float = 14f
    private var currentGravity: Int = 0x800033 // Gravity.TOP or Gravity.START
    private var maxLines: Int = Int.MAX_VALUE
    private var selectable = false

    fun setText(text: CharSequence?) { currentText = text ?: "" }
    /** No Android string resources exist on macOS; Context.getString gives what the extension has. */
    fun setText(resid: Int) { currentText = getContext()?.getString(resid).orEmpty() }
    open fun getText(): CharSequence = currentText
    fun setHint(hint: CharSequence?) { currentHint = hint }
    fun setHint(resid: Int) { currentHint = getContext()?.getString(resid) }
    open fun getHint(): CharSequence? = currentHint

    open fun setTextColor(color: Int) { textColor = color }
    open fun getCurrentTextColor(): Int = textColor
    open fun setTextSize(size: Float) { textSize = size }
    open fun setTextSize(unit: Int, size: Float) { textSize = size }
    open fun getTextSize(): Float = textSize
    open fun setTypeface(tf: Typeface?) { currentTypeface = tf }
    open fun setTypeface(tf: Typeface?, style: Int) {
        currentTypeface = if (tf == null) Typeface.defaultFromStyle(style) else Typeface.create(tf, style)
    }
    open fun getTypeface(): Typeface = currentTypeface ?: Typeface.DEFAULT
    open fun setGravity(gravity: Int) { currentGravity = gravity }
    open fun getGravity(): Int = currentGravity
    open fun setMaxLines(maxLines: Int) { this.maxLines = maxLines }
    open fun getMaxLines(): Int = maxLines
    open fun setSingleLine() = setSingleLine(true)
    open fun setSingleLine(singleLine: Boolean) { maxLines = if (singleLine) 1 else Int.MAX_VALUE }
    open fun setTextIsSelectable(selectable: Boolean) { this.selectable = selectable }
    open fun isTextSelectable(): Boolean = selectable
}
