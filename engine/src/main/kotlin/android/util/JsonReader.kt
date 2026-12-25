package android.util

import java.io.Closeable
import java.io.IOException
import java.io.Reader

/** What comes next in the JSON a [JsonReader] reads; Android's names and order. */
enum class JsonToken { BEGIN_ARRAY, END_ARRAY, BEGIN_OBJECT, END_OBJECT, NAME, STRING, NUMBER, BOOLEAN, NULL, END_DOCUMENT }

/** The text is not the JSON the reader accepts. */
class MalformedJsonException(message: String?) : IOException(message)

/**
 * Android's streaming JSON reader over Gson's, which grew out of it and keeps
 * its contract: the same calls, the same token names, and
 * `IllegalStateException` for a call that doesn't fit what comes next. Only
 * the exception for malformed text has a class of its own on Android.
 */
class JsonReader(input: Reader) : Closeable {
    private val reader = com.google.gson.stream.JsonReader(input)

    /** Whether text outside the JSON standard (comments, unquoted names, …) is accepted. */
    @Suppress("DEPRECATION")
    var isLenient: Boolean
        get() = reader.isLenient
        set(value) { reader.isLenient = value }

    fun beginArray() = read { beginArray() }
    fun endArray() = read { endArray() }
    fun beginObject() = read { beginObject() }
    fun endObject() = read { endObject() }
    fun hasNext(): Boolean = read { hasNext() }
    fun peek(): JsonToken = JsonToken.valueOf(read { peek() }.name)
    fun nextName(): String = read { nextName() }
    fun nextString(): String = read { nextString() }
    fun nextBoolean(): Boolean = read { nextBoolean() }
    fun nextNull() = read { nextNull() }
    fun nextDouble(): Double = read { nextDouble() }
    fun nextLong(): Long = read { nextLong() }
    fun nextInt(): Int = read { nextInt() }
    fun skipValue() = read { skipValue() }
    override fun close() = reader.close()
    override fun toString(): String = "JsonReader"

    private inline fun <T> read(call: com.google.gson.stream.JsonReader.() -> T): T = try {
        reader.call()
    } catch (malformed: com.google.gson.stream.MalformedJsonException) {
        throw MalformedJsonException(malformed.message).apply { initCause(malformed) }
    }
}
