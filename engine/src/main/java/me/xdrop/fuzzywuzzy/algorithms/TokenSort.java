package me.xdrop.fuzzywuzzy.algorithms;

import java.util.Arrays;
import me.xdrop.fuzzywuzzy.Ratio;
import me.xdrop.fuzzywuzzy.ToStringFunction;

/** Compares the words in alphabetical order, so their order in the text doesn't count. */
public class TokenSort extends RatioAlgorithm {
    @Override
    public int apply(String s1, String s2, Ratio ratio, ToStringFunction<String> stringFunction) {
        return ratio.apply(sorted(stringFunction.apply(s1)), sorted(stringFunction.apply(s2)));
    }

    private static String sorted(String text) {
        String[] words = Utils.words(text);
        Arrays.sort(words);
        return String.join(" ", words);
    }
}
