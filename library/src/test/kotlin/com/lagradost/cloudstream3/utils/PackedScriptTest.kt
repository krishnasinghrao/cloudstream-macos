package com.lagradost.cloudstream3.utils

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * `getPacked` / `getAndUnpack` on real P.A.C.K.E.R. output (LIB-01).
 *
 * The decoder body packers emit contains `e(parseInt(c/a)))`, so a pattern that
 * stops at the first `))` cuts the script before its `}('…'.split('|'))` tail,
 * and unpacking fails.
 */
class PackedScriptTest {
    private val source =
        """jwplayer("vplayer").setup({sources:[{file:"https://example.com/hls/master.m3u8",label:"HD"}],image:"https://example.com/poster.jpg"});"""

    // `source` packed with Dean Edwards' packer (base 36); evaluating it in a
    // JavaScript engine gives `source` back.
    private val packed =
        """eval(function(p,a,c,k,e,d){e=function(c){return(c<a?'':e(parseInt(c/a)))+((c=c%a)>35?String.fromCharCode(c+29):c.toString(36))};if(!''.replace(/^/,String)){while(c--){d[e(c)]=k[c]||e(c)}k=[function(e){return d[e]}];e=function(){return'\\w+'};c=1};while(c--){if(k[c]){p=p.replace(new RegExp('\\b'+e(c)+'\\b','g'),k[c])}}return p}('3("4").5({6:[{7:"0://1.2/8/9.a",b:"c"}],d:"0://1.2/e.f"});',36,16,'https|example|com|jwplayer|vplayer|setup|sources|file|hls|master|m3u8|label|HD|image|poster|jpg'.split('|'),0,{}))"""

    @Test
    fun aOneLinePageIsUnpacked() {
        val page = """<html><body><div id="vplayer"></div><script type="text/javascript">$packed</script></body></html>"""
        assertFalse(page.contains("example.com"))

        assertEquals(packed, getPacked(page))
        assertEquals(source, getAndUnpack(page))
    }

    @Test
    fun aLaterDoubleParenthesisOnTheSameLineDoesNotBreakUnpacking() {
        val page = """<script>$packed</script><script>ready(init(1));</script>"""

        val found = assertNotNull(getPacked(page))
        assertTrue(found.startsWith(packed))
        assertEquals(source, getAndUnpack(page))
    }

    @Test
    fun aPackedScriptOnAMultiLinePageIsUnpacked() {
        val page = "<html>\n<head>\n<script type=\"text/javascript\">\n$packed\n</script>\n" +
            "<script>\nready(init(1));\n</script>\n</head>\n</html>\n"

        assertEquals(packed, getPacked(page))
        assertEquals(source, getAndUnpack(page))
    }

    @Test
    fun aPageWithoutAPackedScriptIsReturnedUnchanged() {
        val page = """<html><script>var a = load(init(1));</script></html>"""

        assertNull(getPacked(page))
        assertEquals(page, getAndUnpack(page))
    }
}
