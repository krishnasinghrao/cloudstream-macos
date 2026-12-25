package com.lagradost.macos.dex;

import com.googlecode.dex2jar.ir.IrMethod;
import com.googlecode.dex2jar.ir.expr.Local;
import com.googlecode.dex2jar.ir.expr.Value;
import com.googlecode.dex2jar.ir.stmt.AssignStmt;
import com.googlecode.dex2jar.ir.stmt.BaseSwitchStmt;
import com.googlecode.dex2jar.ir.stmt.JumpStmt;
import com.googlecode.dex2jar.ir.stmt.LabelStmt;
import com.googlecode.dex2jar.ir.stmt.Stmt;
import com.googlecode.dex2jar.ir.stmt.StmtList;
import com.googlecode.dex2jar.ir.stmt.Stmts;
import com.googlecode.dex2jar.ir.ts.Cfg;
import com.googlecode.dex2jar.ir.ts.Transformer;
import java.util.ArrayList;
import java.util.BitSet;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;

/**
 * Replaces a method's phis with plain assignments, as dex2jar's
 * UnSSATransformer does and with the same result, but in memory that grows with
 * the method instead of with its statements times its locals ({@link Liveness}).
 *
 * dex2jar carries every local's value along each edge it follows, which tells it
 * two things. Which locals are live where: {@link Liveness} answers that. And
 * which operand of a phi a statement hands over: the one assigned last on the
 * path by which that statement was first reached. Those paths form a tree, so
 * {@link Step}, one node per statement, is enough to answer it.
 */
public final class CompactUnSsa implements Transformer {
    @Override
    public void transform(IrMethod method) {
        if (method.phiLabels == null || method.phiLabels.isEmpty()) return;
        separateNeighbouringPhis(method);
        int index = 0;
        for (Local local : method.locals) local.lsIndex = index++;
        Cfg.createCFG(method);

        PhiSources sources = new PhiSources(method);
        Liveness liveness = new Liveness(method, sources);
        Map<Local, BitSet> conflicts = phiConflicts(method, liveness);
        Map<AssignStmt, Local> phiLocals = new IdentityHashMap<>();
        fixPhis(method, conflicts, phiLocals);
        insertAssignments(method, sources, phiLocals);

        for (Stmt stmt : method.stmts) stmt.frame = null;
        for (LabelStmt label : method.phiLabels) label.phis = null;
        method.phiLabels = null;
    }

    /** Two labels in a row that both have phis need a statement between them, or the second one's
     * assignments land before the first one's (dex2jar issue 186). */
    private static void separateNeighbouringPhis(IrMethod method) {
        for (LabelStmt label : method.phiLabels) {
            Stmt next = label.getNext();
            if (next != null && next.st == Stmt.ST.LABEL && hasPhis((LabelStmt) next)) {
                method.stmts.insertAfter(label, Stmts.nNop());
            }
        }
    }

    private static boolean hasPhis(LabelStmt label) {
        return label.phis != null && !label.phis.isEmpty();
    }

    /** For each local a phi defines, the locals that hold another value while it is live. */
    private static Map<Local, BitSet> phiConflicts(IrMethod method, Liveness liveness) {
        int size = method.locals.size();
        Local[] byIndex = new Local[size];
        Map<Local, BitSet> conflicts = new IdentityHashMap<>();
        BitSet phiLocals = new BitSet(size);
        for (LabelStmt label : method.phiLabels) {
            for (AssignStmt phi : label.phis) {
                Local local = (Local) phi.getOp1();
                byIndex[local.lsIndex] = local;
                phiLocals.set(local.lsIndex);
                conflicts.put(local, new BitSet());
            }
        }
        BitSet live = new BitSet(size);
        liveness.walk((stmt, liveAfter) -> {
            Local assigned = Liveness.assigned(stmt);
            if (assigned == null) return;
            live.clear();
            liveness.addConflicts(stmt, liveAfter, live);
            live.and(phiLocals);
            for (int i = live.nextSetBit(0); i >= 0; i = live.nextSetBit(i + 1)) conflicts.get(byIndex[i]).set(assigned.lsIndex);
        });
        for (LabelStmt label : method.phiLabels) {
            if (!label.visited) continue;
            BitSet atLabel = liveness.atLabel(label);
            live.clear();
            live.or(atLabel);
            live.and(phiLocals);
            for (AssignStmt phi : label.phis) {
                int defined = ((Local) phi.getOp1()).lsIndex;
                conflicts.get((Local) phi.getOp1()).or(atLabel);
                for (int i = live.nextSetBit(0); i >= 0; i = live.nextSetBit(i + 1)) conflicts.get(byIndex[i]).set(defined);
            }
        }
        return conflicts;
    }

    /** A phi whose local is live together with one of its operands gets a local of its own, copied at the label. */
    private static void fixPhis(IrMethod method, Map<Local, BitSet> conflicts, Map<AssignStmt, Local> phiLocals) {
        for (LabelStmt label : method.phiLabels) {
            for (AssignStmt phi : label.phis) {
                Local local = (Local) phi.getOp1();
                BitSet conflicting = conflicts.get(local);
                boolean separate = false;
                for (Value operand : phi.getOp2().getOps()) separate |= conflicting.get(((Local) operand).lsIndex);
                if (!separate) continue;
                Local own = (Local) local.clone();
                phiLocals.put(phi, own);
                method.locals.add(own);
                Stmt copy = Stmts.nAssign(local, own);
                Stmt next = label.getNext();
                boolean handler = next != null && next.st == Stmt.ST.IDENTITY && next.getOp2().vt == Value.VT.EXCEPTION_REF;
                method.stmts.insertAfter(handler ? next : label, copy);
            }
        }
    }

    private static void insertAssignments(IrMethod method, PhiSources sources, Map<AssignStmt, Local> phiLocals) {
        List<AssignStmt> assignments = new ArrayList<>();
        for (LabelStmt label : method.phiLabels) {
            for (Stmt from : label.cfgFroms) {
                if (!from.visited) continue;
                Local[] operands = sources.operands(from, label);
                for (int i = 0; i < operands.length; i++) {
                    AssignStmt phi = label.phis.get(i);
                    Local target = phiLocals.getOrDefault(phi, (Local) phi.getOp1());
                    if (operands[i] != target) assignments.add(Stmts.nAssign(target, operands[i]));
                }
                insert(method.stmts, from, label, assignments);
                assignments.clear();
            }
        }
    }

    private static void insert(StmtList stmts, Stmt from, LabelStmt label, List<AssignStmt> assignments) {
        boolean before;
        if (from.exceptionHandlers != null && from.exceptionHandlers.contains(label)) before = true;
        else if (from.st.canBranch()) before = ((JumpStmt) from).getTarget() == label;
        else before = from.st.canSwitch();
        for (AssignStmt assignment : assignments) {
            if (before) stmts.insertBefore(from, assignment); else stmts.insertAfter(from, assignment);
        }
    }

    /** One statement on the path by which dex2jar's traversal first reached it. */
    private static final class Step {
        final int depth;
        /** The assignment doesn't count for a handler: the exception left before it. */
        final List<Step> afterAssignment = new ArrayList<>(1);
        List<Step> beforeAssignment;
        int enter, afterEnter, exit;

        Step(int depth) { this.depth = depth; }
    }

    /** Which operand each phi takes from each statement that leads to its label. */
    private static final class PhiSources implements Liveness.EdgeReads {
        private final Map<LabelStmt, Map<Stmt, Local[]>> operands = new IdentityHashMap<>();
        /** By {@link Local#lsIndex}: where the local gets its value. */
        private final Step[] definedAt;
        private final boolean[] definedByPhi;

        PhiSources(IrMethod method) {
            Step root = traverse(method);
            number(root);
            definedAt = new Step[method.locals.size()];
            definedByPhi = new boolean[definedAt.length];
            for (Stmt stmt : method.stmts) {
                if (!stmt.visited) continue;
                Local assigned = Liveness.assigned(stmt);
                if (assigned != null) define(assigned, stmt, false);
                if (stmt.st == Stmt.ST.LABEL && hasPhis((LabelStmt) stmt)) {
                    for (AssignStmt phi : ((LabelStmt) stmt).phis) define((Local) phi.getOp1(), stmt, true);
                }
            }
            for (LabelStmt label : method.phiLabels) {
                Map<Stmt, Local[]> byStmt = new IdentityHashMap<>();
                operands.put(label, byStmt);
                for (Stmt from : label.cfgFroms) {
                    if (!from.visited) continue;
                    boolean throwsTo = from.exceptionHandlers != null && from.exceptionHandlers.contains(label) && !leadsTo(from, label);
                    Local[] chosen = new Local[label.phis.size()];
                    for (int i = 0; i < chosen.length; i++) chosen[i] = choose(label.phis.get(i), (Step) from.frame, throwsTo);
                    byStmt.put(from, chosen);
                }
            }
        }

        Local[] operands(Stmt from, LabelStmt to) {
            return operands.get(to).get(from);
        }

        @Override
        public void addTo(BitSet live, Stmt from, LabelStmt to) {
            Map<Stmt, Local[]> byStmt = operands.get(to);
            if (byStmt == null) return;
            for (Local operand : byStmt.get(from)) live.set(operand.lsIndex);
        }

        /** Follows the method the way dex2jar's analysis does, noting how each statement was first reached. */
        private static Step traverse(IrMethod method) {
            Step[] root = new Step[1];
            Cfg.dfs(method.stmts, new Cfg.FrameVisitor<Step>() {
                /** True while the statement being visited has been executed, so its handlers are done. */
                private Step executed;

                @Override public Step initFirstFrame(Stmt first) { return root[0] = new Step(0); }

                @Override public Step exec(Step step, Stmt stmt) { return executed = step; }

                @Override public Step merge(Step from, Step to, Stmt source, Stmt target) {
                    if (to != null) return to;
                    Step step = new Step(from.depth + 1);
                    if (executed == from) {
                        from.afterAssignment.add(step);
                    } else {
                        if (from.beforeAssignment == null) from.beforeAssignment = new ArrayList<>(2);
                        from.beforeAssignment.add(step);
                    }
                    return step;
                }
            });
            return root[0];
        }

        /** Numbers the tree so that "is on the path to" becomes a range check. Iterative: paths are as long as the method. */
        private static void number(Step root) {
            int next = 0;
            List<Object[]> stack = new ArrayList<>();
            stack.add(new Object[] {root, 0});
            while (!stack.isEmpty()) {
                Object[] top = stack.get(stack.size() - 1);
                Step step = (Step) top[0];
                int child = (Integer) top[1];
                int before = step.beforeAssignment == null ? 0 : step.beforeAssignment.size();
                if (child == 0) step.enter = next++;
                if (child == before) step.afterEnter = next++;
                if (child == before + step.afterAssignment.size()) {
                    step.exit = next++;
                    stack.remove(stack.size() - 1);
                } else {
                    top[1] = child + 1;
                    stack.add(new Object[] {child < before ? step.beforeAssignment.get(child) : step.afterAssignment.get(child - before), 0});
                }
            }
        }

        private void define(Local local, Stmt stmt, boolean byPhi) {
            if (definedAt[local.lsIndex] != null) throw new IllegalStateException("A local is assigned twice before its phis are resolved");
            definedAt[local.lsIndex] = (Step) stmt.frame;
            definedByPhi[local.lsIndex] = byPhi;
        }

        /** The phi's own local or operand that got its value last on the way to {@code from}. */
        private Local choose(AssignStmt phi, Step from, boolean throwsTo) {
            Local own = (Local) phi.getOp1();
            Local best = reaches(own, from, throwsTo) ? own : null;
            for (Value value : phi.getOp2().getOps()) {
                Local operand = (Local) value;
                if (reaches(operand, from, throwsTo)
                        && (best == null || definedAt[operand.lsIndex].depth > definedAt[best.lsIndex].depth)) best = operand;
            }
            if (best == null) throw new IllegalStateException("A phi has no value on one of its paths");
            return best;
        }

        private boolean reaches(Local local, Step from, boolean throwsTo) {
            Step definition = definedAt[local.lsIndex];
            if (definition == null) return false;
            // A point after the definition: past the statement itself for an assignment, from the label on for a phi.
            int start = definedByPhi[local.lsIndex] ? definition.enter : definition.afterEnter;
            int point = throwsTo ? from.enter : from.afterEnter;
            return start <= point && point < definition.exit;
        }

        /** Whether {@code from} also gets to {@code label} without an exception. */
        private static boolean leadsTo(Stmt from, LabelStmt label) {
            if (from.st.canContinue() && from.getNext() == label) return true;
            if (from.st.canBranch() && ((JumpStmt) from).getTarget() == label) return true;
            if (!from.st.canSwitch()) return false;
            BaseSwitchStmt choice = (BaseSwitchStmt) from;
            if (choice.defaultTarget == label) return true;
            for (LabelStmt target : choice.targets) if (target == label) return true;
            return false;
        }
    }
}
