package me.xdrop.fuzzywuzzy;

import java.util.ArrayList;
import java.util.Collection;
import java.util.Collections;
import java.util.List;
import me.xdrop.fuzzywuzzy.algorithms.Utils;
import me.xdrop.fuzzywuzzy.model.BoundExtractedResult;
import me.xdrop.fuzzywuzzy.model.ExtractedResult;

/** Scores a list of choices against a query and leaves out those below the cut-off. */
public class Extractor {
    private int cutoff;

    public Extractor() {
        this(0);
    }

    public Extractor(int cutoff) {
        this.cutoff = cutoff;
    }

    public Extractor with(int cutoff) {
        this.cutoff = cutoff;
        return this;
    }

    /** The choices in their own order. */
    public List<ExtractedResult> extractWithoutOrder(String query, Collection<String> choices, Applicable func) {
        List<ExtractedResult> results = new ArrayList<>();
        int index = 0;
        for (String choice : choices) {
            int score = func.apply(query, choice);
            if (score >= cutoff) results.add(new ExtractedResult(choice, score, index));
            index++;
        }
        return results;
    }

    /** The choices in their own order. */
    public <T> List<BoundExtractedResult<T>> extractWithoutOrder(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func) {
        List<BoundExtractedResult<T>> results = new ArrayList<>();
        int index = 0;
        for (T choice : choices) {
            String text = toStringFunction.apply(choice);
            int score = func.apply(query, text);
            if (score >= cutoff) results.add(new BoundExtractedResult<>(choice, text, score, index));
            index++;
        }
        return results;
    }

    /**
     * The best choice, and the first of equally good ones.
     *
     * @throws java.util.NoSuchElementException when no choice reaches the cut-off
     */
    public ExtractedResult extractOne(String query, Collection<String> choices, Applicable func) {
        return Collections.max(extractWithoutOrder(query, choices, func));
    }

    /** As {@link #extractOne(String, Collection, Applicable)}. */
    public <T> BoundExtractedResult<T> extractOne(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func) {
        return Collections.max(extractWithoutOrder(query, choices, toStringFunction, func));
    }

    /** All choices, best first; equally good ones keep their order. */
    public List<ExtractedResult> extractTop(String query, Collection<String> choices, Applicable func) {
        List<ExtractedResult> results = extractWithoutOrder(query, choices, func);
        results.sort(Collections.reverseOrder());
        return results;
    }

    /** All choices, best first; equally good ones keep their order. */
    public <T> List<BoundExtractedResult<T>> extractTop(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func) {
        List<BoundExtractedResult<T>> results = extractWithoutOrder(query, choices, toStringFunction, func);
        results.sort(Collections.reverseOrder());
        return results;
    }

    /** The best {@code limit} choices, best first; equally good ones come in any order. */
    public List<ExtractedResult> extractTop(String query, Collection<String> choices, Applicable func, int limit) {
        List<ExtractedResult> top = Utils.findTopKHeap(extractWithoutOrder(query, choices, func), limit);
        Collections.reverse(top);
        return top;
    }

    /** The best {@code limit} choices, best first; equally good ones come in any order. */
    public <T> List<BoundExtractedResult<T>> extractTop(
            String query, Collection<T> choices, ToStringFunction<T> toStringFunction, Applicable func, int limit) {
        List<BoundExtractedResult<T>> top =
                Utils.findTopKHeap(extractWithoutOrder(query, choices, toStringFunction, func), limit);
        Collections.reverse(top);
        return top;
    }

    public int getCutoff() {
        return cutoff;
    }

    public void setCutoff(int cutoff) {
        this.cutoff = cutoff;
    }
}
