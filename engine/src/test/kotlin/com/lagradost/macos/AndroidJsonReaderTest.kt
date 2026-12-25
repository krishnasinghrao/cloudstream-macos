package com.lagradost.macos

import android.util.JsonReader
import android.util.JsonToken
import android.util.MalformedJsonException
import java.io.IOException
import java.io.StringReader
import java.lang.reflect.Modifier
import kotlin.test.*

/** Android's streaming JSON reader, which some extensions parse playlists and catalogs with. */
class AndroidJsonReaderTest {
    private fun reader(text: String) = JsonReader(StringReader(text))

    @Test fun `a document is read value by value`() {
        reader("""{"id":7,"big":9007199254740993,"rate":4.5,"name":"A \"b\" é","on":true,"none":null,"skip":{"a":[1,2]},"list":["x","2"]}""").use { json ->
            json.beginObject()
            assertEquals(JsonToken.NAME, json.peek())
            assertEquals("id", json.nextName()); assertEquals(7, json.nextInt())
            assertEquals("big", json.nextName()); assertEquals(9007199254740993L, json.nextLong())
            assertEquals("rate", json.nextName()); assertEquals(4.5, json.nextDouble())
            assertEquals("name", json.nextName()); assertEquals("A \"b\" é", json.nextString())
            assertEquals("on", json.nextName()); assertTrue(json.nextBoolean())
            assertEquals("none", json.nextName()); assertEquals(JsonToken.NULL, json.peek()); json.nextNull()
            assertEquals("skip", json.nextName()); json.skipValue()
            assertEquals("list", json.nextName()); json.beginArray()
            assertEquals("x", json.nextString()); assertEquals(2, json.nextInt(), "a number written as text")
            assertFalse(json.hasNext()); json.endArray()
            json.endObject()
            assertEquals(JsonToken.END_DOCUMENT, json.peek())
        }
    }

    @Test fun `malformed text and wrong calls fail as on Android`() {
        val broken = reader("{\"a\" 1}")
        broken.beginObject(); broken.nextName()
        assertIs<IOException>(assertFailsWith<MalformedJsonException> { broken.nextInt() })
        assertFailsWith<IllegalStateException> { reader("[]").beginObject() }
        val lenient = reader("{a:1}").apply { isLenient = true }
        assertTrue(lenient.isLenient)
        lenient.beginObject()
        assertEquals("a", lenient.nextName())
        assertFalse(reader("{}").isLenient)
    }

    /** Extensions link by exact descriptor. */
    @Test fun `every member has Android's descriptor`() {
        val type = JsonReader::class.java
        assertTrue(Modifier.isFinal(type.modifiers))
        assertNotNull(type.getConstructor(java.io.Reader::class.java))
        for (name in listOf("beginArray", "endArray", "beginObject", "endObject", "nextNull", "skipValue", "close")) {
            assertEquals(Void.TYPE, type.getMethod(name).returnType, name)
        }
        for ((name, result) in mapOf("hasNext" to Boolean::class.java, "nextBoolean" to Boolean::class.java, "isLenient" to Boolean::class.java,
            "nextDouble" to Double::class.java, "nextLong" to Long::class.java, "nextInt" to Int::class.java,
            "nextName" to String::class.java, "nextString" to String::class.java, "peek" to JsonToken::class.java)) {
            assertEquals(result, type.getMethod(name).returnType, name)
        }
        assertEquals(Void.TYPE, type.getMethod("setLenient", Boolean::class.java).returnType)
        assertEquals("BEGIN_ARRAY END_ARRAY BEGIN_OBJECT END_OBJECT NAME STRING NUMBER BOOLEAN NULL END_DOCUMENT",
            JsonToken.entries.joinToString(" ") { it.name })
    }
}
