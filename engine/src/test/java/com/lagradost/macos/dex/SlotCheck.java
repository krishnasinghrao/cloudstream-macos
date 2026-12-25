package com.lagradost.macos.dex;

import com.googlecode.dex2jar.ir.IrMethod;
import com.googlecode.dex2jar.ir.expr.Local;
import com.googlecode.dex2jar.ir.expr.Value;
import com.googlecode.dex2jar.ir.stmt.AssignStmt;
import com.googlecode.dex2jar.ir.stmt.LabelStmt;
import com.googlecode.dex2jar.ir.stmt.Stmt;
import com.googlecode.dex2jar.ir.ts.Cfg;
import com.googlecode.dex2jar.ir.ts.Transformer;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.BitSet;
import java.util.Deque;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Proves for one method that its slots change nothing: follows every path,
 * noting which locals' current values each slot holds, and requires that each
 * local that is read still finds its value in its slot. The JVM's verifier
 * can't tell: a slot overwritten with another value of the same type passes it.
 */
public final class SlotCheck implements Transformer {
    private final Transformer registers;
    public int methods;
    public final List<String> wrong = new ArrayList<>();

    public SlotCheck(Transformer registers) { this.registers = registers; }

    private static final class Step {
        final int stmt;
        final int[] reads;
        /** Assigned local and, for a copy, its source; -1 when none. */
        final int target, source;
        final List<Integer> next = new ArrayList<>(2), handlers = new ArrayList<>(1);

        Step(int stmt, int[] reads, int target, int source) { this.stmt = stmt; this.reads = reads; this.target = target; this.source = source; }
    }

    @Override
    public void transform(IrMethod method) {
        // Recorded before: assigning slots removes copies that no longer do anything.
        Cfg.createCFG(method);
        Cfg.dfsVisit(method, null);
        List<Local> locals = new ArrayList<>(method.locals);
        Map<Local, Integer> number = new IdentityHashMap<>();
        for (Local local : locals) number.put(local, number.size());
        Map<Stmt, Integer> position = new IdentityHashMap<>();
        for (Stmt stmt : method.stmts) position.put(stmt, position.size());
        Step[] steps = new Step[position.size()];
        for (Stmt stmt : method.stmts) steps[position.get(stmt)] = step(stmt, position, number);

        registers.transform(method);

        methods++;
        int[] slot = new int[locals.size()];
        int slots = 0;
        for (int i = 0; i < slot.length; i++) { slot[i] = locals.get(i).lsIndex; slots = Math.max(slots, slot[i] + 1); }
        String problem = check(steps, slot, slots);
        if (problem != null) wrong.add(method.owner + "." + method.name + ": " + problem);
    }

    private static Step step(Stmt stmt, Map<Stmt, Integer> position, Map<Local, Integer> number) {
        List<Integer> reads = new ArrayList<>();
        int[] target = {-1};
        Cfg.travel(stmt, new Cfg.TravelCallBack() {
            @Override public Value onAssign(Local local, AssignStmt assign) { target[0] = number.get(local); return local; }
            @Override public Value onUse(Local local) { reads.add(number.get(local)); return local; }
        }, false);
        boolean copy = target[0] >= 0 && stmt.getOp2().vt == Value.VT.LOCAL;
        Step step = new Step(position.get(stmt), reads.stream().mapToInt(i -> i).toArray(), target[0], copy ? reads.get(0) : -1);
        if (stmt.exceptionHandlers != null) for (LabelStmt handler : stmt.exceptionHandlers) step.handlers.add(position.get(handler));
        Set<LabelStmt> none = stmt.exceptionHandlers;
        stmt.exceptionHandlers = null;
        Set<Stmt> next = new HashSet<>();
        Cfg.collectTos(stmt, next);
        stmt.exceptionHandlers = none;
        for (Stmt to : next) if (to != null) step.next.add(position.get(to));
        return step;
    }

    /** {@code held[i]}: local i's current value is in its own slot. Values that locals share are tracked as groups per slot. */
    private static String check(Step[] steps, int[] slot, int slots) {
        BitSet[] before = new BitSet[steps.length];
        Deque<Integer> work = new ArrayDeque<>();
        int size = slot.length;
        // Bit i: slot[i] holds the current value of local i. Unassigned locals start as held: nothing reads them first.
        before[0] = new BitSet(size);
        before[0].set(0, size);
        BitSet[] sharing = new BitSet[slots];
        for (int i = 0; i < slots; i++) sharing[i] = new BitSet();
        for (int i = 0; i < size; i++) sharing[slot[i]].set(i);
        work.add(0);
        while (!work.isEmpty()) {
            Step step = steps[work.poll()];
            BitSet state = (BitSet) before[step.stmt].clone();
            for (int read : step.reads) if (!state.get(read)) return "statement " + step.stmt + " reads a local whose slot was overwritten";
            for (int handler : step.handlers) flow(before, handler, state, work);
            if (step.target >= 0) {
                boolean stays = step.source >= 0 && slot[step.source] == slot[step.target];
                // A copy within a slot leaves what the slot holds; anything else replaces it for every local there.
                if (!stays) state.andNot(sharing[slot[step.target]]);
                state.set(step.target);
            }
            for (int next : step.next) flow(before, next, state, work);
        }
        return null;
    }

    private static void flow(BitSet[] before, int to, BitSet state, Deque<Integer> work) {
        if (before[to] == null) {
            before[to] = (BitSet) state.clone();
            work.add(to);
            return;
        }
        int known = before[to].cardinality();
        before[to].and(state);
        if (before[to].cardinality() != known) work.add(to);
    }
}
