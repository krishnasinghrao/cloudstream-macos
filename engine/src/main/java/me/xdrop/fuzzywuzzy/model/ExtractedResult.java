package me.xdrop.fuzzywuzzy.model;

/** One choice with its score and its place in the list it came from. Orders by score. */
public class ExtractedResult implements Comparable<ExtractedResult> {
    private String string;
    private final int score;
    private final int index;

    public ExtractedResult(String string, int score, int index) {
        this.string = string;
        this.score = score;
        this.index = index;
    }

    @Override
    public int compareTo(ExtractedResult o) {
        return Integer.compare(score, o.score);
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
}
