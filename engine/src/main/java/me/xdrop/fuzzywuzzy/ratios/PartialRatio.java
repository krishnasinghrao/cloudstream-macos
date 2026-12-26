package me.xdrop.fuzzywuzzy.ratios;

import me.xdrop.diffutils.DiffUtils;
import me.xdrop.diffutils.structs.MatchingBlock;
import me.xdrop.fuzzywuzzy.Ratio;
import me.xdrop.fuzzywuzzy.ToStringFunction;

/** Compares the shorter text with the parts of the longer one where the two line up. */
public class PartialRatio implements Ratio {
    /** Nothing better is worth looking for. */
    private static final double PERFECT = .995;

    @Override
    public int apply(String s1, String s2) {
        String shorter = s1.length() <= s2.length() ? s1 : s2;
        String longer = s1.length() <= s2.length() ? s2 : s1;

        double best = 0;
        for (MatchingBlock block : DiffUtils.getMatchingBlocks(shorter, longer)) {
            int start = Math.max(0, block.dpos - block.spos);
            int end = Math.min(longer.length(), start + shorter.length());
            double ratio = DiffUtils.getRatio(shorter, longer.substring(start, end));
            if (ratio > PERFECT) return 100;
            best = Math.max(best, ratio);
        }
        return (int) Math.round(100 * best);
    }

    @Override
    public int apply(String s1, String s2, ToStringFunction<String> sp) {
        return apply(sp.apply(s1), sp.apply(s2));
    }
}
