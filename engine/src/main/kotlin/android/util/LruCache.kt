package android.util

/** Android's LruCache: keeps the most recently used entries, up to a size. Descriptors follow API 35. */
open class LruCache<K : Any, V : Any>(private var maxSize: Int) {
    private val map = LinkedHashMap<K, V>(0, 0.75f, true)
    private var size = 0
    private var hits = 0
    private var misses = 0
    private var puts = 0
    private var creates = 0
    private var evictions = 0

    init { require(maxSize > 0) { "maxSize <= 0" } }

    fun get(key: K): V? {
        synchronized(this) {
            map[key]?.let { hits++; return it }
            misses++
        }
        val created = create(key) ?: return null
        val earlier = synchronized(this) {
            creates++
            // Another thread may have stored a value meanwhile: that one stays.
            map.put(key, created)?.also { map[key] = it }.also { if (it == null) size += safeSizeOf(key, created) }
        }
        if (earlier != null) {
            entryRemoved(false, key, created, earlier)
            return earlier
        }
        trimToSize(maxSize)
        return created
    }

    fun put(key: K, value: V): V? {
        val previous = synchronized(this) {
            puts++
            size += safeSizeOf(key, value)
            map.put(key, value)?.also { size -= safeSizeOf(key, it) }
        }
        if (previous != null) entryRemoved(false, key, previous, value)
        trimToSize(maxSize)
        return previous
    }

    fun remove(key: K): V? {
        val previous = synchronized(this) { map.remove(key)?.also { size -= safeSizeOf(key, it) } }
        if (previous != null) entryRemoved(false, key, previous, null)
        return previous
    }

    open fun trimToSize(maxSize: Int) {
        while (true) {
            val (key, value) = synchronized(this) {
                check(size >= 0 && (map.isNotEmpty() || size == 0)) { "${javaClass.name}.sizeOf() is reporting inconsistent results!" }
                if (size <= maxSize) return
                val eldest = map.entries.firstOrNull()?.toPair() ?: return
                map.remove(eldest.first)
                size -= safeSizeOf(eldest.first, eldest.second)
                evictions++
                eldest
            }
            entryRemoved(true, key, value, null)
        }
    }

    open fun resize(maxSize: Int) {
        require(maxSize > 0) { "maxSize <= 0" }
        synchronized(this) { this.maxSize = maxSize }
        trimToSize(maxSize)
    }

    protected open fun entryRemoved(evicted: Boolean, key: K, oldValue: V, newValue: V?) {}
    protected open fun create(key: K): V? = null
    protected open fun sizeOf(key: K, value: V): Int = 1
    private fun safeSizeOf(key: K, value: V): Int = sizeOf(key, value).also { check(it >= 0) { "Negative size: $key=$value" } }

    fun evictAll() = trimToSize(-1)
    @Synchronized fun size(): Int = size
    @Synchronized fun maxSize(): Int = maxSize
    @Synchronized fun hitCount(): Int = hits
    @Synchronized fun missCount(): Int = misses
    @Synchronized fun putCount(): Int = puts
    @Synchronized fun createCount(): Int = creates
    @Synchronized fun evictionCount(): Int = evictions
    @Synchronized fun snapshot(): Map<K, V> = LinkedHashMap(map)
}
