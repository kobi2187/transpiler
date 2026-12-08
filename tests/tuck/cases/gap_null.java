// GAPS.md, "null". A Java reference may be null, and null is not any value
// of the type: not "" for a String, not 0 for an Integer. The translation
// reads null as the type's zero value, so "absent" and "empty" merge.
// expected/gap_null.out is Java's output.

import java.util.HashMap;
import java.util.Map;

class Nulls {
    static String find(String[] words, String w) {
        for (String x : words) {
            if (x.equals(w)) return x;
        }
        return null;
    }

    public static void main(String[] args) {
        String[] words = {"", "a", "b"};
        System.out.println("found \"\": " + (find(words, "") != null));     // true: found
        System.out.println("found \"z\": " + (find(words, "z") != null));   // false

        Map<String, Integer> counts = new HashMap<>();
        counts.put("zero", 0);
        Integer z = counts.get("zero");
        Integer m = counts.get("missing");
        System.out.println("zero present: " + (z != null));      // true
        System.out.println("missing present: " + (m != null));   // false
    }
}
