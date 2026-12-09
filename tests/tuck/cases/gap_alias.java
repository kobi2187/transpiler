// GAPS.md, "Shared objects (aliasing)". A Java object is a reference: two
// names for one object see each other's writes, a callee's writes reach the
// caller, an object in a list is the same object as outside it, and `==` on
// objects asks "the same object?". expected/gap_alias.out is Java's output.

import java.util.ArrayList;
import java.util.List;

class Counter {
    int n;
}

class Alias {
    static void bump(Counter c) {
        c.n++;
    }

    public static void main(String[] args) {
        Counter x = new Counter();
        Counter y = x;              // one object, two names
        y.n = 5;
        System.out.println("through an alias: " + x.n);      // 5

        bump(x);                    // the callee writes the caller's object
        System.out.println("after a call: " + x.n);          // 6

        List<Counter> list = new ArrayList<>();
        list.add(x);
        list.get(0).n = 10;         // the element is x itself
        System.out.println("through a list: " + x.n);        // 10

        Counter z = new Counter();
        z.n = 10;
        System.out.println("x == z: " + (x == z));           // false: two objects
        System.out.println("x == y: " + (x == y));           // true: one object
    }
}
