package android.text

import org.jsoup.Jsoup
import org.jsoup.nodes.Element
import org.jsoup.nodes.Node
import org.jsoup.nodes.TextNode
import org.jsoup.select.NodeVisitor

/** Android's Html, as far as the text goes: extensions turn descriptions into plain text with it. */
object Html {
    const val FROM_HTML_MODE_LEGACY = 0
    const val FROM_HTML_MODE_COMPACT = 63
    /** For each block element, the flag that puts one line break around it instead of two. */
    private val BLOCKS = mapOf("p" to 1, "h1" to 2, "h2" to 2, "h3" to 2, "h4" to 2, "h5" to 2, "h6" to 2,
        "li" to 4, "ul" to 8, "div" to 16, "blockquote" to 32)

    @JvmStatic fun fromHtml(source: String?): Spanned = fromHtml(source, FROM_HTML_MODE_LEGACY)

    @JvmStatic fun fromHtml(source: String?, flags: Int): Spanned {
        val text = StringBuilder()
        fun around(node: Node) {
            val flag = BLOCKS[node.nodeName()] ?: return
            if (text.isEmpty()) return
            val breaks = text.length - text.trimEnd('\n').length
            repeat((if (flags and flag != 0) 1 else 2) - breaks) { text.append('\n') }
        }
        Jsoup.parseBodyFragment(source.orEmpty()).body().traverse(object : NodeVisitor {
            override fun head(node: Node, depth: Int) {
                when {
                    node is TextNode -> for (c in node.wholeText) {
                        // Spaces and line breaks in the source count as one space, and as none after another or a break.
                        if (c != ' ' && c != '\n') text.append(c)
                        else if (text.isNotEmpty() && text.last() != ' ' && text.last() != '\n') text.append(' ')
                    }
                    node is Element && node.nodeName() == "br" -> text.append('\n')
                    else -> around(node)
                }
            }
            override fun tail(node: Node, depth: Int) = around(node)
        })
        return SpannedString(text)
    }

    @JvmStatic fun escapeHtml(text: CharSequence): String = buildString(text.length) {
        var index = 0
        while (index < text.length) {
            val point = Character.codePointAt(text, index)
            index += Character.charCount(point)
            when {
                point == '<'.code -> append("&lt;")
                point == '>'.code -> append("&gt;")
                point == '&'.code -> append("&amp;")
                point > 0x7E || point < ' '.code -> append("&#").append(point).append(';')
                else -> append(point.toChar())
            }
        }
    }
}
