// The D probe: a class, loops, an array, string building.
// expected/dprobe.out is what D's build (ldc2) prints.
import std.stdio;
import std.conv : to;

class Counter {
    int n;

    this(int start) {
        n = start;
    }

    void inc(int by) {
        n += by;
    }
}

int fib(int n) {
    int a = 0;
    int b = 1;
    for (int i = 0; i < n; i++) {
        int t = a + b;
        a = b;
        b = t;
    }
    return a;
}

string classify(int x) {
    if (x < 0) {
        return "neg";
    } else if (x == 0) {
        return "zero";
    }
    return "pos";
}

void main() {
    auto c = new Counter(3);
    c.inc(4);
    writeln("counter " ~ c.n.to!string);
    int[] xs = [5, 3, 8];
    xs ~= 1;
    int total = 0;
    foreach (x; xs) {
        total += x;
    }
    writeln("fib ", fib(10), " total ", total, " ", xs.length);
    writeln(classify(-2) ~ " " ~ classify(0) ~ " " ~ classify(7));
}
