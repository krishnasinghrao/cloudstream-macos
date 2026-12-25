package com.lagradost.macos.dex;

import com.googlecode.dex2jar.ir.IrMethod;
import com.googlecode.dex2jar.ir.expr.Local;
import com.googlecode.dex2jar.ir.expr.RefExpr;
import com.googlecode.dex2jar.ir.expr.Value;
import com.googlecode.dex2jar.ir.stmt.Stmt;
import com.googlecode.dex2jar.ir.ts.Cfg;
import com.googlecode.dex2jar.ir.ts.Transformer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.BitSet;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Gives every local a JVM variable slot, sharing slots between locals of the
 * same type that are never live together. The same choices as dex2jar's
 * Ir2JRegAssignTransformer, with {@link Liveness} and bit sets in place of an
 * object per local and statement and a set entry per conflicting pair.
 *
 * In a large method it also joins locals that are only copies of each other
 * ({@link #join}). dex2jar leaves those copies in: every phi of an exception
 * handler becomes a copy before each statement that can throw. In the largest
 * extension methods they were 70% of the code, and the JVM refuses a method over
 * 64 KB of it.
 */
public final class CompactRegisters implements Transformer {
    /** Methods with fewer statements are far from the JVM's limit and come out exactly as dex2jar makes them. */
    static final int LARGE_METHOD_STATEMENTS = 4_000;

    private final int largeMethodStatements;

    public CompactRegisters() { this(LARGE_METHOD_STATEMENTS); }

    /** For tests: joins copies in methods of at least {@code largeMethodStatements} statements. */
    CompactRegisters(int largeMethodStatements) { this.largeMethodStatements = largeMethodStatements; }

    private static final class Slot {
        final char type;
        final Set<Slot> prefers = new HashSet<>(3);
        /** By local index; only locals of the same type matter. */
        final BitSet conflicts = new BitSet();
        int conflictCount;
        int number = -1;

        Slot(char type) { this.type = type; }

        boolean wide() { return type == 'J' || type == 'D'; }
    }

    @Override
    public void transform(IrMethod method) {
        if (method.locals.isEmpty()) return;
        int index = 0;
        for (Local local : method.locals) local.lsIndex = index++;
        Cfg.createCFG(method);
        Cfg.dfsVisit(method, null);

        Slot[] slots = new Slot[index];
        Map<Character, BitSet> ofType = new HashMap<>();
        for (Local local : method.locals) {
            char type = local.valueType.charAt(0);
            if (type == '[') type = 'L';
            slots[local.lsIndex] = new Slot(type);
            ofType.computeIfAbsent(type, key -> new BitSet()).set(local.lsIndex);
        }

        Slot[] arguments = arguments(method, slots);
        boolean large = method.stmts.getSize() >= largeMethodStatements;
        findConflicts(method, slots, ofType, large);
        placeArguments(method, arguments);
        if (!method.isStatic && arguments[0] != null) keepThisApart(arguments[0], slots, ofType.get(arguments[0].type));
        if (large) join(method, slots, ofType);
        for (Slot slot : slots) slot.conflictCount = slot.conflicts.cardinality();

        // One type after another: a slot never holds two types.
        BitSet otherTypes = new BitSet();
        for (Map.Entry<Character, BitSet> group : ofType.entrySet()) {
            otherTypes.or(place(group.getKey(), group.getValue(), slots, arguments, otherTypes));
        }

        for (Local local : method.locals) local.lsIndex = slots[local.lsIndex].number;
        if (large) removeEmptyCopies(method);
        for (Stmt stmt : method.stmts) stmt.frame = null;
    }

    /** The slots of `this` and the parameters, and which locals are copied to each other (sharing a slot saves the copy). */
    private static Slot[] arguments(IrMethod method, Slot[] slots) {
        int first = method.isStatic ? 0 : 1;
        Slot[] arguments = new Slot[method.args.length + first];
        for (Stmt stmt : method.stmts) {
            Local assigned = Liveness.assigned(stmt);
            if (assigned == null) continue;
            Slot slot = slots[assigned.lsIndex];
            Value value = stmt.getOp2();
            if (value.vt == Value.VT.LOCAL) {
                Slot source = slots[((Local) value).lsIndex];
                if (source != slot && source.type == slot.type) {
                    slot.prefers.add(source);
                    source.prefers.add(slot);
                }
            } else if (value.vt == Value.VT.THIS_REF) {
                arguments[0] = slot;
            } else if (value.vt == Value.VT.PARAMETER_REF) {
                arguments[((RefExpr) value).parameterIndex + first] = slot;
            }
        }
        return arguments;
    }

    private static void findConflicts(IrMethod method, Slot[] slots, Map<Character, BitSet> ofType, boolean copiesShare) {
        Liveness liveness = new Liveness(method, null);
        BitSet live = new BitSet(slots.length);
        liveness.walk((stmt, liveAfter) -> {
            Local assigned = Liveness.assigned(stmt);
            if (assigned == null) return;
            Slot slot = slots[assigned.lsIndex];
            live.clear();
            liveness.addConflicts(stmt, liveAfter, live);
            // Right after a copy both locals hold the same value. If either changes while the
            // other is still needed, that assignment makes them conflict.
            if (copiesShare && isCopy(stmt)) live.clear(((Local) stmt.getOp2()).lsIndex);
            live.and(ofType.get(slot.type));
            slot.conflicts.or(live);
        });
        // Each pair was found from one side only.
        for (int i = 0; i < slots.length; i++) {
            BitSet conflicts = slots[i].conflicts;
            for (int j = conflicts.nextSetBit(0); j >= 0; j = conflicts.nextSetBit(j + 1)) slots[j].conflicts.set(i);
        }
    }

    private static boolean isCopy(Stmt stmt) {
        return stmt.st == Stmt.ST.ASSIGN && stmt.getOp1().vt == Value.VT.LOCAL && stmt.getOp2().vt == Value.VT.LOCAL;
    }

    /**
     * Puts locals that are copied to each other in one slot wherever they don't
     * conflict, the most frequent copies first. Joined locals become one entry of
     * {@code slots} and leave {@code ofType}.
     */
    private static void join(IrMethod method, Slot[] slots, Map<Character, BitSet> ofType) {
        Map<Long, int[]> copies = new LinkedHashMap<>();
        for (Stmt stmt : method.stmts) {
            if (!isCopy(stmt)) continue;
            int target = ((Local) stmt.getOp1()).lsIndex;
            int source = ((Local) stmt.getOp2()).lsIndex;
            if (target == source || slots[target].type != slots[source].type) continue;
            long pair = (long) Math.min(target, source) << 32 | Math.max(target, source);
            copies.computeIfAbsent(pair, key -> new int[] {target, source, 0})[2]++;
        }
        List<int[]> frequent = new ArrayList<>(copies.values());
        frequent.sort((a, b) -> b[2] - a[2]);
        int[] joinedInto = new int[slots.length];
        for (int i = 0; i < joinedInto.length; i++) joinedInto[i] = i;
        for (int[] copy : frequent) {
            int kept = find(joinedInto, copy[0]);
            int gone = find(joinedInto, copy[1]);
            if (kept == gone || slots[kept].conflicts.get(gone)) continue;
            // An argument's slot is given; two arguments can't be in one.
            if (slots[gone].number >= 0) {
                if (slots[kept].number >= 0) continue;
                int other = kept;
                kept = gone;
                gone = other;
            }
            BitSet conflicts = slots[gone].conflicts;
            slots[kept].conflicts.or(conflicts);
            for (int i = conflicts.nextSetBit(0); i >= 0; i = conflicts.nextSetBit(i + 1)) {
                slots[i].conflicts.clear(gone);
                slots[i].conflicts.set(kept);
            }
            joinedInto[gone] = kept;
            ofType.get(slots[gone].type).clear(gone);
            conflicts.clear();
        }
        for (Slot slot : slots) slot.prefers.clear();
        Slot[] before = slots.clone();
        for (int i = 0; i < slots.length; i++) slots[i] = before[find(joinedInto, i)];
    }

    private static int find(int[] joinedInto, int index) {
        while (joinedInto[index] != index) {
            joinedInto[index] = joinedInto[joinedInto[index]];
            index = joinedInto[index];
        }
        return index;
    }

    private static void removeEmptyCopies(IrMethod method) {
        for (Iterator<Stmt> it = method.stmts.iterator(); it.hasNext(); ) {
            Stmt stmt = it.next();
            if (isCopy(stmt) && ((Local) stmt.getOp1()).lsIndex == ((Local) stmt.getOp2()).lsIndex) it.remove();
        }
    }

    /** `this` keeps its slot to itself, also where it is no longer needed. */
    private static void keepThisApart(Slot self, Slot[] slots, BitSet sameType) {
        int own = Arrays.asList(slots).indexOf(self);
        for (int i = sameType.nextSetBit(0); i >= 0; i = sameType.nextSetBit(i + 1)) {
            if (i == own) continue;
            self.conflicts.set(i);
            slots[i].conflicts.set(own);
        }
    }

    private static void placeArguments(IrMethod method, Slot[] arguments) {
        int argument = 0;
        int number = 0;
        if (!method.isStatic) {
            if (arguments[argument] != null) arguments[argument].number = number;
            argument++;
            number++;
        }
        for (String type : method.args) {
            Slot slot = arguments[argument++];
            if (slot != null) slot.number = number;
            number += type.equals("J") || type.equals("D") ? 2 : 1;
        }
    }

    /** Places every local of one type; returns the slots they take. */
    private static BitSet place(char type, BitSet members, Slot[] slots, Slot[] arguments, BitSet otherTypes) {
        List<Slot> group = new ArrayList<>(members.cardinality());
        for (int i = members.nextSetBit(0); i >= 0; i = members.nextSetBit(i + 1)) group.add(slots[i]);
        // The most constrained first; equal ones stay in order, so the result doesn't vary.
        group.sort((a, b) -> a.prefers.size() != b.prefers.size()
                ? b.prefers.size() - a.prefers.size() : b.conflictCount - a.conflictCount);
        BitSet used = new BitSet();
        BitSet taken = new BitSet();
        for (Slot slot : group) {
            if (slot.number < 0) {
                taken.clear();
                taken.or(otherTypes);
                for (int i = slot.conflicts.nextSetBit(0); i >= 0; i = slot.conflicts.nextSetBit(i + 1)) occupy(taken, slots[i]);
                for (Slot argument : arguments) if (argument != null && argument.type != type) occupy(taken, argument);
                slot.number = preferred(slot, taken);
                if (slot.number < 0) slot.number = firstFree(taken, slot.wide());
            }
            occupy(used, slot);
        }
        return used;
    }

    private static void occupy(BitSet taken, Slot slot) {
        if (slot.number < 0) return;
        taken.set(slot.number);
        if (slot.wide()) taken.set(slot.number + 1);
    }

    private static int preferred(Slot slot, BitSet taken) {
        int best = -1;
        for (Slot other : slot.prefers) {
            int number = other.number;
            if (number < 0 || taken.get(number) || slot.wide() && taken.get(number + 1)) continue;
            if (best < 0 || number < best) best = number;
        }
        return best;
    }

    private static int firstFree(BitSet taken, boolean wide) {
        int number = taken.nextClearBit(0);
        while (wide && taken.get(number + 1)) number = taken.nextClearBit(number + 1);
        return number;
    }
}
