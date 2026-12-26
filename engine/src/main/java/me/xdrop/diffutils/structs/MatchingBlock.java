package me.xdrop.diffutils.structs;

/** A stretch both texts share: where it starts in each, and how long it is. */
public final class MatchingBlock {
    public int spos;
    public int dpos;
    public int length;

    @Override
    public String toString() {
        return "(" + spos + "," + dpos + "," + length + ")";
    }
}
