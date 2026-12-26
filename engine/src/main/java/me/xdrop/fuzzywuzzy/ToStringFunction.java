package me.xdrop.fuzzywuzzy;

/** Turns an item into the text that is compared. */
public interface ToStringFunction<T> {
    ToStringFunction<String> NO_PROCESS = text -> text;

    String apply(T item);
}
