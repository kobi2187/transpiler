// D's language constructs, as the D front end reads them: structs (values),
// interfaces, classes with override and super, enums, switch (lists,
// ranges, default), final switch, foreach over arrays, indices and
// ranges, foreach_reverse, while and do-while, labelled loops, templates,
// UFCS, ref parameters, associative arrays, ternaries, auto, truncating
// integer / and %, and writeln's text of a double. Few library calls:
// those are the compat layer's. expected/dconstructs.out is what D's
// build (ldc2) prints.
import std.stdio;
import std.conv : to;

struct Point {
    int x;
    int y;

    int dist2() const {
        return x * x + y * y;
    }
}

interface Shape {
    double area();
    string label();
}

class Base : Shape {
    protected string kind;

    this(string kind) {
        this.kind = kind;
    }

    double area() {
        return 0;
    }

    string label() {
        return kind ~ ":" ~ area().to!string;
    }
}

class Rect : Base {
    private double w, h;

    this(double w, double h) {
        super("rect");
        this.w = w;
        this.h = h;
    }

    override double area() {
        return w * h;
    }
}

class Circle : Base {
    private double r;

    this(double r) {
        super("circle");
        this.r = r;
    }

    override double area() {
        return 3 * r * r;
    }

    override string label() {
        return "round " ~ super.label();
    }
}

enum Color { red, green, blue }

string describe(Color c) {
    final switch (c) {
        case Color.red:
            return "red";
        case Color.green, Color.blue:
            return "cool";
    }
}

string grade(int n) {
    switch (n) {
        case 90: .. case 100:
            return "A";
        case 80: .. case 89:
            return "B";
        default:
            return "C";
    }
}

T first(T)(T[] xs, T fallback) {
    return xs.length > 0 ? xs[0] : fallback;
}

int twice(int x) {
    return x * 2;
}

void bump(ref int x, int by) {
    x += by;
}

string findPair(int limit) {
    outer: for (int i = 1; i < limit; i++) {
        for (int j = 1; j < limit; j++) {
            if (i * j == 12) {
                return i.to!string ~ "x" ~ j.to!string;
            }
            if (j > i) continue outer;
        }
    }
    return "none";
}

void main() {
    Point p = Point(3, 4);
    Point q = p;            // a copy: structs are values
    q.x = 10;
    writeln(p.x, " ", q.x, " ", p.dist2());

    Shape[] shapes = [new Rect(2, 3.5), new Circle(1)];
    foreach (s; shapes) {
        writeln(s.label());
    }
    writeln(describe(Color.red), " ", describe(Color.blue));
    writeln(grade(95), grade(85), grade(10));
    writeln(first([5, 6], 0), " ", first!int([], -1), " ", 6.twice);

    int counter = 1;
    bump(counter, 4);
    writeln("bumped ", counter);

    int[string] counts;
    foreach (w; ["a", "b", "a"]) {
        counts[w] += 1;
    }
    writeln("a=", counts["a"], " b=", counts["b"], " has c: ", ("c" in counts) !is null);

    int total = 0;
    foreach (i; 0 .. 5) {
        total += i;
    }
    foreach (i, x; [10, 20, 30]) {
        total += cast(int) i * x;
    }
    string back;
    foreach_reverse (x; [1, 2, 3]) {
        back ~= x.to!string;
    }
    writeln(total, " ", back);

    int k = 0;
    do {
        k += 3;
    } while (k < 10);
    while (k > 0) {
        k -= 4;
    }
    writeln(k, " ", findPair(10));
    writeln(-7 / 2, " ", -7 % 3, " ", 7.0, " ", 1.0 / 3, " ", 3.5);
    auto big = 10 > 3 ? "yes" : "no";
    writeln(big);
}
