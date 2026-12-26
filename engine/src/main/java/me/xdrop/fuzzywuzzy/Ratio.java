package me.xdrop.fuzzywuzzy;

/** A score that compares two texts as they are, or after preparing both. */
public interface Ratio extends Applicable {
    int apply(String s1, String s2);

    int apply(String s1, String s2, ToStringFunction<String> sp);
}
