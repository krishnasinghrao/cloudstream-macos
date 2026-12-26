package me.xdrop.fuzzywuzzy.model;

/** An {@link ExtractedResult} that also carries the item its text was made from. */
public class BoundExtractedResult<T> implements Comparable<BoundExtractedResult<T>> {
    private final T referent;
    private String string;
    private final int score;
    private final int index;

    public BoundExtractedResult(T referent, String string, int score, int index) {
        this.referent = referent;
        this.string = string;
        this.score = score;
        this.index = index;
    }

    public T getReferent() {
        return referent;
    }

    public String getString() {
        return string;
    }

    public void setString(String string) {
        this.string = string;
    }

    public int getScore() {
        return score;
    }

    public int getIndex() {
        return index;
    }

    @Override
    public String toString() {
        return "(string: " + string + ", score: " + score + ", index: " + index + ")";
    }

    @Override
    public int compareTo(BoundExtractedResult<T> o) {
        return Integer.compare(score, o.score);
    }
}
