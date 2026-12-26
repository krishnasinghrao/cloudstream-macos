package me.xdrop.fuzzywuzzy.algorithms;

import java.util.Locale;
import java.util.regex.Pattern;
import me.xdrop.fuzzywuzzy.StringProcessor;

/** The older form of {@link DefaultStringFunction}, which also drops underscores and most combining marks. */
@Deprecated
public class DefaultStringProcessor extends StringProcessor {
    private static final Pattern NON_ALPHANUMERIC =
            Pattern.compile("[^\\p{Alnum}]", Pattern.UNICODE_CHARACTER_CLASS);

    /** {@code sub} is a regular expression replacement, so {@code $} and {@code \} are special in it. */
    public static String subNonAlphaNumeric(String in, String sub) {
        return NON_ALPHANUMERIC.matcher(in).replaceAll(sub);
    }

    @Override
    public String process(String in) {
        return subNonAlphaNumeric(in, " ").toLowerCase(Locale.ROOT).trim();
    }
}
