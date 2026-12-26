package me.xdrop.fuzzywuzzy.algorithms;

import me.xdrop.fuzzywuzzy.FuzzySearch;
import me.xdrop.fuzzywuzzy.ToStringFunction;

/**
 * The best of the other scores, each weighted by how much it forgives. Texts
 * of a very different length are compared by their best matching part.
 */
public class WeightedRatio extends BasicAlgorithm {
    /** What a score that ignores the order of the words counts for. */
    public static final double UNBASE_SCALE = .95;
    /** What a score that looks at a part of the longer text counts for. */
    public static final double PARTIAL_SCALE = .90;
    public static final boolean TRY_PARTIALS = true;

    /** From this length ratio on parts are compared, and from the second one on they count for less. */
    private static final double PARTIAL_FROM = 1.5;
    private static final double FAR_LONGER_ABOVE = 8;
    private static final double FAR_LONGER_SCALE = .6;

    @Override
    public int apply(String s1, String s2, ToStringFunction<String> stringFunction) {
        String text1 = stringFunction.apply(s1);
        String text2 = stringFunction.apply(s2);
        if (text1.isEmpty() || text2.isEmpty()) return 0;

        double lengths = (double) Math.max(text1.length(), text2.length()) / Math.min(text1.length(), text2.length());
        double best = FuzzySearch.ratio(text1, text2);
        if (lengths < PARTIAL_FROM) {
            best = Math.max(best, FuzzySearch.tokenSortRatio(text1, text2) * UNBASE_SCALE);
            best = Math.max(best, FuzzySearch.tokenSetRatio(text1, text2) * UNBASE_SCALE);
        } else {
            double scale = lengths > FAR_LONGER_ABOVE ? FAR_LONGER_SCALE : PARTIAL_SCALE;
            best = Math.max(best, FuzzySearch.partialRatio(text1, text2) * scale);
            best = Math.max(best, FuzzySearch.tokenSortPartialRatio(text1, text2) * UNBASE_SCALE * scale);
            best = Math.max(best, FuzzySearch.tokenSetPartialRatio(text1, text2) * UNBASE_SCALE * scale);
        }
        return (int) Math.round(best);
    }
}
