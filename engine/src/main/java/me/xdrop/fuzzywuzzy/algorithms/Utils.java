package me.xdrop.fuzzywuzzy.algorithms;

import java.util.ArrayList;
import java.util.List;
import java.util.PriorityQueue;
import java.util.regex.Pattern;

public final class Utils {
    private static final Pattern SPACES = Pattern.compile("\\s+");

    /** The words of a text. An empty text is one empty word. */
    static String[] words(String text) {
        return SPACES.split(text.trim());
    }

    /** The {@code k} largest items, smallest first. */
    public static <T extends Comparable<T>> List<T> findTopKHeap(List<T> arr, int k) {
        if (k <= 0) return new ArrayList<>();
        PriorityQueue<T> largest = new PriorityQueue<>();
        for (T item : arr) {
            if (largest.size() < k) {
                largest.add(item);
            } else if (item.compareTo(largest.peek()) > 0) {
                largest.poll();
                largest.add(item);
            }
        }
        List<T> ascending = new ArrayList<>(largest.size());
        while (!largest.isEmpty()) ascending.add(largest.poll());
        return ascending;
    }

}
