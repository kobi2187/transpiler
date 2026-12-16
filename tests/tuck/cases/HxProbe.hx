// The Haxe probe: a class, loops, an array, string building.
// expected/HxProbe.out is what `haxe --interp` prints.

class Counter {
    public var n:Int;
    public function new(start:Int) { n = start; }
    public function inc(by:Int):Void { n += by; }
}

class HxProbe {
    static function fib(n:Int):Int {
        var a = 0;
        var b = 1;
        for (i in 0...n) {
            var t = a + b;
            a = b;
            b = t;
        }
        return a;
    }

    static function classify(x:Int):String {
        if (x < 0) {
            return "neg";
        } else if (x == 0) {
            return "zero";
        }
        return "pos";
    }

    // inlined, these become value blocks whose int branch comes first
    static inline function clamp(f:Float, min = 0., max = 1.):Float {
        return f < min ? min : f > max ? max : f;
    }

    static function inside(d:Float):Bool {
        var n = 2;
        var r = d < 0 ? 0 : d > 9 ? n : d;
        return r == 0;
    }

    static function main():Void {
        var c = new Counter(3);
        c.inc(4);
        Sys.println("counter " + c.n);
        var xs = [5, 3, 8];
        xs.push(1);
        var total = 0;
        for (x in xs) {
            total += x;
        }
        Sys.println("fib " + fib(10) + " total " + total + " " + xs.length);
        Sys.println(classify(-2) + " " + classify(0) + " " + classify(7));
        // a float remainder: truncated, the sign of the left side
        var a = 7.5;
        var b = -7.5;
        Sys.println((a % 2.0) + " " + (b % 2.0) + " " + (a % -2.0));
        Sys.println(Std.int(clamp(0.5) * 255 + 0.499) + " " + Std.int(clamp(3.0) * 10));
        Sys.println(inside(-1.0) + " " + inside(4.0) + " " + inside(20.0));
    }
}
