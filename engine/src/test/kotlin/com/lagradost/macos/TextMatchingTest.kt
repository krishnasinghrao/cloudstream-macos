@file:Suppress("DEPRECATION")

package com.lagradost.macos

import com.googlecode.d2j.Field
import com.googlecode.d2j.Method
import com.googlecode.d2j.reader.BaseDexFileReader
import com.googlecode.d2j.reader.Op
import com.googlecode.d2j.visitors.DexClassVisitor
import com.googlecode.d2j.visitors.DexCodeVisitor
import com.googlecode.d2j.visitors.DexFileVisitor
import com.lagradost.macos.dex.DexTranslator
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Modifier
import java.util.Locale
import java.util.zip.ZipInputStream
import kotlin.test.*
import kotlinx.serialization.json.*
import me.xdrop.diffutils.DiffUtils
import me.xdrop.diffutils.structs.EditOp
import me.xdrop.diffutils.structs.EditType
import me.xdrop.diffutils.structs.MatchingBlock
import me.xdrop.diffutils.structs.OpCode
import me.xdrop.fuzzywuzzy.Extractor
import me.xdrop.fuzzywuzzy.FuzzySearch
import me.xdrop.fuzzywuzzy.ToStringFunction
import me.xdrop.fuzzywuzzy.algorithms.*
import me.xdrop.fuzzywuzzy.model.BoundExtractedResult
import me.xdrop.fuzzywuzzy.model.ExtractedResult
import me.xdrop.fuzzywuzzy.ratios.PartialRatio
import me.xdrop.fuzzywuzzy.ratios.SimpleRatio
import org.objectweb.asm.Type

/**
 * Extensions are compiled against another library with these class names. Its
 * members and answers are recorded in text-matching.json; ours are the same.
 */
class TextMatchingTest {
    private val recorded = Json.parseToJsonElement(
        requireNotNull(javaClass.getResourceAsStream("/text-matching.json")).readBytes().decodeToString(),
    ).jsonObject

    private fun cases(name: String) = recorded.getValue(name).jsonArray.map { it.jsonObject }
    private fun JsonObject.text(name: String) = getValue(name).jsonPrimitive.content
    private fun JsonObject.number(name: String) = getValue(name).jsonPrimitive.int

    @Test fun `every score is the one extensions were written for`() {
        val prepared = DefaultStringFunction()
        val plain = ToStringFunction.NO_PROCESS
        val wrong = cases("scores").mapNotNull { case ->
            val a = case.text("a")
            val b = case.text("b")
            val scores = listOf(
                FuzzySearch.ratio(a, b), FuzzySearch.partialRatio(a, b),
                FuzzySearch.tokenSortRatio(a, b), FuzzySearch.tokenSortPartialRatio(a, b),
                FuzzySearch.tokenSetRatio(a, b), FuzzySearch.tokenSetPartialRatio(a, b), FuzzySearch.weightedRatio(a, b),
                FuzzySearch.ratio(a, b, prepared), FuzzySearch.partialRatio(a, b, prepared),
                FuzzySearch.tokenSortRatio(a, b, plain), FuzzySearch.tokenSortPartialRatio(a, b, plain),
                FuzzySearch.tokenSetRatio(a, b, plain), FuzzySearch.tokenSetPartialRatio(a, b, plain),
                FuzzySearch.weightedRatio(a, b, plain),
            )
            val expected = case.getValue("scores").jsonArray.map { it.jsonPrimitive.int }
            if (scores == expected) null else "'$a' and '$b': $scores instead of $expected"
        }
        assertEquals(emptyList(), wrong)
    }

    @Test fun `choices come back in the same order with the same scores`() {
        for (case in cases("lists")) {
            val query = case.text("query")
            val choices = case.getValue("choices").jsonArray.map { it.jsonPrimitive.content }
            val limit = case.number("limit")
            val cutoff = case.number("cutoff")
            fun expected(name: String) = case.getValue(name).jsonArray.map { pair -> pair.jsonArray.map { it.jsonPrimitive.int } }
            fun List<ExtractedResult>.pairs() = map { assertEquals(choices[it.index], it.string); listOf(it.index, it.score) }
            fun List<BoundExtractedResult<Int>>.bound() = map { assertEquals(it.index, it.referent); listOf(it.index, it.score) }
            val items = choices.indices.toList()
            val text = ToStringFunction<Int> { choices[it] }

            assertEquals(expected("all"), FuzzySearch.extractAll(query, choices, cutoff).pairs())
            assertEquals(expected("all"), FuzzySearch.extractAll(query, items, text, cutoff).bound())
            assertEquals(expected("sorted"), FuzzySearch.extractSorted(query, choices, cutoff).pairs())
            assertEquals(expected("sorted"), FuzzySearch.extractSorted(query, items, text, cutoff).bound())
            assertEquals(expected("top"), FuzzySearch.extractTop(query, choices, limit, cutoff).pairs())
            assertEquals(expected("top"), FuzzySearch.extractTop(query, items, text, limit, cutoff).bound())
            val one = case.getValue("one")
            if (one is JsonNull) {
                assertFailsWith<NoSuchElementException> { FuzzySearch.extractOne(query, choices) }
            } else {
                val best = one.jsonArray.map { it.jsonPrimitive.int }
                assertEquals(best, listOf(FuzzySearch.extractOne(query, choices)).pairs().single())
                assertEquals(best, listOf(FuzzySearch.extractOne(query, items, text)).bound().single())
            }
        }
    }

    @Test fun `edit steps and matching blocks are the same`() {
        for (case in cases("edits")) {
            val a = case.text("a")
            val b = case.text("b")
            assertEquals(case.text("steps"), DiffUtils.getEditOps(a, b).contentToString())
            assertEquals(case.text("blocks"), DiffUtils.getMatchingBlocks(a, b).contentToString())
            assertEquals(case.number("replacing"), DiffUtils.levEditDistance(a, b, 0))
            assertEquals(case.number("distance"), DiffUtils.levEditDistance(a, b, 1))
        }
    }

    @Test fun `asking for no choices gives none`() {
        assertEquals(emptyList(), FuzzySearch.extractTop("night", listOf("night", "day"), 0))
    }

    @Test fun `titles match the same on a Mac set to Turkish`() {
        val before = Locale.getDefault()
        Locale.setDefault(Locale.forLanguageTag("tr"))
        try {
            assertEquals(100, FuzzySearch.weightedRatio("NIGHT IN ISTANBUL", "night in istanbul"))
        } finally {
            Locale.setDefault(before)
        }
    }

    /** As in an extension: a DEX file that names every recorded member, translated, loaded and run. */
    @Test fun `an extension reaches every class, method and field`() {
        val members = recorded.getValue("members").jsonArray.map { Member(it.jsonPrimitive.content.split(' ')) }
        val (types, used) = members.partition { it.isType }
        assertEquals(24 to 155, types.size to used.size)
        for (type in types) type.checkType()

        val abstract = types.filter { it.kind == "abstract" }.map { it.owner }.toSet()
        val interfaces = types.filter { it.kind == "interface" }.map { it.owner }.toSet()
        val translated = DexTranslator.translate(Caller(used, abstract, interfaces), { _, _ -> "java/lang/Object" }) { "${it.name} failed" }
        assertEquals(emptyList(), translated.failed)
        val classes = ZipInputStream(translated.jar.inputStream()).use { zip ->
            generateSequence { zip.nextEntry }.associate { it.name.removeSuffix(".class").replace('/', '.') to zip.readBytes() }
        }
        val caller = object : ClassLoader(javaClass.classLoader) {
            override fun findClass(name: String): Class<*> {
                val bytes = classes[name] ?: throw ClassNotFoundException(name)
                return defineClass(name, bytes, 0, bytes.size)
            }
        }.loadClass("gen.Caller")

        val unreachable = used.mapIndexedNotNull { index, member ->
            try {
                val result = caller.methods.single { it.name == "call$index" }.invoke(null, *member.arguments().toTypedArray())
                if (result == null && member.returned != "V") "$member gave nothing" else null
            } catch (failure: InvocationTargetException) {
                "$member: ${failure.targetException}"
            }
        }
        assertEquals(emptyList(), unreachable)
    }
}

/** A line such as `static owner name (I)V`, or `class name parents…`. Methods and fields that aren't static take their object first. */
private class Member(private val words: List<String>) {
    val kind = words[0]
    val owner = words[1]
    val isType = kind in setOf("class", "abstract", "interface")
    val name get() = words[2]
    val descriptor get() = words[3]
    val isField get() = kind.endsWith("field")
    val isStatic get() = kind.startsWith("static")
    val isConstructor get() = name == "<init>"

    val own: List<String> get() = if (isField) emptyList() else Type.getArgumentTypes(descriptor).map { it.descriptor }
    val parameters: List<String> get() = if (isStatic || isConstructor) own else listOf("L$owner;") + own
    val returned: String get() = when {
        isConstructor -> "L$owner;"
        isField -> descriptor
        else -> Type.getReturnType(descriptor).descriptor
    }

    fun checkType() {
        val type = Class.forName(owner.replace('/', '.'))
        assertTrue(Modifier.isPublic(type.modifiers), owner)
        assertEquals(kind == "interface", type.isInterface, owner)
        assertEquals(kind != "class", Modifier.isAbstract(type.modifiers), owner)
        for (parent in words.drop(2)) assertTrue(Class.forName(parent.replace('/', '.')).isAssignableFrom(type), "$owner is no $parent")
    }

    fun arguments(): List<Any> = parameters.map { type ->
        when (type) {
            "I" -> 1
            "Ljava/lang/String;" -> if (name == "valueOf") "KEEP" else "night train"
            "Ljava/lang/Object;" -> if (name == "compareTo") sample(owner) else "night train"
            "Ljava/util/Collection;" -> listOf("train night", "day")
            "Ljava/util/List;" -> listOf(2, 1, 3)
            "[Lme/xdrop/diffutils/structs/OpCode;" -> emptyArray<OpCode>()
            else -> sample(type.removeSurrounding("L", ";"))
        }
    }

    private fun sample(type: String): Any = when (type.substringAfterLast('/')) {
        "StringProcessor", "NoProcess" -> NoProcess()
        "DefaultStringProcessor" -> DefaultStringProcessor()
        "ToStringFunction", "DefaultStringFunction" -> DefaultStringFunction()
        "Applicable", "Ratio", "SimpleRatio" -> SimpleRatio()
        "PartialRatio" -> PartialRatio()
        "BasicAlgorithm", "RatioAlgorithm", "TokenSort" -> TokenSort()
        "TokenSet" -> TokenSet()
        "WeightedRatio" -> WeightedRatio()
        "Extractor" -> Extractor()
        "ExtractedResult" -> ExtractedResult("night", 1, 0)
        "BoundExtractedResult" -> BoundExtractedResult("night", "night", 1, 0)
        "EditOp" -> EditOp().apply { this.type = EditType.KEEP }
        "OpCode" -> OpCode().apply { this.type = EditType.KEEP }
        "MatchingBlock" -> MatchingBlock()
        else -> error("No sample of $type")
    }

    override fun toString() = words.joinToString(" ")
}

/** A DEX file with one static method per member that uses it, and a subclass for each constructor of an abstract class. */
private class Caller(private val members: List<Member>, private val abstract: Set<String>, private val interfaces: Set<String>) :
    BaseDexFileReader {
    private val self = "Lgen/Caller;"
    private fun created(index: Int) = members[index].let { if (it.owner in abstract) "Lgen/Child$index;" else "L${it.owner};" }

    override fun getDexVersion() = 35
    override fun getClassNames() = listOf(self) + members.indices.filter { needsChild(it) }.map(::created)
    override fun accept(visitor: DexFileVisitor) = accept(visitor, 0)
    override fun accept(visitor: DexFileVisitor, config: Int) {
        visitor.visitDexFileVersion(dexVersion)
        for (index in classNames.indices) accept(visitor, index, config)
    }

    override fun accept(visitor: DexFileVisitor, classIdx: Int, config: Int) {
        val name = classNames[classIdx]
        if (name == self) {
            val type = visitor.visit(PUBLIC, self, "Ljava/lang/Object;", null) ?: return
            members.forEachIndexed { index, member ->
                type.method(PUBLIC or STATIC, Method(self, "call$index", member.parameters.toTypedArray(), member.returned), member.parameters.size) {
                    use(index, member)
                }
            }
            type.visitEnd()
        } else {
            val member = members[members.indices.first { needsChild(it) && created(it) == name }]
            val type = visitor.visit(PUBLIC, name, "L${member.owner};", null) ?: return
            type.method(PUBLIC or CONSTRUCTOR, Method(name, "<init>", member.own.toTypedArray(), "V"), member.own.size + 1) {
                invoke(Op.INVOKE_DIRECT, member.own.size + 1, Method("L${member.owner};", "<init>", member.own.toTypedArray(), "V"))
                visitStmt0R(Op.RETURN_VOID)
            }
            type.visitEnd()
        }
    }

    private fun needsChild(index: Int) = members[index].isConstructor && members[index].owner in abstract

    private fun DexClassVisitor.method(access: Int, method: Method, parameters: Int, body: DexCodeVisitor.() -> Unit) {
        val visitor = visitMethod(access, method) ?: return
        visitor.visitCode()?.run {
            visitRegister(LOCALS + parameters)
            body()
            visitEnd()
        }
        visitor.visitEnd()
    }

    /** The parameters are the registers after the locals, in order. */
    private fun DexCodeVisitor.invoke(op: Op, count: Int, method: Method, first: List<Int> = emptyList()) =
        visitMethodStmt(op, (first + List(count) { LOCALS + it }).toIntArray(), method)

    private fun DexCodeVisitor.use(index: Int, member: Member) {
        val owner = "L${member.owner};"
        val returned = member.returned
        if (member.isField) {
            val field = Field(owner, member.name, member.descriptor)
            if (member.isStatic) visitFieldStmt(pick(returned, Op.SGET, Op.SGET_BOOLEAN, Op.SGET_WIDE, Op.SGET_OBJECT), 0, -1, field)
            else visitFieldStmt(pick(returned, Op.IGET, Op.IGET_BOOLEAN, Op.IGET_WIDE, Op.IGET_OBJECT), 0, LOCALS, field)
        } else if (member.isConstructor) {
            visitTypeStmt(Op.NEW_INSTANCE, 0, -1, created(index))
            invoke(Op.INVOKE_DIRECT, member.own.size, Method(created(index), "<init>", member.own.toTypedArray(), "V"), listOf(0))
        } else {
            val op = when {
                member.isStatic -> if (member.parameters.size > 5) Op.INVOKE_STATIC_RANGE else Op.INVOKE_STATIC
                member.owner in interfaces -> Op.INVOKE_INTERFACE
                else -> if (member.parameters.size > 5) Op.INVOKE_VIRTUAL_RANGE else Op.INVOKE_VIRTUAL
            }
            invoke(op, member.parameters.size, Method(owner, member.name, member.own.toTypedArray(), returned))
            if (returned != "V") visitStmt1R(pick(returned, Op.MOVE_RESULT, Op.MOVE_RESULT, Op.MOVE_RESULT_WIDE, Op.MOVE_RESULT_OBJECT), 0)
        }
        if (returned == "V") visitStmt0R(Op.RETURN_VOID)
        else visitStmt1R(pick(returned, Op.RETURN, Op.RETURN, Op.RETURN_WIDE, Op.RETURN_OBJECT), 0)
    }

    private fun pick(type: String, int: Op, boolean: Op, double: Op, reference: Op) = when (type) {
        "I" -> int
        "Z" -> boolean
        "D" -> double
        else -> reference
    }

    private companion object {
        const val PUBLIC = 0x1
        const val STATIC = 0x8
        const val CONSTRUCTOR = 0x10000
        const val LOCALS = 2
    }
}
