// Java's library as javacompat maps it: StringBuilder chains, List
// remove-at vs remove-value, sets, nested map stores, Deque push, parsing.
// expected/jvlib.out is what Java prints.
import java.util.*;

public class jvlib {
    static String build(int[] xs) {
        StringBuilder sb = new StringBuilder();
        sb.append("[").append(xs.length).append("]");
        for (int i = 0; i < xs.length; i++) {
            if (i > 0) sb.append(',');
            sb.append(xs[i]);
        }
        sb.insert(0, "xs");
        sb.append(true).append(2.5);
        sb.deleteCharAt(2);
        return sb.reverse().toString();
    }

    public static void main(String[] args) {
        System.out.println(build(new int[]{3, 1, 2}));
        List<Integer> a = new ArrayList<>();
        a.add(10); a.add(20); a.add(30); a.add(1, 15);
        a.remove(0);
        System.out.println(a + " " + a.indexOf(30) + " " + a.contains(20));
        List<String> w = new ArrayList<>(Arrays.asList("x", "y", "z", "y"));
        w.remove("y");
        System.out.println(w + " " + w.lastIndexOf("y") + " " + w.subList(1, 3));
        Set<String> s = new TreeSet<>();
        s.add("pear"); s.add("apple"); s.add("fig"); s.add("apple");
        System.out.println(s + " " + s.size());
        Map<String, Map<String, Integer>> m = new HashMap<>();
        m.put("a", new HashMap<>());
        m.get("a").put("k", 1);
        m.get("a").put("k", m.get("a").get("k") + 41);
        m.putIfAbsent("b", new HashMap<>());
        System.out.println(m.get("a").get("k") + " " + m.containsKey("b") + " " + m.get("a").getOrDefault("z", -1));
        Deque<String> st = new ArrayDeque<>();
        st.push("a"); st.push("b"); st.push("c");
        System.out.println(st.peek() + " " + st.size());
        String t = "  Hello, World  ";
        System.out.println(t.trim().toUpperCase() + "|" + t.strip().substring(7) + "|" + t.indexOf("o", 7) + "|" + "ab".repeat(3) + "|" + "b".compareTo("a"));
        System.out.println(Integer.parseInt("-42") + Math.floorMod(-7, 3) + Math.round(2.5) + " " + Character.isDigit('7') + Character.toUpperCase('q'));
        System.out.println(Integer.parseInt("x1"));
    }
}
