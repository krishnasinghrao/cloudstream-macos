package com.lagradost.macos

import com.googlecode.d2j.DexLabel
import com.googlecode.d2j.Field
import com.googlecode.d2j.Method
import com.googlecode.d2j.reader.BaseDexFileReader
import com.googlecode.d2j.reader.MultiDexFileReader
import com.googlecode.d2j.reader.Op
import com.googlecode.d2j.visitors.DexClassVisitor
import com.googlecode.d2j.visitors.DexCodeVisitor
import com.googlecode.d2j.visitors.DexFileVisitor
import com.googlecode.d2j.visitors.DexMethodVisitor
import com.lagradost.macos.dex.DexTranslator

/**
 * Translates DEX to JVM classes ([DexTranslator]) and bounds what that may cost.
 *
 * The JVM refuses a method over 64 KB of code, which real extension methods
 * reach at about 47,000 DEX statements. So the bounds below sit just above what
 * could run anyway, and translation has to manage everything under them: the
 * largest method seen (24,000 statements, 176 registers, 409 try blocks) takes
 * under 128 MB, and twice its size under 400 MB. A worker has 256 MB, and 512 MB
 * after it ran out once. A crafted DEX can still exhaust a worker, which ends
 * that worker alone.
 *
 * A method that isn't translated gets a body that throws a named
 * [UnsupportedOperationException]: the extension loads, only the paths through
 * that method fail, and the limitation is reported.
 */
internal object TranslationGuard {
    /** Statements × registers above which a method is not translated. */
    const val MAX_COMPLEXITY = 10_000_000L
    /** Statements above which a method is not translated, whatever its registers. */
    const val MAX_STATEMENTS = 50_000
    /** Statements × try blocks above which a method is not translated (each may add an edge to its handler). */
    const val MAX_EXCEPTION_COMPLEXITY = 40_000_000L

    /** A translated DEX: the JAR, and the methods in it that throw instead of running. */
    class Translated(val jar: ByteArray, val untranslated: List<Oversized>)

    /** [parents] gives the parent class of each of the extension's own classes, from all its DEX files ([parents]). */
    fun translate(dex: ByteArray, parents: Map<String, String> = parents(listOf(dex))): Translated {
        val oversized = scan(dex)
        val result = DexTranslator.translate(guard(dex, oversized),
            { first, second -> HostTypes.commonParent(first, second, parents) }, ::stubMessage)
        // Only the finished code shows whether it is over the JVM's limit.
        val failed = result.failed.map { Oversized(it.owner, it.name, it.desc, statements = 0, registers = 0) }
            .filter { method -> oversized.none { it.owner == method.owner && it.name == method.name && it.descriptor == method.descriptor } }
        return Translated(result.jar, oversized + failed)
    }

    /** Each class in [dexes] and its parent, under their translated names. */
    fun parents(dexes: Collection<ByteArray>): Map<String, String> {
        val parents = HashMap<String, String>()
        // As dex2jar names classes: a hyphen isn't allowed in one.
        fun name(type: String) = type.removePrefix("L").removeSuffix(";").replace('-', '_')
        for (dex in dexes) MultiDexFileReader.open(dex).accept(object : DexFileVisitor() {
            override fun visit(access: Int, className: String, superClass: String?, interfaceNames: Array<out String>?): DexClassVisitor? {
                // An interface has none the verifier could use.
                val parent = if (access and ACC_INTERFACE != 0) null else superClass
                parents.putIfAbsent(name(className), parent?.let(::name) ?: HostTypes.OBJECT)
                return null
            }
        }, SKIP or com.googlecode.d2j.reader.DexFileReader.SKIP_CODE)
        return parents
    }

    /** What a method that was not translated throws. */
    private fun stubMessage(method: Method) =
        "${method.owner.removePrefix("L").removeSuffix(";").replace('/', '.')}.${method.name} $STUB_MESSAGE_END"

    private const val STUB_MESSAGE_END = "is too large to translate for macOS and cannot run."

    /** Whether [failure] comes from a method that was not translated. */
    fun isUntranslated(failure: Throwable): Boolean =
        failure is UnsupportedOperationException && failure.message?.endsWith(STUB_MESSAGE_END) == true

    data class Oversized(val owner: String, val name: String, val descriptor: String, val statements: Int, val registers: Int,
        val tryBlocks: Int = 0) {
        /** `Owner.method`, for users. */
        val label: String get() = owner.removePrefix("L").removeSuffix(";").substringAfterLast('/') + "." + name
    }

    /** Methods of [dex] that would not be translated. Reads the file once without translating. */
    fun scan(dex: ByteArray, maxComplexity: Long = MAX_COMPLEXITY, maxStatements: Int = MAX_STATEMENTS,
        maxExceptionComplexity: Long = MAX_EXCEPTION_COMPLEXITY): List<Oversized> {
        fun tooComplex(statements: Int, registers: Int, tryBlocks: Int) =
            statements > maxStatements || statements.toLong() * registers.coerceAtLeast(1) > maxComplexity ||
                statements.toLong() * tryBlocks > maxExceptionComplexity
        val found = mutableListOf<Oversized>()
        MultiDexFileReader.open(dex).accept(object : DexFileVisitor() {
            override fun visit(access: Int, className: String, superClass: String?, interfaceNames: Array<out String>?) = object : DexClassVisitor() {
                override fun visitMethod(accessFlags: Int, method: Method) = object : DexMethodVisitor() {
                    override fun visitCode(): DexCodeVisitor = Counter { statements, registers, tryBlocks ->
                        if (tooComplex(statements, registers, tryBlocks)) {
                            found += Oversized(className, method.name, method.desc, statements, registers, tryBlocks)
                        }
                    }
                }
            }
        }, SKIP)
        return found
    }

    /** A reader that hands the translator a throwing body in place of each method in [oversized]. */
    fun guard(dex: ByteArray, oversized: List<Oversized>): BaseDexFileReader {
        val reader = MultiDexFileReader.open(dex)
        if (oversized.isEmpty()) return reader
        val keys = oversized.map { Triple(it.owner, it.name, it.descriptor) }.toSet()
        return object : BaseDexFileReader by reader {
            override fun accept(dv: DexFileVisitor) = accept(dv, 0)
            override fun accept(dv: DexFileVisitor, config: Int) = reader.accept(stubbing(dv, keys), config)
            override fun accept(dv: DexFileVisitor, classIdx: Int, config: Int) = reader.accept(stubbing(dv, keys), classIdx, config)
        }
    }

    private fun stubbing(target: DexFileVisitor, keys: Set<Triple<String, String, String>>) = object : DexFileVisitor(target) {
        override fun visit(access: Int, className: String, superClass: String?, interfaceNames: Array<out String>?): DexClassVisitor? {
            val classVisitor = super.visit(access, className, superClass, interfaceNames) ?: return null
            return object : DexClassVisitor(classVisitor) {
                override fun visitMethod(accessFlags: Int, method: Method): DexMethodVisitor? {
                    val methodVisitor = super.visitMethod(accessFlags, method) ?: return null
                    if (Triple(className, method.name, method.desc) !in keys) return methodVisitor
                    val static = accessFlags and ACC_STATIC != 0
                    return object : DexMethodVisitor(methodVisitor) {
                        override fun visitCode(): DexCodeVisitor? {
                            val code = super.visitCode() ?: return null
                            // Swallow the original body; emit the stub when it ends.
                            return object : DexCodeVisitor() {
                                override fun visitEnd() = emitStub(code, method, static)
                            }
                        }
                    }
                }
            }
        }
    }

    /** `throw new UnsupportedOperationException(message)` with the method's parameters in the top registers. */
    private fun emitStub(code: DexCodeVisitor, method: Method, static: Boolean) {
        val parameterWords = method.parameterTypes.sumOf { if (it == "J" || it == "D") 2 else 1 } + if (static) 0 else 1
        code.visitRegister(2 + parameterWords)
        code.visitTypeStmt(Op.NEW_INSTANCE, 0, 0, EXCEPTION)
        code.visitConstStmt(Op.CONST_STRING, 1, stubMessage(method))
        code.visitMethodStmt(Op.INVOKE_DIRECT, intArrayOf(0, 1), Method(EXCEPTION, "<init>", arrayOf("Ljava/lang/String;"), "V"))
        code.visitStmt1R(Op.THROW, 0)
        code.visitEnd()
    }

    /** Counts statements and try blocks and records the register count of one method body. */
    private class Counter(private val done: (statements: Int, registers: Int, tryBlocks: Int) -> Unit) : DexCodeVisitor() {
        private var statements = 0
        private var registers = 0
        private var tryBlocks = 0
        override fun visitRegister(total: Int) { registers = total }
        override fun visitTryCatch(start: DexLabel?, end: DexLabel?, handler: Array<out DexLabel>?, type: Array<out String>?) { tryBlocks++ }
        override fun visitStmt2R1N(op: Op?, distReg: Int, srcReg: Int, content: Int) { statements++ }
        override fun visitStmt3R(op: Op?, a: Int, b: Int, c: Int) { statements++ }
        override fun visitTypeStmt(op: Op?, a: Int, b: Int, type: String?) { statements++ }
        override fun visitConstStmt(op: Op?, ra: Int, value: Any?) { statements++ }
        override fun visitFillArrayDataStmt(op: Op?, ra: Int, array: Any?) { statements++ }
        override fun visitFieldStmt(op: Op?, a: Int, b: Int, field: Field?) { statements++ }
        override fun visitFilledNewArrayStmt(op: Op?, args: IntArray?, type: String?) { statements++ }
        override fun visitJumpStmt(op: Op?, a: Int, b: Int, label: DexLabel?) { statements++ }
        override fun visitSparseSwitchStmt(op: Op?, ra: Int, cases: IntArray?, labels: Array<out DexLabel>?) { statements++ }
        override fun visitMethodStmt(op: Op?, args: IntArray?, method: Method?) { statements++ }
        override fun visitMethodStmt(op: Op?, args: IntArray?, call: com.googlecode.d2j.CallSite?) { statements++ }
        override fun visitMethodStmt(op: Op?, args: IntArray?, method: Method?, proto: com.googlecode.d2j.Proto?) { statements++ }
        override fun visitStmt2R(op: Op?, a: Int, b: Int) { statements++ }
        override fun visitStmt0R(op: Op?) { statements++ }
        override fun visitStmt1R(op: Op?, reg: Int) { statements++ }
        override fun visitPackedSwitchStmt(op: Op?, aA: Int, firstCase: Int, labels: Array<out DexLabel>?) { statements++ }
        override fun visitEnd() = done(statements, registers, tryBlocks)
    }

    private const val EXCEPTION = "Ljava/lang/UnsupportedOperationException;"
    private const val ACC_STATIC = 0x0008
    private const val ACC_INTERFACE = 0x0200
    /** The scan needs only code. */
    private const val SKIP = com.googlecode.d2j.reader.DexFileReader.SKIP_DEBUG or com.googlecode.d2j.reader.DexFileReader.SKIP_ANNOTATION
}
