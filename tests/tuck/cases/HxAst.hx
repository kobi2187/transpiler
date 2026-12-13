// A record that holds a sum type which holds the record again, as Haxe's
// macro AST does (Expr holds an ExprDef; EBinop holds Exprs).
typedef Expr = {expr:ExprDef, pos:Int};

enum ExprDef {
    EConst(v:Int);
    EAdd(a:Expr, b:Expr);
    ENeg(e:Expr);
}

class HxAst {
    static function eval(e:Expr):Int {
        return switch (e.expr) {
            case EConst(v): v;
            case EAdd(a, b): eval(a) + eval(b);
            case ENeg(x): -eval(x);
        }
    }

    static function main():Void {
        var one:Expr = {expr: EConst(1), pos: 0};
        var two:Expr = {expr: EConst(2), pos: 1};
        var sum:Expr = {expr: EAdd(one, {expr: ENeg(two), pos: 2}), pos: 3};
        sum.pos = 9;
        Sys.println(eval(sum) + " " + sum.pos + " " + one.pos);
    }
}
