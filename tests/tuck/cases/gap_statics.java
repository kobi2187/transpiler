// GAPS.md, "Mutable module state". A static field written at run time is
// state shared by every caller: here an id counter and a registry.
// expected/gap_statics.out is Java's output.

import java.util.ArrayList;
import java.util.List;

class Ids {
    static int next = 1;
    static List<String> registry = new ArrayList<>();

    static int fresh(String name) {
        registry.add(name);
        return next++;
    }
}

class Statics {
    public static void main(String[] args) {
        System.out.println(Ids.fresh("a"));        // 1
        System.out.println(Ids.fresh("b"));        // 2
        System.out.println(Ids.fresh("c"));        // 3
        System.out.println(Ids.registry.size());   // 3
    }
}
