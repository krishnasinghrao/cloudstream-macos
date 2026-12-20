package android.view

import android.content.Context

/**
 * Inert Android `android.view.ViewGroup` and its layout parameters.
 * Extensions build settings screens from groups of views, and some reach the
 * type while searching (a helper that takes a group, a cast). macOS never
 * lays out or draws Android views, so a group only keeps its children in
 * order. Descriptors follow API 35.
 */
abstract class ViewGroup(context: Context?) : View(context) {
    private val children = mutableListOf<View>()

    open fun addView(child: View?) = addView(child, -1)
    open fun addView(child: View?, index: Int) = addView(child, index, child?.getLayoutParams())
    open fun addView(child: View?, width: Int, height: Int) = addView(child, -1, LayoutParams(width, height))
    open fun addView(child: View?, params: LayoutParams?) = addView(child, -1, params)

    /** As on Android: a null child, a child added twice or an index past the end is refused; any negative index appends. */
    open fun addView(child: View?, index: Int, params: LayoutParams?) {
        requireNotNull(child) { "Cannot add a null child view to a ViewGroup" }
        check(child !in children) { "The specified child already has a parent." }
        if (index > children.size) throw IndexOutOfBoundsException("index=$index count=${children.size}")
        if (params != null) child.setLayoutParams(params)
        if (index < 0) children.add(child) else children.add(index, child)
    }

    open fun removeView(view: View?) { children.remove(view) }
    open fun removeViewAt(index: Int) { children.removeAt(index) }
    open fun removeAllViews() = children.clear()
    open fun indexOfChild(child: View?): Int = children.indexOf(child)
    open fun getChildCount(): Int = children.size
    /** Null for an index out of range, as on Android. */
    open fun getChildAt(index: Int): View? = children.getOrNull(index)

    protected abstract fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int)

    open class LayoutParams(@JvmField var width: Int, @JvmField var height: Int) {
        constructor(source: LayoutParams) : this(source.width, source.height)

        companion object {
            const val FILL_PARENT: Int = -1
            const val MATCH_PARENT: Int = -1
            const val WRAP_CONTENT: Int = -2
        }
    }

    open class MarginLayoutParams(width: Int, height: Int) : LayoutParams(width, height) {
        @JvmField var leftMargin: Int = 0
        @JvmField var topMargin: Int = 0
        @JvmField var rightMargin: Int = 0
        @JvmField var bottomMargin: Int = 0

        constructor(source: MarginLayoutParams) : this(source.width, source.height) { copyMarginsFrom(source) }
        constructor(source: LayoutParams) : this(source.width, source.height)

        fun copyMarginsFrom(source: MarginLayoutParams) {
            setMargins(source.leftMargin, source.topMargin, source.rightMargin, source.bottomMargin)
        }

        open fun setMargins(left: Int, top: Int, right: Int, bottom: Int) {
            leftMargin = left; topMargin = top; rightMargin = right; bottomMargin = bottom
        }
    }
}
