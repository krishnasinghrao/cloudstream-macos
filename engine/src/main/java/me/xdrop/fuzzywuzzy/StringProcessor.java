package me.xdrop.fuzzywuzzy;

/** The older form of {@link ToStringFunction}; extensions may still subclass it. */
@Deprecated
public abstract class StringProcessor implements ToStringFunction<String> {
    public abstract String process(String in);

    @Override
    public String apply(String item) {
        return process(item);
    }
}
