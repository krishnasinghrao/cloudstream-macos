package com.lagradost.macos.dex

import com.googlecode.d2j.DexLabel
import com.googlecode.d2j.Method
import com.googlecode.d2j.reader.BaseDexFileReader
import com.googlecode.d2j.reader.MultiDexFileReader
import com.googlecode.d2j.reader.Op
import com.googlecode.d2j.visitors.DexCodeVisitor
import com.googlecode.d2j.visitors.DexFileVisitor
import com.googlecode.dex2jar.ir.IrMethod
import com.googlecode.dex2jar.ir.ts.Transformer
import com.lagradost.macos.ExtensionTestSupport
import java.io.File
import java.util.concurrent.TimeUnit
import java.util.zip.ZipInputStream
import kotlin.system.exitProcess
import kotlin.test.*

/** Large methods translate in a worker's memory, run, and give the right answers. */
class DexTranslatorTest {
    @Test fun `a large method with many handlers keeps its code and its results`() {
        val method = LargeMethod(blocks = 300, padding = 18, registers = 90)
        // Far past the old bound of 1,000,000, and like the largest extension methods.
        assertTrue(method.statements.toLong() * method.blocks > 2_000_000L, "${method.statements} statements")
        val result = DexTranslator.translate(method.reader(), { _, _ -> "java/lang/Object" }) { "${it.name} is too large" }
        assertEquals(emptyList(), result.failed)
        val run = load(result.jar)
        for (seed in listOf(0, 1, 7, -3, 1_000_003)) assertEquals(method.expected(seed), run(seed), "seed $seed")
    }

    @Test fun `translating it fits a small heap`() {
        val command = listOf(File(System.getProperty("java.home"), "bin/java").path, "-Xmx96m", "-Xss8m", "-XX:+UseSerialGC",
            "-XX:+ExitOnOutOfMemoryError", "-cp", System.getProperty("java.class.path"), LargeMethodProcess::class.java.name)
        val process = ProcessBuilder(command).redirectErrorStream(true).start()
        val output = process.inputStream.bufferedReader().readText()
        assertTrue(process.waitFor(60, TimeUnit.SECONDS))
        assertEquals(0, process.exitValue(), output)
    }

    @Test fun `a method over the JVM's code limit throws and the rest of its class runs`() {
        val method = LargeMethod(blocks = 60, padding = 400, registers = 40)
        val result = DexTranslator.translate(method.reader(), { _, _ -> "java/lang/Object" }) { "${it.name} is too large" }
        assertEquals(listOf("run"), result.failed.map { it.name }, "written into a JAR of ${result.jar.size} bytes, the class ${classSize(result.jar)}")
        val type = type(result.jar)
        val failure = assertFailsWith<java.lang.reflect.InvocationTargetException> {
            type.getMethod("run", Int::class.javaPrimitiveType).invoke(null, 1)
        }.targetException
        assertIs<UnsupportedOperationException>(failure)
        assertEquals("run is too large", failure.message)
        assertEquals(5, type.getMethod("same", Int::class.javaPrimitiveType).invoke(null, 5))
    }

    /** The estimate takes each of these jumps for 8 bytes; written they need 3. */
    @Test fun `a method that fits as written is translated though its estimate is over the limit`() {
        val jumps = 5_600
        val result = DexTranslator.translate(classWith { code ->
            code.visitRegister(2)
            code.visitStmt2R1N(Op.ADD_INT_LIT8, 0, 1, 0)
            repeat(jumps / 400) {
                val negative = DexLabel()
                val next = DexLabel()
                repeat(400) {
                    code.visitJumpStmt(Op.IF_LTZ, 1, -1, negative)
                    code.visitStmt2R1N(Op.ADD_INT_LIT8, 0, 0, 1)
                }
                code.visitJumpStmt(Op.GOTO, -1, -1, next)
                code.visitLabel(negative)
                code.visitStmt1R(Op.RETURN, 1)
                code.visitLabel(next)
            }
            code.visitStmt1R(Op.RETURN, 0)
            code.visitEnd()
        }, { _, _ -> "java/lang/Object" }) { "${it.name} is too large" }
        assertEquals(emptyList(), result.failed)
        val run = load(result.jar)
        assertEquals(7 + jumps, run(7))
        assertEquals(-7, run(-7))
    }

    @Test fun `joining copies never overwrites a value that is still needed`() {
        val check = SlotCheck(CompactRegisters(0))
        translateFixtures(check)
        assertTrue(check.methods > 100, "${check.methods} methods checked")
        assertEquals(emptyList(), check.wrong)
    }

    @Test fun `the slot check notices a wrong assignment`() {
        val broken = SlotCheck { method: IrMethod -> method.locals.forEach { it.lsIndex = 0 } }
        LargeMethod(blocks = 3, padding = 2, registers = 8).translate(broken)
        assertEquals(1, broken.wrong.size, "one slot for everything can't be right: ${broken.wrong}")
    }

    private fun translateFixtures(registers: Transformer) {
        for (fixture in listOf("kotlin-abi", "android-resources", "multidex")) {
            ZipInputStream(ExtensionTestSupport.extension(fixture).inputStream()).use { zip ->
                generateSequence { zip.nextEntry }.filter { it.name.endsWith(".dex") }.forEach { _ ->
                    translate(MultiDexFileReader.open(zip.readBytes()), registers)
                }
            }
        }
    }

    private fun classSize(jar: ByteArray) = ZipInputStream(jar.inputStream()).use { zip -> zip.nextEntry; zip.readBytes().size }

    private fun type(jar: ByteArray): Class<*> {
        val classes = ZipInputStream(jar.inputStream()).use { zip ->
            generateSequence { zip.nextEntry }.associate { it.name.removeSuffix(".class").replace('/', '.') to zip.readBytes() }
        }
        return object : ClassLoader(javaClass.classLoader) {
            override fun findClass(name: String): Class<*> {
                val bytes = classes[name] ?: throw ClassNotFoundException(name)
                return defineClass(name, bytes, 0, bytes.size)
            }
        }.loadClass("gen.Big")
    }

    private fun load(jar: ByteArray): (Int) -> Int {
        val method = type(jar).getMethod("run", Int::class.javaPrimitiveType)
        return { seed -> method.invoke(null, seed) as Int }
    }
}

private fun translate(reader: BaseDexFileReader, registers: Transformer) {
    val outline = com.googlecode.d2j.node.DexFileNode()
    reader.accept(outline, 0)
    DexTranslator.Translator({ it.name }, CompactUnSsa(), registers).convertEach(reader, outline) {
        org.objectweb.asm.ClassWriter(org.objectweb.asm.ClassWriter.COMPUTE_MAXS)
    }
}

/** Translates the large method in a JVM of its own. */
internal object LargeMethodProcess {
    @JvmStatic fun main(args: Array<String>) {
        val failed = DexTranslator.translate(LargeMethod(blocks = 300, padding = 18, registers = 90).reader(), { _, _ -> "java/lang/Object" }) { "stub" }.failed
        exitProcess(if (failed.isEmpty()) 0 else 2)
    }
}

/**
 * `static int run(int)` in the shape of the largest extension methods: [blocks]
 * try blocks one after another, each with a handler that needs all [registers]
 * and a call that fails for some values.
 */
internal class LargeMethod(val blocks: Int, private val padding: Int, private val registers: Int) {
    val statements = registers * 2 + blocks * (padding + 7) + 1

    fun translate(slots: Transformer) = translate(reader(), slots)

    fun expected(seed: Int): Int {
        val v = IntArray(registers) { seed + it }
        for (i in 0 until blocks) {
            val (a, b, c) = picks(i)
            v[c] = v[c] and 3
            try {
                v[a] = Math.floorMod(v[b], v[c])
                for (p in 0 until padding) v[pad(i, p)] = v[pad(i, p)] + v[pad(i, p + 1)]
            } catch (_: ArithmeticException) {
                v[a] = v[b] + i % 100
            }
        }
        return v.reduce { sum, value -> sum * 31 + value }
    }

    private fun picks(i: Int) = Triple(i % registers, (i * 7 + 1) % registers, (i * 13 + 2) % registers)
    private fun pad(i: Int, p: Int) = (i + p * 3) % registers

    private fun body(code: DexCodeVisitor) {
        val caught = registers
        val seed = registers + 1
        code.visitRegister(registers + 2)
        val labels = List(blocks) { List(4) { DexLabel() } }
        for ((start, end, handler) in labels) {
            code.visitTryCatch(start, end, arrayOf(handler), arrayOf("Ljava/lang/ArithmeticException;"))
        }
        for (r in 0 until registers) code.visitStmt2R1N(Op.ADD_INT_LIT8, r, seed, r)
        for (i in 0 until blocks) {
            val (start, end, handler, next) = labels[i]
            val (a, b, c) = picks(i)
            code.visitStmt2R1N(Op.AND_INT_LIT8, c, c, 3)
            code.visitLabel(start)
            code.visitMethodStmt(Op.INVOKE_STATIC, intArrayOf(b, c), Method("Ljava/lang/Math;", "floorMod", arrayOf("I", "I"), "I"))
            code.visitStmt1R(Op.MOVE_RESULT, a)
            for (p in 0 until padding) code.visitStmt3R(Op.ADD_INT, pad(i, p), pad(i, p), pad(i, p + 1))
            code.visitLabel(end)
            code.visitJumpStmt(Op.GOTO, -1, -1, next)
            code.visitLabel(handler)
            code.visitStmt1R(Op.MOVE_EXCEPTION, caught)
            code.visitStmt2R1N(Op.ADD_INT_LIT8, a, b, i % 100)
            code.visitLabel(next)
        }
        for (r in 1 until registers) {
            code.visitStmt2R1N(Op.MUL_INT_LIT8, 0, 0, 31)
            code.visitStmt3R(Op.ADD_INT, 0, 0, r)
        }
        code.visitStmt1R(Op.RETURN, 0)
        code.visitEnd()
    }

    fun reader() = classWith(::body)
}

/** A class with `static int run(int)` of the code [run] writes, as dex2jar reads it from a file. */
private fun classWith(run: (DexCodeVisitor) -> Unit): BaseDexFileReader = object : BaseDexFileReader {
    override fun getDexVersion() = 35
    override fun getClassNames() = listOf("Lgen/Big;")
    override fun accept(visitor: DexFileVisitor) = accept(visitor, 0)
    override fun accept(visitor: DexFileVisitor, config: Int) {
        visitor.visitDexFileVersion(dexVersion)
        accept(visitor, 0, config)
    }
    override fun accept(visitor: DexFileVisitor, classIdx: Int, config: Int) {
        val type = visitor.visit(1, "Lgen/Big;", "Ljava/lang/Object;", null) ?: return
        type.visitMethod(9, Method("Lgen/Big;", "run", arrayOf("I"), "I"))?.let { method ->
            method.visitCode()?.let(run)
            method.visitEnd()
        }
        type.visitMethod(9, Method("Lgen/Big;", "same", arrayOf("I"), "I"))?.let { method ->
            method.visitCode()?.let { code ->
                code.visitRegister(1)
                code.visitStmt1R(Op.RETURN, 0)
                code.visitEnd()
            }
            method.visitEnd()
        }
        type.visitEnd()
    }
}
