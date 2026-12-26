package com.lagradost.macos

import org.objectweb.asm.ClassReader
import org.objectweb.asm.ClassVisitor
import org.objectweb.asm.FieldVisitor
import org.objectweb.asm.MethodVisitor
import org.objectweb.asm.Opcodes
import java.util.concurrent.ConcurrentHashMap

/**
 * What translation knows about types outside the extension: the ones this
 * engine provides (read from their class files, never initialized) and, for
 * Android and AndroidX types it lacks, their kind and parents
 * (`host-types.txt`), so a stand-in fits where the extension passes it.
 */
internal object HostTypes {
    data class Member(val name: String, val descriptor: String, val access: Int) {
        val static: Boolean get() = access and Opcodes.ACC_STATIC != 0
    }

    /** One type's shape, as its class file or the list of Android types gives it. */
    class Shape(val access: Int, val parent: String?, val interfaces: List<String>,
        val methods: List<Member> = emptyList(), val fields: List<Member> = emptyList()) {
        val isInterface: Boolean get() = access and Opcodes.ACC_INTERFACE != 0
        val isFinal: Boolean get() = access and Opcodes.ACC_FINAL != 0
        val parents: List<String> get() = listOfNotNull(parent) + interfaces
    }

    private val loader = HostTypes::class.java.classLoader
    private val missing = Shape(0, null, emptyList())
    private val provided = ConcurrentHashMap<String, Shape>()

    /** The type as this engine or the JDK provides it, or null. */
    fun provided(type: String): Shape? = provided.computeIfAbsent(type) {
        loader.getResourceAsStream("$type.class")?.use { read(ClassReader(it)) } ?: missing
    }.takeIf { it !== missing }

    /** The kind and parents of an Android or AndroidX type, if known. */
    fun android(type: String): Shape? = android[type]

    private val android: Map<String, Shape> by lazy {
        val lines = requireNotNull(loader.getResourceAsStream("host-types.txt")) { "Missing host-types.txt" }
        lines.bufferedReader().useLines { all ->
            all.filterNot { it.startsWith("#") || it.isBlank() }.associate { line ->
                val words = line.split(' ')
                words[1] to if (words[0] == "I") Shape(Opcodes.ACC_INTERFACE, OBJECT, words.drop(2))
                else Shape(0, words[2], words.drop(3))
            }
        }
    }

    fun read(reader: ClassReader): Shape {
        val methods = mutableListOf<Member>()
        val fields = mutableListOf<Member>()
        reader.accept(object : ClassVisitor(Opcodes.ASM9) {
            override fun visitField(access: Int, name: String, descriptor: String, signature: String?, value: Any?): FieldVisitor? {
                fields += Member(name, descriptor, access)
                return null
            }
            override fun visitMethod(access: Int, name: String, descriptor: String, signature: String?, exceptions: Array<out String>?): MethodVisitor? {
                methods += Member(name, descriptor, access)
                return null
            }
        }, ClassReader.SKIP_CODE or ClassReader.SKIP_DEBUG or ClassReader.SKIP_FRAMES)
        return Shape(reader.access, reader.superName, reader.interfaces.toList(), methods, fields)
    }

    /**
     * The nearest class both types extend, for the verifier's stack frames.
     * [own] gives the parent of the extension's own classes. An interface, or
     * a line of parents that ends in a type nothing is known about, meets at Object.
     */
    fun commonParent(first: String, second: String, own: Map<String, String>): String {
        fun shape(type: String) = provided(type) ?: android(type)
        fun parent(type: String) = own[type] ?: shape(type)?.parent
        if (first == second) return first
        if (first !in own && shape(first)?.isInterface == true || second !in own && shape(second)?.isInterface == true) return OBJECT
        val line = generateSequence(first, ::parent).take(MAX_DEPTH).toHashSet()
        return generateSequence(second, ::parent).take(MAX_DEPTH).firstOrNull { it in line } ?: OBJECT
    }

    const val OBJECT = "java/lang/Object"
    /** Deeper than any real class hierarchy; ends a malformed one that loops. */
    const val MAX_DEPTH = 64
}
