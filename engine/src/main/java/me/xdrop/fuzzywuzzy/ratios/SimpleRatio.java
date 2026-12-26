package me.xdrop.fuzzywuzzy.ratios;

import me.xdrop.diffutils.DiffUtils;
import me.xdrop.fuzzywuzzy.Ratio;
import me.xdrop.fuzzywuzzy.ToStringFunction;

/** Compares two texts from start to end. */
public class SimpleRatio implements Ratio {
    @Override
    public int apply(String s1, String s2) {
        return (int) Math.round(100 * DiffUtils.getRatio(s1, s2));
    }

    @Override
    public int apply(String s1, String s2, ToStringFunction<String> sp) {
        return apply(sp.apply(s1), sp.apply(s2));
    }
}
