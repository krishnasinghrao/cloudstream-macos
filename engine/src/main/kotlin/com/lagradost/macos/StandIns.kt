package com.lagradost.macos

import org.objectweb.asm.AnnotationVisitor
import org.objectweb.asm.ClassReader
import org.objectweb.asm.ClassVisitor
import org.objectweb.asm.ClassWriter
import org.objectweb.asm.MethodVisitor
import org.objectweb.asm.Opcodes
import org.objectweb.asm.Type

/**
 * Fills in the Android and AndroidX types and members an extension's own code
 * names and this engine lacks (ADR 0029).
 *
 * The JVM refuses a class when a type it names is missing, so one settings
 * screen or dialog could stop a whole extension, although the Mac never shows
 * it. A missing type becomes an empty class of the right kind and parent, with
 * just the members the extension uses. A missing member of a type the engine
 * does have is called through one generated class ([CALLS]). Constructors that
 * R8 removed from the extension's own classes are added again, since the JVM
 * can't do without them.
 *
 * What a filled-in member does depends on what it is for. One that only puts
 * something on a screen does nothing and answers null, zero, false, an empty
 * array or, in a chain of calls, the object itself. Any other throws an error
 * that names it ([MissingPart]). Code loading (dalvik) is never filled in.
 * An extension whose start-up or provider code needs that, or the app's
 * repository manager, is still refused with the reason
 * ([CompatibilityAssessment.impossibleReason]).
 */
internal object StandIns {
    /** The generated class that missing members of existing types are called through. */
    const val CALLS = "com/lagradost/macos/standin/Calls"
    /** On every generated class; on a method of [CALLS] it carries the member that is missing. */
    const val MARK = "Lcom/lagradost/macos/StandIn;"
    private const val COMPOSE_STABILITY = "\$stable"
    private const val ENUM = "java/lang/Enum"

    private val FILLABLE = listOf("android/", "androidx/", "com/google/android/", "com/lagradost/cloudstream3/", "coil/", "coil3/", "org/xmlpull/")
    private val NEVER = listOf("dalvik/") + RuntimeProfile.ANNOTATION_PACKAGES

    /** Types, and members of others, that only draw, lay out or announce something, or listen for events that never come. */
    private val SCREEN = listOf(
        "android/view/", "android/widget/", "android/graphics/", "android/animation/", "android/transition/", "android/text/",
        "android/preference/", "android/content/res/", "android/content/DialogInterface",
        "android/app/Activity", "android/app/AlertDialog", "android/app/Application", "android/app/Dialog", "android/app/Fragment",
        "android/app/Notification", "android/app/ProgressDialog", "android/app/DatePickerDialog", "android/app/TimePickerDialog",
        "android/util/AttributeSet", "android/util/DisplayMetrics", "android/util/TypedValue", "android/util/StateSet", "android/R\$",
        "android/webkit/WebChromeClient", "android/webkit/WebSettings", "android/webkit/WebView",
        "android/content/Context.getColor", "android/content/Context.getDisplay", "android/content/Context.getDrawable",
        "android/content/Context.getTheme", "android/content/Context.obtainStyledAttributes", "android/content/Context.registerReceiver",
        "android/content/Context.unregisterReceiver", "android/content/Context.sendBroadcast", "android/content/Clip",
        "androidx/activity/", "androidx/appcompat/", "androidx/cardview/", "androidx/compose/", "androidx/constraintlayout/",
        "androidx/coordinatorlayout/", "androidx/core/app/", "androidx/core/content/res/", "androidx/core/content/ContextCompat",
        "androidx/core/graphics/", "androidx/core/text/", "androidx/core/view/", "androidx/core/widget/", "androidx/customview/",
        "androidx/drawerlayout/", "androidx/dynamicanimation/", "androidx/fragment/", "androidx/gridlayout/", "androidx/interpolator/",
        "androidx/leanback/", "androidx/lifecycle/", "androidx/mediarouter/app/", "androidx/navigation/", "androidx/palette/",
        "androidx/preference/", "androidx/recyclerview/", "androidx/savedstate/", "androidx/slidingpanelayout/",
        "androidx/swiperefreshlayout/", "androidx/transition/", "androidx/vectordrawable/", "androidx/viewbinding/",
        "androidx/viewpager/", "androidx/viewpager2/", "androidx/window/", "com/google/android/material/", "coil/", "coil3/",
        "com/lagradost/cloudstream3/R\$", "com/lagradost/cloudstream3/databinding/", "com/lagradost/cloudstream3/ui/",
        "com/lagradost/cloudstream3/utils/ImageLoader", "com/lagradost/cloudstream3/utils/SingleSelectionHelper",
        "com/lagradost/cloudstream3/utils/UIHelper",
    )
    /** What among those does more: it loads titles, links or pages, turns text into other text, or says what is allowed. */
    private val SCREEN_WORK = listOf("com/lagradost/cloudstream3/ui/APIRepository", "com/lagradost/cloudstream3/ui/player/",
        "com/lagradost/cloudstream3/ui/result/", "android/webkit/WebView.post", "android/webkit/WebView.createWebMessageChannel",
        "android/webkit/WebView.save", "android/webkit/WebView.restore", "androidx/core/content/ContextCompat.checkSelfPermission",
        "androidx/core/app/ActivityCompat.checkSelfPermission", "android/text/Html.", "android/text/TextUtils.", "android/text/format/",
        "androidx/core/text/HtmlCompat", "androidx/core/text/TextUtilsCompat", "android/app/ActivityManager", "android/app/ActivityThread",
        "android/app/ApplicationExitInfo", "android/app/ApplicationPackageManager")

    /** Whether [symbol] (a type, or `type.member`) does nothing when filled in. Every other member throws. */
    fun isScreen(symbol: String): Boolean = SCREEN.any(symbol::startsWith) && SCREEN_WORK.none(symbol::startsWith)

    private fun isFillable(type: String): Boolean = FILLABLE.any(type::startsWith) && NEVER.none(type::startsWith)
    /** Members missing from the app's own types stay linkage errors: they mean another version of its library. */
    private fun isAndroid(type: String): Boolean = isFillable(type) && !type.startsWith("com/lagradost/") && !type.startsWith("android/content/pm/")

    private data class Member(val owner: String, val name: String, val descriptor: String, val field: Boolean)

    private enum class Kind { CLASS, INTERFACE, ENUM }

    private class StandIn(val name: String, val kind: Kind) {
        var parent = HostTypes.OBJECT
        var interfaces = emptyList<String>()
        /** Name and descriptor, and whether it is static. */
        val methods = linkedMapOf<Pair<String, String>, Boolean>()
        val fields = linkedMapOf<Pair<String, String>, Boolean>()
        val shape by lazy { HostTypes.Shape(if (kind == Kind.INTERFACE) Opcodes.ACC_INTERFACE else 0, parent, interfaces) }
    }

    /** Where a missing member belongs: in the stand-in [type], or, for a type the engine has, behind [CALLS]. */
    private class Place(val type: String, val standIn: StandIn?)

    /**
     * Fills in what the classes in [dexes] (one map of JAR entries for each DEX
     * file) name and nothing provides. Generated classes go into the first.
     */
    fun fill(dexes: List<MutableMap<String, ByteArray>>) = Filling(dexes).run()

    private class Filling(private val dexes: List<MutableMap<String, ByteArray>>) {
        private val own = HashMap<String, HostTypes.Shape>()
        private val standIns = sortedMapOf<String, StandIn>()
        private val places = HashMap<Member, Place>()
        /** Constructors R8 removed from the extension's own classes, which only called the parent's: class to descriptors. */
        private val dropped = linkedMapOf<String, MutableSet<String>>()
        /** Member and the kind of access (an opcode) to its method in [CALLS]. */
        private val calls = linkedMapOf<Pair<Int, Member>, String>()

        fun run() {
            val types = HashSet<String>()
            val members = HashSet<Member>()
            val users = HashMap<Member, MutableList<Pair<MutableMap<String, ByteArray>, String>>>()
            val calledInterfaces = HashSet<String>()
            val homes = HashMap<String, Pair<MutableMap<String, ByteArray>, String>>()
            for (entries in dexes) for ((file, bytes) in entries) {
                if (!file.endsWith(".class")) continue
                val reader = ClassReader(bytes)
                val shape = HostTypes.read(reader)
                if (own.putIfAbsent(reader.className, shape) == null) homes[reader.className] = entries to file
                (shape.methods + shape.fields).forEach { typesIn(it.descriptor, types) }
                references(reader, types) { member, viaInterface ->
                    if (viaInterface) calledInterfaces += member.owner
                    // The JDK has all its members, and most references are to it or to the extension's own classes.
                    if (RuntimeProfile.PLATFORM_PACKAGES.none(member.owner::startsWith)) {
                        members += member
                        users.getOrPut(member) { mutableListOf() } += entries to file
                    }
                }
            }
            require(CALLS !in own) { "The extension defines a class of the engine: $CALLS" }
            val implemented = own.values.flatMapTo(HashSet()) { it.interfaces }
            val extended = own.values.mapNotNullTo(HashSet()) { it.parent }
            for (type in types) {
                if (!isFillable(type) || type in own || HostTypes.provided(type) != null) continue
                val known = HostTypes.android(type)
                standIns[type] = StandIn(type, when {
                    known?.parent == ENUM || Member(type, "values", "()[L$type;", false) in members -> Kind.ENUM
                    known != null -> if (known.isInterface) Kind.INTERFACE else Kind.CLASS
                    type !in extended && (type in implemented || type in calledInterfaces) -> Kind.INTERFACE
                    else -> Kind.CLASS
                })
            }
            standIns.values.forEach { standIn ->
                standIn.parent = parentOf(standIn)
                standIn.interfaces = HostTypes.android(standIn.name)?.interfaces.orEmpty().filter {
                    standIns[it]?.let { other -> other.kind == Kind.INTERFACE } ?: (own[it] ?: HostTypes.provided(it))?.isInterface ?: false
                }
            }
            members.forEach { member ->
                placeOf(member)?.let { places[member] = it }
                if (member.name == "<init>" && member.owner in own) hasConstructor(member.owner, member.descriptor)
            }
            // Only the instructions show whether a member is static, and only classes that use a missing one are read again.
            places.keys.flatMap { users.getValue(it) }.distinct().forEach { (entries, file) ->
                rewrite(entries.getValue(file))?.let { entries[file] = it }
            }
            dropped.forEach { (type, descriptors) ->
                val (entries, file) = homes.getValue(type)
                entries[file] = withConstructors(entries.getValue(file), own.getValue(type).parent!!, descriptors)
            }
            val first = dexes.first()
            standIns.values.forEach { first["${it.name}.class"] = generate(it) }
            if (calls.isNotEmpty()) first["$CALLS.class"] = generateCalls()
        }

        /** The nearest known parent that exists at run time and can be extended. */
        private fun parentOf(standIn: StandIn): String {
            if (standIn.kind == Kind.ENUM) return ENUM
            if (standIn.kind == Kind.INTERFACE) return HostTypes.OBJECT
            // The JVM refuses to throw or catch anything else.
            if (HostTypes.android(standIn.name) == null && standIn.name.endsWith("Exception")) return "java/lang/Exception"
            return generateSequence(HostTypes.android(standIn.name)?.parent) { HostTypes.android(it)?.parent }.take(HostTypes.MAX_DEPTH).firstOrNull {
                standIns[it]?.let { other -> other.kind == Kind.CLASS }
                    ?: (own[it] ?: HostTypes.provided(it))?.let { shape -> !shape.isFinal && !shape.isInterface && constructors(shape).isNotEmpty() }
                    ?: false
            } ?: HostTypes.OBJECT
        }

        /** Whether [type] has this constructor, or gets it back because its parent has it. */
        private fun hasConstructor(type: String, descriptor: String): Boolean {
            val shape = own[type]
            if (shape == null) {
                standIns[type]?.let { it.methods["<init>" to descriptor] = false; return true }
                return HostTypes.provided(type)?.let(::constructors)?.contains(descriptor) == true
            }
            if (shape.methods.any { it.name == "<init>" && it.descriptor == descriptor } || dropped[type]?.contains(descriptor) == true) return true
            val parent = shape.parent ?: return false
            return parent != type && hasConstructor(parent, descriptor).also { if (it) dropped.getOrPut(type) { linkedSetOf() } += descriptor }
        }

        private fun withConstructors(input: ByteArray, parent: String, descriptors: Set<String>): ByteArray {
            val reader = ClassReader(input)
            val writer = ClassWriter(reader, 0)
            reader.accept(object : ClassVisitor(Opcodes.ASM9, writer) {
                override fun visitEnd() {
                    for (descriptor in descriptors) super.visitMethod(Opcodes.ACC_PUBLIC, "<init>", descriptor, null, null).apply {
                        visitCode()
                        visitVarInsn(Opcodes.ALOAD, 0)
                        var next = 1
                        Type.getArgumentTypes(descriptor).forEach { visitVarInsn(it.getOpcode(Opcodes.ILOAD), next); next += it.size }
                        visitMethodInsn(Opcodes.INVOKESPECIAL, parent, "<init>", descriptor, false)
                        visitInsn(Opcodes.RETURN)
                        visitMaxs(next, next)
                        visitEnd()
                    }
                    super.visitEnd()
                }
            }, 0)
            return writer.toByteArray()
        }

        /** Null when the member exists, or when nothing certain can be said about it. */
        private fun placeOf(member: Member): Place? {
            if (member.name == "<init>") return when {
                standIns[member.owner] != null -> Place(member.owner, standIns[member.owner])
                member.owner in own || !isAndroid(member.owner) -> null
                else -> HostTypes.provided(member.owner)?.takeIf { shape -> shape.methods.none { it.name == "<init>" && it.descriptor == member.descriptor } }
                    ?.let { Place(member.owner, null) }
            }
            var place: Place? = null
            val waiting = ArrayDeque(listOf(member.owner))
            val seen = HashSet<String>()
            while (waiting.isNotEmpty()) {
                val type = waiting.removeFirst()
                if (!seen.add(type)) continue
                val standIn = standIns[type]
                val shape = own[type] ?: standIn?.shape ?: HostTypes.provided(type) ?: return null
                val declared = if (member.field) shape.fields else shape.methods
                if (declared.any { it.name == member.name && it.descriptor == member.descriptor }) return null
                // The parent class comes before the interfaces, as the JVM looks members up.
                shape.parents.asReversed().forEach(waiting::addFirst)
                if (place == null && type !in own && (standIn != null || isAndroid(type))) place = Place(type, standIn)
            }
            return place
        }

        /** Notes how the class uses missing members; returns its new bytes when calls had to be redirected. */
        private fun rewrite(input: ByteArray): ByteArray? {
            val reader = ClassReader(input)
            val writer = ClassWriter(reader, 0)
            var changed = false
            reader.accept(object : ClassVisitor(Opcodes.ASM9, writer) {
                override fun visitMethod(access: Int, name: String, descriptor: String, signature: String?, exceptions: Array<out String>?): MethodVisitor {
                    val code = super.visitMethod(access, name, descriptor, signature, exceptions)
                    return object : MethodVisitor(Opcodes.ASM9, code) {
                        private fun redirect(opcode: Int, member: Member, descriptor: String) {
                            changed = true
                            val method = calls.getOrPut(opcode to member) { "${member.name.replace(UNSAFE_NAME, "_")}_${calls.size}" }
                            super.visitMethodInsn(Opcodes.INVOKESTATIC, CALLS, method, descriptor, false)
                        }

                        override fun visitMethodInsn(opcode: Int, owner: String, name: String, descriptor: String, isInterface: Boolean) {
                            val member = Member(owner, name, descriptor, field = false)
                            val place = places[member]
                            when {
                                place == null -> super.visitMethodInsn(opcode, owner, name, descriptor, isInterface)
                                place.standIn != null -> {
                                    place.standIn.methods[name to descriptor] = opcode == Opcodes.INVOKESTATIC
                                    super.visitMethodInsn(opcode, owner, name, descriptor, isInterface)
                                }
                                name == "<init>" -> {
                                    val shorter = shorterConstructor(owner, descriptor)
                                    if (shorter != null) {
                                        changed = true
                                        Type.getArgumentTypes(descriptor).drop(Type.getArgumentTypes(shorter).size).asReversed()
                                            .forEach { super.visitInsn(if (it.size == 2) Opcodes.POP2 else Opcodes.POP) }
                                    }
                                    super.visitMethodInsn(opcode, owner, name, shorter ?: descriptor, isInterface)
                                }
                                else -> redirect(opcode, member, callDescriptor(opcode, member))
                            }
                        }

                        override fun visitFieldInsn(opcode: Int, owner: String, name: String, descriptor: String) {
                            val member = Member(owner, name, descriptor, field = true)
                            val place = places[member]
                            val static = opcode == Opcodes.GETSTATIC || opcode == Opcodes.PUTSTATIC
                            when {
                                place == null -> super.visitFieldInsn(opcode, owner, name, descriptor)
                                // A value nobody ever set must not pass for a real one.
                                place.standIn == null || static && !isScreen("${place.type}.$name") && name != COMPOSE_STABILITY && !holdsItself(place.standIn, descriptor) ->
                                    redirect(opcode, member, callDescriptor(opcode, member))
                                else -> {
                                    place.standIn.fields[name to descriptor] = static
                                    super.visitFieldInsn(opcode, owner, name, descriptor)
                                }
                            }
                        }
                    }
                }
            }, 0)
            return if (changed) writer.toByteArray() else null
        }

        /** Extra arguments of a view's constructor (attributes, a style) say how it looks, so the constructor without them will do. */
        private fun shorterConstructor(owner: String, descriptor: String): String? {
            if (!isScreen(owner)) return null
            val arguments = Type.getArgumentTypes(descriptor).toList()
            return HostTypes.provided(owner)?.let(::constructors).orEmpty()
                .filter { Type.getArgumentTypes(it).let { shorter -> shorter.isNotEmpty() && arguments.take(shorter.size) == shorter.toList() } }
                .maxByOrNull { Type.getArgumentTypes(it).size }
        }

        /** A singleton, a companion or an enum constant: the field holds its own type, or one nested in it. */
        private fun holdsItself(standIn: StandIn, descriptor: String): Boolean {
            val type = descriptor.removePrefix("L").removeSuffix(";")
            return type == standIn.name && standIn.kind != Kind.INTERFACE ||
                type.startsWith("${standIn.name}$") && standIns[type]?.kind == Kind.CLASS
        }

        private fun generate(standIn: StandIn): ByteArray {
            val writer = ClassWriter(ClassWriter.COMPUTE_MAXS)
            val access = Opcodes.ACC_PUBLIC or when (standIn.kind) {
                Kind.CLASS -> Opcodes.ACC_SUPER
                Kind.INTERFACE -> Opcodes.ACC_INTERFACE or Opcodes.ACC_ABSTRACT
                Kind.ENUM -> Opcodes.ACC_SUPER or Opcodes.ACC_ENUM or Opcodes.ACC_FINAL
            }
            writer.visit(Opcodes.V1_8, access, standIn.name, null, standIn.parent, standIn.interfaces.toTypedArray())
            writer.visitAnnotation(MARK, false).visitEnd()
            standIn.fields.forEach { (field, static) ->
                val flags = if (static) Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC or (if (standIn.kind == Kind.INTERFACE) Opcodes.ACC_FINAL else 0)
                else Opcodes.ACC_PUBLIC
                writer.visitField(flags, field.first, field.second, null, null).visitEnd()
            }
            val constants = standIn.fields.filterValues { it }.keys.filter { holdsItself(standIn, it.second) }
            if (standIn.kind == Kind.CLASS) {
                val constructors = standIn.methods.keys.filter { it.first == "<init>" }.map { it.second } + "()V"
                constructors.distinct().forEach { constructor(writer, standIn.parent, it) }
            } else if (standIn.kind == Kind.ENUM) {
                constructor(writer, ENUM, ENUM_CONSTRUCTOR)
                enumLookups(writer, standIn, constants.map { it.first })
            }
            if (constants.isNotEmpty()) method(writer, Opcodes.ACC_STATIC, "<clinit>", "()V") {
                constants.forEachIndexed { index, (name, descriptor) ->
                    val type = Type.getType(descriptor).internalName
                    visitTypeInsn(Opcodes.NEW, type)
                    visitInsn(Opcodes.DUP)
                    if (standIn.kind == Kind.ENUM && type == standIn.name) {
                        visitLdcInsn(name)
                        visitLdcInsn(index)
                        visitMethodInsn(Opcodes.INVOKESPECIAL, type, "<init>", ENUM_CONSTRUCTOR, false)
                    } else visitMethodInsn(Opcodes.INVOKESPECIAL, type, "<init>", "()V", false)
                    visitFieldInsn(Opcodes.PUTSTATIC, standIn.name, name, descriptor)
                }
                visitInsn(Opcodes.RETURN)
            }
            for ((signature, static) in standIn.methods) {
                val (name, descriptor) = signature
                if (name == "<init>" || standIn.kind == Kind.ENUM && isEnumLookup(standIn, signature)) continue
                method(writer, Opcodes.ACC_PUBLIC or (if (static) Opcodes.ACC_STATIC else 0), name, descriptor) {
                    answer(this, standIn.name, name, Type.getReturnType(descriptor), receiver = standIn.name.takeIf { !static })
                }
            }
            writer.visitEnd()
            return writer.toByteArray()
        }

        private fun isEnumLookup(standIn: StandIn, method: Pair<String, String>) =
            method == "values" to "()[L${standIn.name};" || method == "valueOf" to "(Ljava/lang/String;)L${standIn.name};"

        /** `values()` and `valueOf()`, over the constants the extension names. */
        private fun enumLookups(writer: ClassWriter, standIn: StandIn, constants: List<String>) {
            val descriptor = "L${standIn.name};"
            method(writer, Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, "values", "()[$descriptor") {
                visitLdcInsn(constants.size)
                visitTypeInsn(Opcodes.ANEWARRAY, standIn.name)
                constants.forEachIndexed { index, name ->
                    visitInsn(Opcodes.DUP)
                    visitLdcInsn(index)
                    visitFieldInsn(Opcodes.GETSTATIC, standIn.name, name, descriptor)
                    visitInsn(Opcodes.AASTORE)
                }
                visitInsn(Opcodes.ARETURN)
            }
            method(writer, Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, "valueOf", "(Ljava/lang/String;)$descriptor") {
                visitLdcInsn(Type.getObjectType(standIn.name))
                visitVarInsn(Opcodes.ALOAD, 0)
                visitMethodInsn(Opcodes.INVOKESTATIC, ENUM, "valueOf", "(Ljava/lang/Class;Ljava/lang/String;)Ljava/lang/Enum;", false)
                visitTypeInsn(Opcodes.CHECKCAST, standIn.name)
                visitInsn(Opcodes.ARETURN)
            }
        }

        /** A constructor that hands the parent what it asks for from its own arguments, and nothing where it has none. */
        private fun constructor(writer: ClassWriter, parent: String, descriptor: String) {
            val arguments = Type.getArgumentTypes(descriptor)
            fun local(type: Type): Int? {
                var local = 1
                for (argument in arguments) { if (argument == type) return local; local += argument.size }
                return null
            }
            val target = when {
                parent in standIns -> "()V"
                else -> constructors(own[parent] ?: HostTypes.provided(parent)!!).let { all ->
                    all.firstOrNull { it == descriptor } ?: all.minWith(compareBy(
                        { candidate -> Type.getArgumentTypes(candidate).count { local(it) == null } },
                        { candidate -> -Type.getArgumentTypes(candidate).size }))
                }
            }
            method(writer, if (parent == ENUM) Opcodes.ACC_PRIVATE else Opcodes.ACC_PUBLIC, "<init>", descriptor) {
                visitVarInsn(Opcodes.ALOAD, 0)
                var next = 1
                Type.getArgumentTypes(target).forEach { type ->
                    val source = if (target == descriptor) next.also { next += type.size } else local(type)
                    if (source != null) visitVarInsn(type.getOpcode(Opcodes.ILOAD), source) else nothing(this, type)
                }
                visitMethodInsn(Opcodes.INVOKESPECIAL, parent, "<init>", target, false)
                visitInsn(Opcodes.RETURN)
            }
        }

        private fun generateCalls(): ByteArray {
            val writer = ClassWriter(ClassWriter.COMPUTE_MAXS)
            writer.visit(Opcodes.V1_8, Opcodes.ACC_PUBLIC or Opcodes.ACC_SUPER or Opcodes.ACC_FINAL, CALLS, null, HostTypes.OBJECT, null)
            writer.visitAnnotation(MARK, false).visitEnd()
            for ((use, method) in calls) {
                val (opcode, member) = use
                val place = places.getValue(member).type
                val descriptor = callDescriptor(opcode, member)
                val code = writer.visitMethod(Opcodes.ACC_PUBLIC or Opcodes.ACC_STATIC, method, descriptor, null, null)
                code.visitAnnotation(MARK, false).apply {
                    visit("value", "$place.${member.name}${if (member.field) ":" else ""}${member.descriptor}")
                    visitEnd()
                }
                code.visitCode()
                answer(code, place, member.name, Type.getReturnType(descriptor),
                    receiver = member.owner.takeIf { !member.field && opcode != Opcodes.INVOKESTATIC })
                code.visitMaxs(0, 0)
                code.visitEnd()
            }
            writer.visitEnd()
            return writer.toByteArray()
        }

        /** The body of a filled-in member of [type]: nothing, or an error that names it. */
        private fun answer(code: MethodVisitor, type: String, name: String, result: Type, receiver: String?) {
            if (!isScreen("$type.$name")) {
                code.visitLdcInsn("${type.replace('/', '.').replace('$', '.')}.$name")
                code.visitMethodInsn(Opcodes.INVOKESTATIC, "com/lagradost/macos/MissingPart", "failure", "(Ljava/lang/String;)Ljava/lang/Throwable;", false)
                code.visitInsn(Opcodes.ATHROW)
                return
            }
            if (receiver != null && result.sort == Type.OBJECT && isA(receiver, result.internalName)) code.visitVarInsn(Opcodes.ALOAD, 0)
            else nothing(code, result)
            code.visitInsn(result.getOpcode(Opcodes.IRETURN))
        }

        /** Whether [type] is certainly a [parent], other than by being an object. */
        private fun isA(type: String, parent: String): Boolean = parent != HostTypes.OBJECT &&
            generateSequence(type) { (own[it] ?: standIns[it]?.shape ?: HostTypes.provided(it))?.parent }.take(HostTypes.MAX_DEPTH).any { it == parent }
    }

    private val UNSAFE_NAME = Regex("[^A-Za-z0-9_]")
    private const val ENUM_CONSTRUCTOR = "(Ljava/lang/String;I)V"

    private fun callDescriptor(opcode: Int, member: Member): String {
        val receiver = "L${member.owner};"
        return when (opcode) {
            Opcodes.INVOKESTATIC -> member.descriptor
            Opcodes.GETSTATIC -> "()${member.descriptor}"
            Opcodes.PUTSTATIC -> "(${member.descriptor})V"
            Opcodes.GETFIELD -> "($receiver)${member.descriptor}"
            Opcodes.PUTFIELD -> "($receiver${member.descriptor})V"
            else -> "($receiver${member.descriptor.drop(1)}"
        }
    }

    /** Descriptors of the constructors a subclass in another package may call. */
    private fun constructors(shape: HostTypes.Shape): List<String> = shape.methods
        .filter { it.name == "<init>" && it.access and (Opcodes.ACC_PUBLIC or Opcodes.ACC_PROTECTED) != 0 && it.access and Opcodes.ACC_SYNTHETIC == 0 }
        .map { it.descriptor }

    private inline fun method(writer: ClassWriter, access: Int, name: String, descriptor: String, body: MethodVisitor.() -> Unit) {
        writer.visitMethod(access, name, descriptor, null, null).apply {
            visitCode()
            body()
            visitMaxs(0, 0)
            visitEnd()
        }
    }

    /** Pushes null, zero, false or an empty array; for void, nothing at all. */
    private fun nothing(code: MethodVisitor, type: Type) {
        when (type.sort) {
            Type.VOID -> Unit
            Type.LONG -> code.visitInsn(Opcodes.LCONST_0)
            Type.FLOAT -> code.visitInsn(Opcodes.FCONST_0)
            Type.DOUBLE -> code.visitInsn(Opcodes.DCONST_0)
            Type.OBJECT -> code.visitInsn(Opcodes.ACONST_NULL)
            Type.ARRAY -> {
                val element = Type.getType(type.descriptor.drop(1))
                code.visitInsn(Opcodes.ICONST_0)
                if (element.sort >= Type.ARRAY) code.visitTypeInsn(Opcodes.ANEWARRAY, element.internalName)
                else code.visitIntInsn(Opcodes.NEWARRAY, ARRAY_TYPES.getValue(element.sort))
            }
            else -> code.visitInsn(Opcodes.ICONST_0)
        }
    }

    private val ARRAY_TYPES = mapOf(Type.BOOLEAN to Opcodes.T_BOOLEAN, Type.CHAR to Opcodes.T_CHAR, Type.BYTE to Opcodes.T_BYTE,
        Type.SHORT to Opcodes.T_SHORT, Type.INT to Opcodes.T_INT, Type.FLOAT to Opcodes.T_FLOAT, Type.LONG to Opcodes.T_LONG, Type.DOUBLE to Opcodes.T_DOUBLE)

    /** Every type and member a class names, from its constant pool: far quicker than reading its code. */
    private fun references(reader: ClassReader, types: MutableSet<String>, member: (Member, viaInterface: Boolean) -> Unit) {
        val buffer = CharArray(reader.maxStringLength)
        for (index in 1 until reader.itemCount) {
            val at = reader.getItem(index)
            if (at == 0) continue
            when (val tag = reader.readByte(at - 1)) {
                CLASS -> reader.readUTF8(at, buffer)?.let { typesIn(Type.getObjectType(it).descriptor, types) }
                FIELD, METHOD, INTERFACE_METHOD -> {
                    val owner = reader.readClass(at, buffer)
                    if (owner.startsWith("[")) continue
                    val signature = reader.getItem(reader.readUnsignedShort(at + 2))
                    member(Member(owner, reader.readUTF8(signature, buffer), reader.readUTF8(signature + 2, buffer), tag == FIELD), tag == INTERFACE_METHOD)
                }
                NAME_AND_TYPE -> typesIn(reader.readUTF8(at + 2, buffer), types)
                METHOD_TYPE -> typesIn(reader.readUTF8(at, buffer), types)
            }
        }
    }

    private const val CLASS = 7
    private const val FIELD = 9
    private const val METHOD = 10
    private const val INTERFACE_METHOD = 11
    private const val NAME_AND_TYPE = 12
    private const val METHOD_TYPE = 16

    /** Adds the class names in a descriptor. */
    private fun typesIn(descriptor: String, into: MutableSet<String>) {
        var from = descriptor.indexOf('L')
        while (from >= 0) {
            val end = descriptor.indexOf(';', from)
            if (end < 0) return
            into += descriptor.substring(from + 1, end)
            from = descriptor.indexOf('L', end)
        }
    }

    /**
     * What a class in a translated JAR fills in: null for the extension's own,
     * and for a generated one the members behind its methods ([CALLS] only).
     */
    fun filledBy(reader: ClassReader): Map<String, String>? {
        var marked = false
        val members = HashMap<String, String>()
        reader.accept(object : ClassVisitor(Opcodes.ASM9) {
            override fun visitAnnotation(descriptor: String, visible: Boolean): AnnotationVisitor? {
                if (descriptor == MARK) marked = true
                return null
            }
            override fun visitMethod(access: Int, name: String, descriptor: String, signature: String?, exceptions: Array<out String>?) =
                if (!marked) null else object : MethodVisitor(Opcodes.ASM9) {
                    override fun visitAnnotation(descriptor: String, visible: Boolean) = object : AnnotationVisitor(Opcodes.ASM9) {
                        override fun visit(key: String?, value: Any?) { if (descriptor == MARK) members[name] = value.toString() }
                    }
                }
        }, ClassReader.SKIP_CODE or ClassReader.SKIP_DEBUG or ClassReader.SKIP_FRAMES)
        return members.takeIf { marked }
    }
}
