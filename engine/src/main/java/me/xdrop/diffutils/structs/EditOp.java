package me.xdrop.diffutils.structs;

/** One changed character: where it is in the first text and in the second. */
public final class EditOp {
    public EditType type;
    public int spos;
    public int dpos;

    @Override
    public String toString() {
        return type + "(" + spos + "," + dpos + ")";
    }
}
