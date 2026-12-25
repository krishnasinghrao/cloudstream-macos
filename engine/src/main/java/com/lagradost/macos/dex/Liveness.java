package com.lagradost.macos.dex;

import com.googlecode.dex2jar.ir.IrMethod;
import com.googlecode.dex2jar.ir.expr.Local;
import com.googlecode.dex2jar.ir.expr.Value;
import com.googlecode.dex2jar.ir.stmt.AssignStmt;
import com.googlecode.dex2jar.ir.stmt.BaseSwitchStmt;
import com.googlecode.dex2jar.ir.stmt.JumpStmt;
import com.googlecode.dex2jar.ir.stmt.LabelStmt;
import com.googlecode.dex2jar.ir.stmt.Stmt;
import com.googlecode.dex2jar.ir.ts.Cfg;
import java.util.ArrayList;
import java.util.BitSet;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;

/**
 * Which locals of a method are still needed at each point, as bit sets.
 *
 * dex2jar answers the same question with one object per local and statement,
 * linked along every control-flow edge (its LiveA and SimpleLiveAnalyze). In a
 * large method where most statements also lead to exception handlers that is
 * hundreds of megabytes. This keeps one bit per local, and only at labels: every
 * jump and handler leads to a label, and the points between two labels follow
 * from walking backwards from the lower one.
 *
 * Locals are numbered by {@link Local#lsIndex}, and the method's control-flow
 * graph ({@link Cfg#createCFG}) and {@link Stmt#visited} must be up to date:
 * statements that are never reached are ignored.
 */
final class Liveness {
    /** The locals that a label's phis read on the way from one statement to it. */
    interface EdgeReads {
        void addTo(BitSet live, Stmt from, LabelStmt to);
    }

    /** Called for each reached statement, last to first, with the locals live right after it (not counting its handlers). */
    interface Visitor {
        void visit(Stmt stmt, BitSet liveAfter);
    }

    private final int size;
    private final EdgeReads edgeReads;
    /** The last statement of each run of statements that starts at a label (or at the method's start). */
    private final List<Stmt> runEnds = new ArrayList<>();
    /** Live at the label, the values its own phis define included. */
    private final Map<LabelStmt, BitSet> atLabel = new IdentityHashMap<>();
    /** Live at the label without its phis: what every statement leading there must keep. */
    private final Map<LabelStmt, BitSet> intoLabel = new IdentityHashMap<>();

    Liveness(IrMethod method, EdgeReads edgeReads) {
        this.size = method.locals.size();
        this.edgeReads = edgeReads;
        for (Stmt stmt = method.stmts.getFirst(); stmt != null; stmt = stmt.getNext()) {
            if (stmt.st == Stmt.ST.LABEL) {
                atLabel.put((LabelStmt) stmt, new BitSet(size));
                intoLabel.put((LabelStmt) stmt, new BitSet(size));
            }
            if (stmt.getNext() == null || stmt.getNext().st == Stmt.ST.LABEL) runEnds.add(stmt);
        }
        solve();
    }

    /** What is live at {@code label}, its own phis included. Not a copy. */
    BitSet atLabel(LabelStmt label) {
        return atLabel.get(label);
    }

    /**
     * What a value assigned by {@code stmt} must not share a place with: everything
     * still needed at the statements that can follow it, handlers included.
     * {@code liveAfter} is what {@link Visitor} was given for {@code stmt}.
     */
    void addConflicts(Stmt stmt, BitSet liveAfter, BitSet out) {
        Stmt next = stmt.getNext();
        if (next != null) out.or(next.st == Stmt.ST.LABEL ? intoLabel.get(next) : liveAfter);
        if (stmt.exceptionHandlers != null) {
            for (LabelStmt handler : stmt.exceptionHandlers) out.or(intoLabel.get(handler));
        }
        out.clear(assigned(stmt).lsIndex);
    }

    private void solve() {
        BitSet live = new BitSet(size);
        boolean changed = true;
        // Backwards over the runs until nothing changes: a loop needs another round.
        while (changed) {
            changed = false;
            for (int i = runEnds.size() - 1; i >= 0; i--) {
                changed |= walkRun(runEnds.get(i), live, null);
            }
        }
    }

    /** Visits every reached statement, last to first within a run. */
    void walk(Visitor visitor) {
        BitSet live = new BitSet(size);
        for (int i = runEnds.size() - 1; i >= 0; i--) walkRun(runEnds.get(i), live, visitor);
    }

    /** Walks one run backwards; returns whether its label gained a live local. */
    private boolean walkRun(Stmt end, BitSet live, Visitor visitor) {
        // Inside a run, the entry of the lower statement is the exit of the upper one.
        live.clear();
        for (Stmt stmt = end; stmt != null; stmt = stmt.getPre()) {
            if (stmt.visited) {
                if (stmt == end && stmt.st.canContinue() && stmt.getNext() != null) enter(stmt, (LabelStmt) stmt.getNext(), live);
                if (stmt.st.canBranch()) enter(stmt, ((JumpStmt) stmt).getTarget(), live);
                if (stmt.st.canSwitch()) {
                    BaseSwitchStmt choice = (BaseSwitchStmt) stmt;
                    enter(stmt, choice.defaultTarget, live);
                    for (LabelStmt target : choice.targets) enter(stmt, target, live);
                }
                if (visitor != null) visitor.visit(stmt, live);
                if (stmt.st == Stmt.ST.LABEL) return enterLabel((LabelStmt) stmt, live);
                before(stmt, live);
            } else if (stmt.st == Stmt.ST.LABEL) {
                return false;
            }
        }
        return false;
    }

    private void enter(Stmt from, LabelStmt to, BitSet out) {
        out.or(intoLabel.get(to));
        if (edgeReads != null) edgeReads.addTo(out, from, to);
    }

    /** Turns "live after {@code stmt}" into "live before it". */
    private void before(Stmt stmt, BitSet live) {
        Local assigned = assigned(stmt);
        if (assigned != null) live.clear(assigned.lsIndex);
        reads(stmt, local -> live.set(local.lsIndex));
        // An exception leaves before the assignment happens.
        if (stmt.exceptionHandlers != null) {
            for (LabelStmt handler : stmt.exceptionHandlers) enter(stmt, handler, live);
        }
    }

    private boolean enterLabel(LabelStmt label, BitSet live) {
        BitSet known = atLabel.get(label);
        int before = known.cardinality();
        known.or(live);
        if (known.cardinality() == before) return false;
        BitSet into = intoLabel.get(label);
        into.or(live);
        if (label.phis != null) {
            for (AssignStmt phi : label.phis) into.clear(((Local) phi.getOp1()).lsIndex);
        }
        return true;
    }

    /** The local that {@code stmt} assigns, or null. */
    static Local assigned(Stmt stmt) {
        if ((stmt.st == Stmt.ST.ASSIGN || stmt.st == Stmt.ST.IDENTITY) && stmt.getOp1().vt == Value.VT.LOCAL) {
            return (Local) stmt.getOp1();
        }
        return null;
    }

    private static void reads(Stmt stmt, Consumer<Local> read) {
        Cfg.travel(stmt, new Cfg.TravelCallBack() {
            @Override public Value onAssign(Local local, AssignStmt assign) { return local; }
            @Override public Value onUse(Local local) { read.accept(local); return local; }
        }, false);
    }
}
