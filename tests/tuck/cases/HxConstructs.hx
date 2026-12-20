// Haxe's language constructs, as the Haxe front end reads them: classes,
// inheritance and super, interfaces, enums with arguments and switch over
// them, switch on values, if as an expression, / on ints, 0...n and while,
// structure types and object literals, Null<T>, string interpolation. Few
// library calls: those are the compat layer's. expected/HxConstructs.out is
// what `haxe --interp` prints.

interface Shape {
    function area():Float;
    function label():String;
}

class Base implements Shape {
    var kind:String;
    public function new(kind:String) {
        this.kind = kind;
    }
    public function area():Float {
        return 0.0;
    }
    public function label():String {
        return kind + ":" + area();
    }
}

class Rect extends Base {
    var w:Float;
    var h:Float;
    public function new(w:Float, h:Float) {
        super("rect");
        this.w = w;
        this.h = h;
    }
    override public function area():Float {
        return w * h;
    }
}

enum Token {
    Num(v:Int);
    Op(sym:String);
    End;
}

typedef Point = {x:Int, y:Int};

class HxConstructs {
    static function describe(t:Token):String {
        return switch (t) {
            case Num(v): "num " + v;
            case Op(s): "op " + s;
            case End: "end";
        }
    }

    static function grade(n:Int):String {
        switch (n) {
            case 10, 9: return "A";
            case 8: return "B";
            default: return "C";
        }
    }

    static function firstAbove(xs:Array<Int>, limit:Int):Null<Int> {
        for (i in 0...xs.length) {
            if (xs[i] > limit) return i;
        }
        return null;
    }

    static inline var TINY = 1E-3;

    static function main():Void {
        var shapes:Array<Shape> = [new Rect(2, 3.5), new Base("none")];
        for (s in shapes) Sys.println(s.label());
        Sys.println(describe(Num(7)) + ", " + describe(Op("+")) + ", " + describe(End));
        Sys.println(grade(9) + grade(8) + grade(1));
        var p:Point = {x: 3, y: 4};
        Sys.println('p=${p.x},${p.y} sum=${p.x + p.y}');
        var parity = if (7 % 2 == 0) "even" else "odd";
        Sys.println("7 is " + parity + " " + (7 / 2) + " " + (-7 % 3));
        Sys.println(Std.int(-7 / 2) + Std.int(9.9));
        var found = firstAbove([1, 5, 9], 4);
        Sys.println(found == null ? "none" : "at " + found);
        var t = 0;
        while (t < 10) t += 3;
        Sys.println(t);
        // an exponent literal, and Std.string on a float and an int
        Sys.println(Std.string(TINY * 2) + " " + Std.string(3) + " " + Std.string(2.5));
    }
}
