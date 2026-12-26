package me.xdrop.fuzzywuzzy.algorithms;

import me.xdrop.fuzzywuzzy.Ratio;
import me.xdrop.fuzzywuzzy.ToStringFunction;
import me.xdrop.fuzzywuzzy.ratios.SimpleRatio;

/** A score that rearranges the words and leaves the comparison to a {@link Ratio}. */
public abstract class RatioAlgorithm extends BasicAlgorithm {
    private Ratio ratio;

    public RatioAlgorithm() {
        this(new SimpleRatio());
    }

    public RatioAlgorithm(ToStringFunction<String> stringFunction) {
        this(stringFunction, new SimpleRatio());
    }

    public RatioAlgorithm(Ratio ratio) {
        this.ratio = ratio;
    }

    public RatioAlgorithm(ToStringFunction<String> stringFunction, Ratio ratio) {
        super(stringFunction);
        this.ratio = ratio;
    }

    public abstract int apply(String s1, String s2, Ratio ratio, ToStringFunction<String> stringFunction);

    public RatioAlgorithm with(Ratio ratio) {
        this.ratio = ratio;
        return this;
    }

    public int apply(String s1, String s2, Ratio ratio) {
        return apply(s1, s2, ratio, getStringFunction());
    }

    @Override
    public int apply(String s1, String s2, ToStringFunction<String> stringFunction) {
        return apply(s1, s2, ratio, stringFunction);
    }

    public void setRatio(Ratio ratio) {
        this.ratio = ratio;
    }

    public Ratio getRatio() {
        return ratio;
    }
}
