package me.xdrop.diffutils;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import me.xdrop.diffutils.structs.EditOp;
import me.xdrop.diffutils.structs.EditType;
import me.xdrop.diffutils.structs.MatchingBlock;
import me.xdrop.diffutils.structs.OpCode;

/** Edit distance between two texts, and the steps that turn one into the other. */
public class DiffUtils {
    /**
     * The fewest steps from {@code s1} to {@code s2}. Often several ways are
     * equally short, and partial scores depend on which one is taken. This is
     * the one the old library reports: equal starts and ends stay as they are,
     * and in between, read from the back, keeping a character goes before
     * replacing one, that before inserting and that before deleting.
     */
    public static EditOp[] getEditOps(String s1, String s2) {
        Middle middle = new Middle(s1, s2);
        int[][] cost = middle.costs();
        int i = middle.length1;
        int j = middle.length2;
        EditOp[] steps = new EditOp[cost[i][j]];
        for (int next = steps.length - 1; next >= 0; ) {
            boolean diagonal = i > 0 && j > 0;
            if (diagonal && middle.same(i, j) && cost[i][j] == cost[i - 1][j - 1]) {
                i--;
                j--;
                continue;
            }
            EditOp step = new EditOp();
            if (diagonal && cost[i][j] == cost[i - 1][j - 1] + 1) {
                step.type = EditType.REPLACE;
                i--;
                j--;
            } else if (j > 0 && cost[i][j] == cost[i][j - 1] + 1) {
                step.type = EditType.INSERT;
                j--;
            } else {
                step.type = EditType.DELETE;
                i--;
            }
            step.spos = middle.start + i;
            step.dpos = middle.start + j;
            steps[next--] = step;
        }
        return steps;
    }

    /** The stretches both texts share along {@link #getEditOps}, and an empty one at the end. */
    public static MatchingBlock[] getMatchingBlocks(String s1, String s2) {
        List<MatchingBlock> blocks = new ArrayList<>();
        int s = 0;
        int d = 0;
        for (EditOp step : getEditOps(s1, s2)) {
            if (step.spos > s) blocks.add(block(s, d, step.spos - s));
            s = step.type == EditType.INSERT ? step.spos : step.spos + 1;
            d = step.type == EditType.DELETE ? step.dpos : step.dpos + 1;
        }
        if (s < s1.length()) blocks.add(block(s, d, s1.length() - s));
        blocks.add(block(s1.length(), s2.length(), 0));
        return blocks.toArray(new MatchingBlock[0]);
    }

    /** The stretches marked {@link EditType#KEEP}, joined where they touch, and an empty one at the end. */
    public static MatchingBlock[] getMatchingBlocks(int len1, int len2, OpCode[] ops) {
        List<MatchingBlock> blocks = new ArrayList<>();
        OpCode first = null;
        for (OpCode op : ops) {
            if (op.type == EditType.KEEP) {
                if (first == null) first = op;
            } else if (first != null) {
                blocks.add(block(first.sbeg, first.dbeg, op.sbeg - first.sbeg));
                first = null;
            }
        }
        if (first != null) blocks.add(block(first.sbeg, first.dbeg, len1 - first.sbeg));
        blocks.add(block(len1, len2, 0));
        return blocks.toArray(new MatchingBlock[0]);
    }

    /**
     * How many characters to insert, delete or replace. A replacement counts
     * once when {@code xcost} is 0, and otherwise as a deletion and an insertion.
     */
    public static int levEditDistance(String s1, String s2, int xcost) {
        return new Middle(s1, s2).distance(xcost == 0 ? 1 : 2);
    }

    /** The share of characters that both texts have in the same order, from 0 to 1. Not a number for two empty texts. */
    public static double getRatio(String s1, String s2) {
        int total = s1.length() + s2.length();
        return (double) (total - levEditDistance(s1, s2, 1)) / total;
    }

    private static MatchingBlock block(int spos, int dpos, int length) {
        MatchingBlock block = new MatchingBlock();
        block.spos = spos;
        block.dpos = dpos;
        block.length = length;
        return block;
    }

    /** What is left of two texts without the start and the end they share. */
    private static final class Middle {
        private final String s1;
        private final String s2;
        final int start;
        final int length1;
        final int length2;

        Middle(String s1, String s2) {
            this.s1 = s1;
            this.s2 = s2;
            int shorter = Math.min(s1.length(), s2.length());
            int head = 0;
            while (head < shorter && s1.charAt(head) == s2.charAt(head)) head++;
            int tail = 0;
            while (tail < shorter - head && s1.charAt(s1.length() - 1 - tail) == s2.charAt(s2.length() - 1 - tail)) tail++;
            start = head;
            length1 = s1.length() - head - tail;
            length2 = s2.length() - head - tail;
        }

        /** Whether the {@code i}th and {@code j}th characters, counted from 1, are the same. */
        boolean same(int i, int j) {
            return s1.charAt(start + i - 1) == s2.charAt(start + j - 1);
        }

        /** The distance between every pair of beginnings. */
        int[][] costs() {
            int[][] cost = new int[length1 + 1][];
            cost[0] = firstRow();
            for (int i = 1; i <= length1; i++) cost[i] = nextRow(cost[i - 1], new int[length2 + 1], i, 1);
            return cost;
        }

        int distance(int replacement) {
            if (length1 == 0 || length2 == 0) return length1 + length2;
            int[] row = firstRow();
            int[] spare = new int[length2 + 1];
            for (int i = 1; i <= length1; i++) {
                int[] next = nextRow(row, spare, i, replacement);
                spare = row;
                row = next;
            }
            return row[length2];
        }

        private int[] firstRow() {
            int[] row = new int[length2 + 1];
            Arrays.setAll(row, j -> j);
            return row;
        }

        private int[] nextRow(int[] above, int[] row, int i, int replacement) {
            char c = s1.charAt(start + i - 1);
            row[0] = i;
            for (int j = 1; j <= length2; j++) {
                int diagonal = above[j - 1] + (c == s2.charAt(start + j - 1) ? 0 : replacement);
                row[j] = Math.min(diagonal, Math.min(above[j], row[j - 1]) + 1);
            }
            return row;
        }
    }
}
