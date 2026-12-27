package me.xdrop.diffutils.structs;

/** One changed or unchanged stretch: its range in the first text and in the second. */
public final class OpCode {
    public EditType type;
    public int sbeg;
    public int send;
    public int dbeg;
    public int dend;

    @Override
    public String toString() {
        return type + "(" + sbeg + "," + send + "," + dbeg + "," + dend + ")";
    }
}
