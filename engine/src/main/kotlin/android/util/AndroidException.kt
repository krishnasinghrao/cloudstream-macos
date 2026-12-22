package android.util

/** Android's base class for checked framework exceptions such as `NameNotFoundException`. */
open class AndroidException : Exception {
    constructor() : super()
    constructor(name: String?) : super(name)
    constructor(name: String?, cause: Throwable?) : super(name, cause)
    constructor(cause: Exception?) : super(cause)
}
