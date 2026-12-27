package me.xdrop.fuzzywuzzy.algorithms;

import java.util.Locale;
import java.util.regex.Pattern;
import me.xdrop.fuzzywuzzy.ToStringFunction;

/** Lower case, with a space for everything that is no letter, mark, digit or underscore in any script. */
public class DefaultStringFunction implements ToStringFunction<String> {
    private static final Pattern NON_WORD = Pattern.compile("\\W", Pattern.UNICODE_CHARACTER_CLASS);

    /** {@code sub} is a regular expression replacement, so {@code $} and {@code \} are special in it. */
    public static String subNonAlphaNumeric(String in, String sub) {
        return NON_WORD.matcher(in).replaceAll(sub);
    }

    @Override
    public String apply(String item) {
        // Locale.ROOT: a title must not match differently on a Mac set to Turkish.
        return subNonAlphaNumeric(item, " ").toLowerCase(Locale.ROOT).trim();
    }
}
