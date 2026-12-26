package me.xdrop.fuzzywuzzy.algorithms;

import me.xdrop.fuzzywuzzy.StringProcessor;

/** The older form of {@link me.xdrop.fuzzywuzzy.ToStringFunction#NO_PROCESS}. */
@Deprecated
public class NoProcess extends StringProcessor {
    @Override
    public String process(String in) {
        return in;
    }
}
