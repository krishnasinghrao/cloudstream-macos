package me.xdrop.fuzzywuzzy;

/** Scores how alike two texts are, from 0 to 100. */
public interface Applicable {
    int apply(String s1, String s2);
}
