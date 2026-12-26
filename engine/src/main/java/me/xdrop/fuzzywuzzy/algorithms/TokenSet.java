package me.xdrop.fuzzywuzzy.algorithms;

import java.util.Arrays;
import java.util.Collection;
import java.util.TreeSet;
import me.xdrop.fuzzywuzzy.Ratio;
import me.xdrop.fuzzywuzzy.ToStringFunction;

/**
 * Compares by the words both texts share: the shared words alone, and followed
 * by what each text has besides. Words that only one text has cost less, and
 * repeated ones nothing.
 */
public class TokenSet extends RatioAlgorithm {
    @Override
    public int apply(String s1, String s2, Ratio ratio, ToStringFunction<String> stringFunction) {
        TreeSet<String> only1 = new TreeSet<>(Arrays.asList(Utils.words(stringFunction.apply(s1))));
        TreeSet<String> only2 = new TreeSet<>(Arrays.asList(Utils.words(stringFunction.apply(s2))));
        TreeSet<String> both = new TreeSet<>(only1);
        both.retainAll(only2);
        only1.removeAll(both);
        only2.removeAll(both);

        String shared = String.join(" ", both);
        String full1 = followedBy(shared, only1);
        String full2 = followedBy(shared, only2);
        int best = Math.max(ratio.apply(shared, full1), ratio.apply(shared, full2));
        return Math.max(best, ratio.apply(full1, full2));
    }

    private static String followedBy(String shared, Collection<String> rest) {
        return (shared + " " + String.join(" ", rest)).trim();
    }
}
