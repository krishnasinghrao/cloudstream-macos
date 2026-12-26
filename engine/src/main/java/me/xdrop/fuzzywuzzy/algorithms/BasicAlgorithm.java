package me.xdrop.fuzzywuzzy.algorithms;

import me.xdrop.fuzzywuzzy.Applicable;
import me.xdrop.fuzzywuzzy.ToStringFunction;

/** A score that prepares both texts first. */
public abstract class BasicAlgorithm implements Applicable {
    private ToStringFunction<String> stringFunction;

    public BasicAlgorithm() {
        this(new DefaultStringFunction());
    }

    public BasicAlgorithm(ToStringFunction<String> stringFunction) {
        this.stringFunction = stringFunction;
    }

    public abstract int apply(String s1, String s2, ToStringFunction<String> stringProcessor);

    @Override
    public int apply(String s1, String s2) {
        return apply(s1, s2, stringFunction);
    }

    public BasicAlgorithm with(ToStringFunction<String> stringFunction) {
        this.stringFunction = stringFunction;
        return this;
    }

    public BasicAlgorithm noProcessor() {
        return with(ToStringFunction.NO_PROCESS);
    }

    public ToStringFunction<String> getStringFunction() {
        return stringFunction;
    }
}
