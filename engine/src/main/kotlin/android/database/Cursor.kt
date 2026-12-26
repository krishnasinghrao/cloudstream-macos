package android.database

/** Android's database rows, for code that reads them. Nothing on the Mac hands any out ([android.content.ContentResolver.query]). */
interface Cursor : java.io.Closeable {
    fun getCount(): Int
    fun getPosition(): Int
    fun moveToFirst(): Boolean
    fun moveToNext(): Boolean
    fun moveToPosition(position: Int): Boolean
    fun getColumnIndex(columnName: String?): Int
    @Throws(IllegalArgumentException::class) fun getColumnIndexOrThrow(columnName: String?): Int
    fun getString(columnIndex: Int): String?
    fun getInt(columnIndex: Int): Int
    fun getLong(columnIndex: Int): Long
    fun isNull(columnIndex: Int): Boolean
    override fun close()
}
