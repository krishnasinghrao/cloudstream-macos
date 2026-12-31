package com.lagradost.macos.dex;

import com.googlecode.d2j.DexConstants;
import com.googlecode.d2j.Method;
import com.googlecode.d2j.converter.IR2JConverter;
import com.googlecode.d2j.dex.ClassVisitorFactory;
import com.googlecode.d2j.dex.Dex2Asm;
import com.googlecode.d2j.dex.LambadaNameSafeClassAdapter;
import com.googlecode.d2j.node.DexClassNode;
import com.googlecode.d2j.node.DexFileNode;
import com.googlecode.d2j.node.DexMethodNode;
import com.googlecode.d2j.reader.BaseDexFileReader;
import com.googlecode.d2j.reader.DexFileReader;
import com.googlecode.dex2jar.ir.IrMethod;
import com.googlecode.dex2jar.ir.expr.Exprs;
import com.googlecode.dex2jar.ir.expr.InvokeExpr;
import com.googlecode.dex2jar.ir.expr.Local;
import com.googlecode.dex2jar.ir.expr.NewExpr;
import com.googlecode.dex2jar.ir.expr.Value;
import com.googlecode.dex2jar.ir.stmt.Stmt;
import com.googlecode.dex2jar.ir.ts.Transformer;
import com.googlecode.dex2jar.tools.Constants;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;
import org.objectweb.asm.ClassReader;
import org.objectweb.asm.ClassVisitor;
import org.objectweb.asm.ClassWriter;
import org.objectweb.asm.MethodVisitor;
import org.objectweb.asm.Opcodes;
import org.objectweb.asm.commons.CodeSizeEvaluator;
import org.objectweb.asm.tree.MethodNode;

/**
 * Translates DEX to JVM classes with dex2jar's passes, in place of its
 * {@code Dex2jar} front end, for three differences:
 *
 * <ul>
 * <li>The two passes that need a gigabyte for one large method are replaced
 *     ({@link CompactUnSsa}, {@link CompactRegisters}).</li>
 * <li>A method that can't be translated, or whose code is over the JVM's 64 KB,
 *     becomes a body that throws. dex2jar leaves it without code, and the JVM
 *     then refuses the whole class.</li>
 * <li>One class's code is in memory at a time.</li>
 * <li>DEX 037 and later becomes Java 8 classes, which the JVM accepts only with
 *     stack frames, so those are computed. Older DEX becomes Java 6 classes,
 *     which need none.</li>
 * <li>Code that R8 has optimized in ways Android allows and the JVM doesn't is
 *     put right: objects made with a parent's constructor, a local that
 *     {@code synchronized} shares with the second half of a long, and class
 *     flags that contradict each other.</li>
 * </ul>
 */
public final class DexTranslator {
    /** The JVM's limit for one method's code. */
    private static final int MAX_CODE_BYTES = 65_535;
    private static final int READER_CONFIG = DexFileReader.SKIP_DEBUG | DexFileReader.IGNORE_READ_EXCEPTION;

    /** The JAR, and the methods in it that throw because they could not be translated. */
    public static final class Result {
        public final byte[] jar;
        public final List<Method> failed;

        Result(byte[] jar, List<Method> failed) {
            this.jar = jar;
            this.failed = failed;
        }
    }

    /** The text of the exception a method throws when it could not be translated. */
    public interface Stubs {
        String message(Method method);
    }

    /** The nearest class that two types both extend. */
    public interface CommonParent {
        String of(String first, String second);
    }

    private DexTranslator() {}

    public static Result translate(BaseDexFileReader reader, CommonParent parents, Stubs stubs) throws IOException {
        // How classes nest is needed for each of them; their code is read one class at a time.
        DexFileNode outline = new DexFileNode();
        reader.accept(outline, READER_CONFIG | DexFileReader.SKIP_CODE);
        Map<String, byte[]> classes = new TreeMap<>();
        Translator translator = new Translator(stubs, new CompactUnSsa(), new CompactRegisters());
        translator.convertEach(reader, outline, name -> {
            ClassWriter writer = outline.dexVersion < DexConstants.DEX_037 ? new ClassWriter(ClassWriter.COMPUTE_MAXS)
                    : new ClassWriter(ClassWriter.COMPUTE_FRAMES) {
                        @Override
                        protected String getCommonSuperClass(String first, String second) {
                            return parents.of(first, second);
                        }
                    };
            LambadaNameSafeClassAdapter names = new LambadaNameSafeClassAdapter(writer, false);
            return new ClassVisitor(Constants.ASM_VERSION, names) {
                @Override
                public void visit(int version, int access, String name, String signature, String parent, String[] interfaces) {
                    super.visit(version, classAccess(access), name, signature, parent, interfaces);
                }

                @Override
                public void visitInnerClass(String name, String outer, String inner, int access) {
                    super.visitInnerClass(name, outer, inner, (access & Opcodes.ACC_ABSTRACT) != 0 ? access & ~Opcodes.ACC_FINAL : access);
                }

                @Override
                public void visitEnd() {
                    super.visitEnd();
                    classes.put(names.getClassName() + ".class", writer.toByteArray());
                }
            };
        });
        ByteArrayOutputStream jar = new ByteArrayOutputStream();
        try (ZipOutputStream zip = new ZipOutputStream(jar)) {
            for (Map.Entry<String, byte[]> entry : classes.entrySet()) {
                zip.putNextEntry(new ZipEntry(entry.getKey()));
                zip.write(entry.getValue());
                zip.closeEntry();
            }
        }
        return new Result(jar.toByteArray(), translator.failed);
    }

    /** The flags as Android reads them: an abstract class can't be final, and a protected one is open to all. */
    private static int classAccess(int access) {
        if ((access & Opcodes.ACC_ABSTRACT) != 0) access &= ~Opcodes.ACC_FINAL;
        if ((access & Opcodes.ACC_PROTECTED) != 0) access = access & ~Opcodes.ACC_PROTECTED | Opcodes.ACC_PUBLIC;
        return access;
    }

    /** dex2jar's passes, in the order its {@code Dex2jar} runs them. */
    static final class Translator extends Dex2Asm {
        /** Stands for the object a constructor is building; no type is called this. */
        private static final String THIS = "this";
        final List<Method> failed = new ArrayList<>();
        private final Stubs stubs;
        private final Transformer unSsa;
        private final Transformer registers;
        /** The parents of this DEX file's classes. */
        private final Map<String, String> parents = new HashMap<>();

        Translator(Stubs stubs, Transformer unSsa, Transformer registers) {
            this.stubs = stubs;
            this.unSsa = unSsa;
            this.registers = registers;
        }

        void convertEach(BaseDexFileReader reader, DexFileNode outline, ClassVisitorFactory classes) {
            Map<String, Clz> nesting = collectClzInfo(outline);
            for (DexClassNode node : outline.clzs) parents.put(node.className, node.superClass);
            int count = reader.getClassNames().size();
            for (int i = 0; i < count; i++) {
                DexFileNode one = new DexFileNode();
                reader.accept(one, i, READER_CONFIG);
                for (DexClassNode node : one.clzs) convertClass(outline.dexVersion, node, classes, nesting);
            }
        }

        @Override
        public void convertCode(DexMethodNode method, MethodVisitor visitor, ClzCtx context) {
            MethodNode code = empty(method);
            boolean translated;
            try {
                super.convertCode(method, code, context);
                CodeSizeEvaluator size = new CodeSizeEvaluator(null);
                code.accept(size);
                translated = size.getMaxSize() <= MAX_CODE_BYTES || size.getMinSize() <= MAX_CODE_BYTES && writtenSize(code) <= MAX_CODE_BYTES;
            } catch (RuntimeException | StackOverflowError failure) {
                // Malformed or unusual code: only this method is lost.
                translated = false;
            }
            method.codeNode = null;
            if (!translated) {
                failed.add(method.method);
                code = empty(method);
                code.visitTypeInsn(Opcodes.NEW, "java/lang/UnsupportedOperationException");
                code.visitInsn(Opcodes.DUP);
                code.visitLdcInsn(stubs.message(method.method));
                code.visitMethodInsn(Opcodes.INVOKESPECIAL, "java/lang/UnsupportedOperationException", "<init>", "(Ljava/lang/String;)V", false);
                code.visitInsn(Opcodes.ATHROW);
            }
            code.accept(visitor);
        }

        /**
         * The JVM's limit is on the code as written; the estimate counts every
         * jump and constant at its widest. dex2jar's writer doesn't refuse a
         * method that is too large, so its size is read from what it wrote.
         */
        private static int writtenSize(MethodNode code) {
            ClassWriter alone = new ClassWriter(ClassWriter.COMPUTE_MAXS);
            alone.visit(Opcodes.V1_6, Opcodes.ACC_PUBLIC, "alone", null, "java/lang/Object", null);
            // Its own class holds many constants, so they take the wide form there. In a nearly empty
            // one they would be short, and a method could pass that then breaks its whole class.
            for (int i = 0; i < 256; i++) alone.newUTF8("\u0000" + i);
            code.accept(alone);
            alone.visitEnd();
            byte[] written = alone.toByteArray();
            // After the class's own names come no interface, no field and one method, whose code is its first attribute.
            return ByteBuffer.wrap(written).getInt(new ClassReader(written).header + 30);
        }

        private static MethodNode empty(DexMethodNode method) {
            return new MethodNode(Constants.ASM_VERSION, method.access, method.method.getName(), method.method.getDesc(), null, null);
        }

        @Override
        public void optimize(IrMethod method) {
            T_CLEAN_LABEL.transform(method);
            removeDeadCode(method);
            T_ZERO.transform(method);
            if (T_NPE.transformReportChanged(method)) removeDeadCode(method);
            constructOwnType(method);
            T_NEW.transform(method);
            T_FILL_ARRAY.transform(method);
            T_AGG.transform(method);
            T_MULTI_ARRAY.transform(method);
            T_VOID_INVOKE.transform(method);
            removeDeadCode(method);
            T_TYPE.transform(method);
            unSsa.transform(method);
            registers.transform(method);
            T_TRIM_EX.transform(method);
        }

        /**
         * R8 drops a constructor that only calls its parent's, and then calls
         * the parent's itself, on a new object or from a constructor of a
         * subclass. The JVM wants the object's own constructor called, or that
         * of the class right above; StandIns adds the one that was dropped.
         */
        private void constructOwnType(IrMethod method) {
            Map<Local, String> created = new IdentityHashMap<>();
            String parent = parents.get(method.owner);
            for (Stmt stmt : method.stmts) {
                Value value = stmt.st == Stmt.ST.ASSIGN || stmt.st == Stmt.ST.IDENTITY ? stmt.getOp2() : stmt.st == Stmt.ST.VOID_INVOKE ? stmt.getOp() : null;
                if (value == null) continue;
                if (value.vt == Value.VT.INVOKE_SPECIAL) {
                    InvokeExpr call = (InvokeExpr) value;
                    String type = "<init>".equals(call.getName()) ? typeCreated(call.getOps()[0], created) : null;
                    // A constructor may call another of its own class, or its parent's when that class is here too.
                    if (type != null && type.equals(THIS)) type = parents.containsKey(parent) && !method.owner.equals(call.getOwner()) ? parent : null;
                    if (type != null && !type.equals(call.getOwner())) {
                        call.method = new Method(type, call.getName(), call.getArgs(), call.getRet());
                    }
                } else if (stmt.st != Stmt.ST.VOID_INVOKE && stmt.getOp1().vt == Value.VT.LOCAL) {
                    // Each local is assigned once at this point.
                    String type = typeCreated(value, created);
                    if (type != null) created.put((Local) stmt.getOp1(), type);
                }
            }
        }

        private static String typeCreated(Value value, Map<Local, String> created) {
            return switch (value.vt) {
                case NEW -> ((NewExpr) value).type;
                case THIS_REF -> THIS;
                case LOCAL -> created.get(value);
                default -> null;
            };
        }

        private static void removeDeadCode(IrMethod method) {
            T_DEAD_CODE.transform(method);
            T_REMOVE_LOCAL.transform(method);
            T_REMOVE_CONST.transform(method);
        }

        @Override
        public void ir2j(IrMethod method, MethodVisitor visitor, ClzCtx context) {
            // The converter keeps each lock in the local after the last one it
            // knows, which is still in use when the last one holds a long or a double.
            Local last = null;
            for (Local local : method.locals) if (last == null || local.lsIndex > last.lsIndex) last = local;
            if (last != null && ("J".equals(last.valueType) || "D".equals(last.valueType))) {
                Local secondHalf = Exprs.nLocal(last.lsIndex + 1);
                secondHalf.lsIndex = last.lsIndex + 1;
                method.locals.add(secondHalf);
            }
            new IR2JConverter().optimizeSynchronized(true).clzCtx(context).ir(method).asm(visitor).convert();
        }
    }
}
