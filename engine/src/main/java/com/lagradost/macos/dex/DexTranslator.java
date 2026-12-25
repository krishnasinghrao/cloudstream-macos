package com.lagradost.macos.dex;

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
import com.googlecode.dex2jar.ir.ts.Transformer;
import com.googlecode.dex2jar.tools.Constants;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipOutputStream;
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

    private DexTranslator() {}

    public static Result translate(BaseDexFileReader reader, Stubs stubs) throws IOException {
        // How classes nest is needed for each of them; their code is read one class at a time.
        DexFileNode outline = new DexFileNode();
        reader.accept(outline, READER_CONFIG | DexFileReader.SKIP_CODE);
        Map<String, byte[]> classes = new TreeMap<>();
        Translator translator = new Translator(stubs, new CompactUnSsa(), new CompactRegisters());
        translator.convertEach(reader, outline, name -> {
            ClassWriter writer = new ClassWriter(ClassWriter.COMPUTE_MAXS);
            LambadaNameSafeClassAdapter names = new LambadaNameSafeClassAdapter(writer, false);
            return new ClassVisitor(Constants.ASM_VERSION, names) {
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

    /** dex2jar's passes, in the order its {@code Dex2jar} runs them. */
    static final class Translator extends Dex2Asm {
        final List<Method> failed = new ArrayList<>();
        private final Stubs stubs;
        private final Transformer unSsa;
        private final Transformer registers;

        Translator(Stubs stubs, Transformer unSsa, Transformer registers) {
            this.stubs = stubs;
            this.unSsa = unSsa;
            this.registers = registers;
        }

        void convertEach(BaseDexFileReader reader, DexFileNode outline, ClassVisitorFactory classes) {
            Map<String, Clz> nesting = collectClzInfo(outline);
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
                translated = size.getMaxSize() <= MAX_CODE_BYTES;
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

        private static MethodNode empty(DexMethodNode method) {
            return new MethodNode(Constants.ASM_VERSION, method.access, method.method.getName(), method.method.getDesc(), null, null);
        }

        @Override
        public void optimize(IrMethod method) {
            T_CLEAN_LABEL.transform(method);
            removeDeadCode(method);
            T_ZERO.transform(method);
            if (T_NPE.transformReportChanged(method)) removeDeadCode(method);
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

        private static void removeDeadCode(IrMethod method) {
            T_DEAD_CODE.transform(method);
            T_REMOVE_LOCAL.transform(method);
            T_REMOVE_CONST.transform(method);
        }

        @Override
        public void ir2j(IrMethod method, MethodVisitor visitor, ClzCtx context) {
            new IR2JConverter().optimizeSynchronized(true).clzCtx(context).ir(method).asm(visitor).convert();
        }
    }
}
