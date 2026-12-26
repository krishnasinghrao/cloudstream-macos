package android.content

/** Android's name for one component of an app. */
class ComponentName(pkg: String, cls: String) {
    private val packageName = pkg
    private val className = cls

    constructor(pkg: Context, cls: String) : this(pkg.getPackageName(), cls)
    constructor(pkg: Context, cls: Class<*>) : this(pkg.getPackageName(), cls.name)

    fun getPackageName(): String = packageName
    fun getClassName(): String = className
    fun flattenToString(): String = "$packageName/$className"
    override fun equals(other: Any?): Boolean = other is ComponentName && other.packageName == packageName && other.className == className
    override fun hashCode(): Int = packageName.hashCode() + className.hashCode()
    override fun toString(): String = "ComponentInfo{$packageName/$className}"
}
