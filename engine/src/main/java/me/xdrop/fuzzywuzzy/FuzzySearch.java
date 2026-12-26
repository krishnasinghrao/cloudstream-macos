package me.xdrop.fuzzywuzzy;

import java.util.Collection;
import java.util.List;
import me.xdrop.fuzzywuzzy.algorithms.TokenSet;
import me.xdrop.fuzzywuzzy.algorithms.TokenSort;
import me.xdrop.fuzzywuzzy.algorithms.WeightedRatio;
import me.xdrop.fuzzywuzzy.model.BoundExtractedResult;
import me.xdrop.fuzzywuzzy.model.ExtractedResult;
import me.xdrop.fuzzywuzzy.ratios.PartialRatio;
import me.xdrop.fuzzywuzzy.ratios.SimpleRatio;

/**
 * The entry point extensions use. Every score runs from 0 to 100. Where no
 * scorer is given, choices are compared by {@link WeightedRatio}.
 */
public class FuzzySearch {
    /** How alike the two texts are as a whole. Counts case and punctuation. */
    public static int ratio(String s1, String s2) {
        return new SimpleRatio().apply(s1, s2);
    }

    public static int ratio(String s1, String s2, ToStringFunction<String> stringFunction) {
        return new SimpleRatio().apply(s1, s2, stringFunction);
    }

    /** How alike the shorter text and the best matching part of the longer one are. Counts case and punctuation. */
    public static int partialRatio(String s1, String s2) {
        return new PartialRatio().apply(s1, s2);
    }

    public static int partialRatio(String s1, String s2, ToStringFunction<String> stringFunction) {
        return new PartialRatio().apply(s1, s2, stringFunction);
    }

    /** {@link #partialRatio} of the words in alphabetical order. */
    public static int tokenSortPartialRatio(String s1, String s2) {
        return new TokenSort().with(new PartialRatio()).apply(s1, s2);
    }

    public static int tokenSortPartialRatio(String s1, String s2, ToStringFunction<String> stringFunction) {
        return new TokenSort().with(new PartialRatio()).apply(s1, s2, stringFunction);
    }

    /** {@link #ratio} of the words in alphabetical order. */
    public static int tokenSortRatio(String s1, String s2) {
        return new TokenSort().apply(s1, s2);
    }

    public static int tokenSortRatio(String s1, String s2, ToStringFunction<String> stringFunction) {
        return new TokenSort().apply(s1, s2, stringFunction);
    }

    /** {@link #ratio} by the words both texts share. */
    public static int tokenSetRatio(String s1, String s2) {
        return new TokenSet().apply(s1, s2);
    }

    public static int tokenSetRatio(String s1, String s2, ToStringFunction<String> stringFunction) {
        return new TokenSet().apply(s1, s2, stringFunction);
    }

    /** {@link #partialRatio} by the words both texts share. */
    public static int tokenSetPartialRatio(String s1, String s2) {
        return new TokenSet().with(new PartialRatio()).apply(s1, s2);
    }

    public static int tokenSetPartialRatio(String s1, String s2, ToStringFunction<String> stringFunction) {
        return new TokenSet().with(new PartialRatio()).apply(s1, s2, stringFunction);
    }

    /** The best of the scores above, each weighted by how much it forgives. */
    public static int weightedRatio(String s1, String s2) {
        return new WeightedRatio().apply(s1, s2);
    }

    public static int weightedRatio(String s1, String s2, ToStringFunction<String> stringFunction) {
        return new WeightedRatio().apply(s1, s2, stringFunction);
    }

    /** The best {@code limit} choices that reach the cut-off, best first. */
    public static List<ExtractedResult> extractTop(
            String query, Collection<String> choices, Applicable func, int limit, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, func, limit);
    }

    public static List<ExtractedResult> extractTop(String query, Collection<String> choices, int limit, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, new WeightedRatio(), limit);
    }

    public static List<ExtractedResult> extractTop(
            String query, Collection<String> choices, Applicable func, int limit) {
        return new Extractor().extractTop(query, choices, func, limit);
    }

    public static List<ExtractedResult> extractTop(String query, Collection<String> choices, int limit) {
        return new Extractor().extractTop(query, choices, new WeightedRatio(), limit);
    }

    public static <T> List<BoundExtractedResult<T>> extractTop(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func, int limit, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, toStringFunction, func, limit);
    }

    public static <T> List<BoundExtractedResult<T>> extractTop(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, int limit, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, toStringFunction, new WeightedRatio(), limit);
    }

    public static <T> List<BoundExtractedResult<T>> extractTop(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func, int limit) {
        return new Extractor().extractTop(query, choices, toStringFunction, func, limit);
    }

    public static <T> List<BoundExtractedResult<T>> extractTop(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, int limit) {
        return new Extractor().extractTop(query, choices, toStringFunction, new WeightedRatio(), limit);
    }

    /** Every choice that reaches the cut-off, best first. */
    public static List<ExtractedResult> extractSorted(
            String query, Collection<String> choices, Applicable func, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, func);
    }

    public static List<ExtractedResult> extractSorted(String query, Collection<String> choices, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, new WeightedRatio());
    }

    public static List<ExtractedResult> extractSorted(String query, Collection<String> choices, Applicable func) {
        return new Extractor().extractTop(query, choices, func);
    }

    public static List<ExtractedResult> extractSorted(String query, Collection<String> choices) {
        return new Extractor().extractTop(query, choices, new WeightedRatio());
    }

    public static <T> List<BoundExtractedResult<T>> extractSorted(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, toStringFunction, func);
    }

    public static <T> List<BoundExtractedResult<T>> extractSorted(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, int cutoff) {
        return new Extractor(cutoff).extractTop(query, choices, toStringFunction, new WeightedRatio());
    }

    public static <T> List<BoundExtractedResult<T>> extractSorted(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func) {
        return new Extractor().extractTop(query, choices, toStringFunction, func);
    }

    public static <T> List<BoundExtractedResult<T>> extractSorted(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction) {
        return new Extractor().extractTop(query, choices, toStringFunction, new WeightedRatio());
    }

    /** Every choice that reaches the cut-off, in the order of the list. */
    public static List<ExtractedResult> extractAll(
            String query, Collection<String> choices, Applicable func, int cutoff) {
        return new Extractor(cutoff).extractWithoutOrder(query, choices, func);
    }

    public static List<ExtractedResult> extractAll(String query, Collection<String> choices, int cutoff) {
        return new Extractor(cutoff).extractWithoutOrder(query, choices, new WeightedRatio());
    }

    public static List<ExtractedResult> extractAll(String query, Collection<String> choices, Applicable func) {
        return new Extractor().extractWithoutOrder(query, choices, func);
    }

    public static List<ExtractedResult> extractAll(String query, Collection<String> choices) {
        return new Extractor().extractWithoutOrder(query, choices, new WeightedRatio());
    }

    public static <T> List<BoundExtractedResult<T>> extractAll(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func, int cutoff) {
        return new Extractor(cutoff).extractWithoutOrder(query, choices, toStringFunction, func);
    }

    public static <T> List<BoundExtractedResult<T>> extractAll(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, int cutoff) {
        return new Extractor(cutoff).extractWithoutOrder(query, choices, toStringFunction, new WeightedRatio());
    }

    public static <T> List<BoundExtractedResult<T>> extractAll(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func) {
        return new Extractor().extractWithoutOrder(query, choices, toStringFunction, func);
    }

    public static <T> List<BoundExtractedResult<T>> extractAll(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction) {
        return new Extractor().extractWithoutOrder(query, choices, toStringFunction, new WeightedRatio());
    }

    /** The best choice. An empty list throws {@link java.util.NoSuchElementException}. */
    public static ExtractedResult extractOne(String query, Collection<String> choices, Applicable func) {
        return new Extractor().extractOne(query, choices, func);
    }

    public static ExtractedResult extractOne(String query, Collection<String> choices) {
        return new Extractor().extractOne(query, choices, new WeightedRatio());
    }

    public static <T> BoundExtractedResult<T> extractOne(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func) {
        return new Extractor().extractOne(query, choices, toStringFunction, func);
    }

    public static <T> BoundExtractedResult<T> extractOne(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction) {
        return new Extractor().extractOne(query, choices, toStringFunction, new WeightedRatio());
    }
}
