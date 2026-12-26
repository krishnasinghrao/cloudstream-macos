package android.view

import android.content.Context

/**
 * Inert Android `android.view.View` with its common listener interfaces.
 * Extensions reference these from settings screens and click handlers, some
 * of them reachable at load time; macOS never presents Android UI, so a view
 * here only keeps what it is given. The types must exist so the extension
 * links. Descriptors follow API 35.
 */
open class View(private val context: Context?) {
    private var visibility = VISIBLE
    private var enabled = true
    private var clickListener: OnClickListener? = null
    private var longClickListener: OnLongClickListener? = null
    private var focusListener: OnFocusChangeListener? = null
    private var layoutParams: ViewGroup.LayoutParams? = null
    private val padding = IntArray(4)

    open fun getContext(): Context? = context
    open fun getResources(): android.content.res.Resources? = context?.getResources()

    private val main by lazy { android.os.Handler(android.os.Looper.getMainLooper()) }
    private var tag: Any? = null
    private val tags = HashMap<Int, Any?>()
    /** Work a view is given runs on the main looper, as on Android, although the view is on no screen. */
    open fun post(action: Runnable): Boolean = main.post(action)
    open fun postDelayed(action: Runnable, delayMillis: Long): Boolean = main.postDelayed(action, delayMillis)
    open fun removeCallbacks(action: Runnable?): Boolean = true.also { if (action != null) main.removeCallbacks(action) }
    open fun getHandler(): android.os.Handler? = main
    open fun getTag(): Any? = tag
    open fun setTag(tag: Any?) { this.tag = tag }
    open fun getTag(key: Int): Any? = tags[key]
    open fun setTag(key: Int, tag: Any?) { tags[key] = tag }
    open fun getVisibility(): Int = visibility
    open fun setVisibility(visibility: Int) { this.visibility = visibility }
    open fun isEnabled(): Boolean = enabled
    open fun setEnabled(enabled: Boolean) { this.enabled = enabled }
    open fun setOnClickListener(l: OnClickListener?) { clickListener = l }
    open fun setOnLongClickListener(l: OnLongClickListener?) { longClickListener = l }
    open fun setOnFocusChangeListener(l: OnFocusChangeListener?) { focusListener = l }
    open fun hasOnClickListeners(): Boolean = clickListener != null
    /** Calls the click listener, as Android does; false when there is none. */
    open fun performClick(): Boolean = clickListener?.let { it.onClick(this); true } ?: false
    open fun performLongClick(): Boolean = longClickListener?.onLongClick(this) ?: false
    open fun getLayoutParams(): ViewGroup.LayoutParams? = layoutParams
    /** Android refuses null layout parameters. */
    open fun setLayoutParams(params: ViewGroup.LayoutParams?) {
        layoutParams = requireNotNull(params) { "Layout parameters cannot be null" }
    }
    open fun setPadding(left: Int, top: Int, right: Int, bottom: Int) {
        padding[0] = left; padding[1] = top; padding[2] = right; padding[3] = bottom
    }
    open fun getPaddingLeft(): Int = padding[0]
    open fun getPaddingTop(): Int = padding[1]
    open fun getPaddingRight(): Int = padding[2]
    open fun getPaddingBottom(): Int = padding[3]

    fun interface OnClickListener {
        fun onClick(v: View?)
    }

    fun interface OnLongClickListener {
        fun onLongClick(v: View?): Boolean
    }

    fun interface OnFocusChangeListener {
        fun onFocusChange(v: View?, hasFocus: Boolean)
    }

    companion object {
        const val VISIBLE: Int = 0
        const val INVISIBLE: Int = 4
        const val GONE: Int = 8
    }
}
