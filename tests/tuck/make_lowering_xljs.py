#!/usr/bin/env python3
"""Writes cases/lowering.xljs: an XLang file built from the source-specific
(xnkExternal_*) kinds the Tuck passes lower, which none of the parsers that
build here produce today. Run it after changing the cases below; the .xljs is
checked in so the suite does not depend on Python.

The program it encodes, in C#-like pseudocode:

    interface IShape { double Area(); }            // xnkExternal_Interface
    class Box : IShape {
        int Width { get; set; }                     // auto property → field
        int Height { get; set; }
        int Cells { get { return Width * Height; } }   // computed → getter
        double Area() { return Cells; }
    }
    class Temp {
        int Celsius { get; set; }
        int Fahrenheit { get { return Celsius * 9 / 5 + 32; }       // computed:
                         set { Celsius = (value - 32) * 5 / 9; } }  // getter + setX
    }
    static string Sign(int x) => x > 0 ? "pos" : x < 0 ? "neg" : "zero";
    static int CountOdd(int limit) {               // C-style for, continue
        int n = 0;
        for (int i = 0; i < limit; i += 1) { if (i % 2 == 0) continue; n++; }
        return n;
    }
    static int EveryThird(int limit) {             // non-unit step: while lowering
        int s = 0;
        for (int i = 0; i < limit; i += 3) { if (i == 6) continue; s += i; }
        return s;
    }
    static int Digits(int x) {                      // do-while with continue
        int count = 0;
        do { count++; x = x / 10; if (x == 5) continue; } while (x > 0);
        return count;
    }
    static string Day(int d) {                      // switch, C fall-through
        string s = "";
        switch (d) { case 0: case 6: s = "weekend"; break;
                     case 1: s = "mon"; goto case 2;   // caseFallthrough
                     case 2: s = s + "-early"; break;
                     default: s = "mid"; break; }
        return s;
    }
    static int Scan(int n) {                        // a `break` nested in an arm
        int acc = 0; int i = 0;                     // leaves the switch, not the loop
        while (i < n) {
            switch (i % 3) { case 0: if (i > 4) break; acc += 100; break;
                             case 1: acc += 1; break;
                             default: acc += 10; break; }
            i++;
        }
        return acc;                                  // 233
    }
    static int Pick(int x, int limit) {             // non-constant label: if-chain
        switch (x * 2) { case limit: return 1; case 0: return 2; default: return 3; }
    }
    static string Kind(int x) {                     // Go tagless switch, three labels
        switch { case x < 0, x > 100, x == 50: return "odd";
                 case x % 2 == 0: return "even"; default: return "other"; }
    }
    static int Main() {
        var b = new Box { Width = 3, Height = 4 };   // (constructed field by field)
        Console.WriteLine($"box {b.Width}x{b.Height} = {b.Cells}");
        Console.WriteLine(Sign(3) + Sign(-2) + Sign(0));
        Console.WriteLine($"{CountOdd(10)} {EveryThird(20)} {Digits(12345)}");
        Console.WriteLine(Day(0) + " " + Day(1) + " " + Day(2) + " " + Day(4));
        var t = new Temp(); t.Fahrenheit = 212;
        string nick = null;
        Console.WriteLine($"{t.Celsius}C={t.Fahrenheit}F {nick ?? "anon"}");
        Console.WriteLine($"{Scan(9)} {Pick(5, 10)}{Pick(0, 10)}{Pick(3, 10)}");
        Console.WriteLine($"{Kind(-1)} {Kind(101)} {Kind(50)} {Kind(4)} {Kind(7)}");
        return CountOdd(10) + EveryThird(20) + Digits(12345);   // 5 + 57 + 5 = 67
    }
"""
import json, os

def ident(n): return {"kind": "xnkIdentifier", "identName": n}
def t(n): return {"kind": "xnkNamedType", "typeName": n}
def i(v): return {"kind": "xnkIntLit", "literalValue": str(v)}
def s(v): return {"kind": "xnkStringLit", "literalValue": v}
def bin(op, l, r): return {"kind": "xnkBinaryExpr", "binaryOp": op, "binaryLeft": l, "binaryRight": r}
def asgn(l, r): return {"kind": "xnkAsgn", "asgnLeft": l, "asgnRight": r}
def block(*xs): return {"kind": "xnkBlockStmt", "blockBody": list(xs)}
def ret(x=None): return {"kind": "xnkReturnStmt", "returnExpr": x}
def var(n, init, typ=None): return {"kind": "xnkVarDecl", "declName": n, "declType": typ, "initializer": init}
def call(f, *args): return {"kind": "xnkCallExpr", "callee": f, "args": list(args), "isConstructor": False}
def new(cls, *args): return {"kind": "xnkCallExpr", "callee": ident(cls), "args": list(args), "isConstructor": True}
def member(o, m): return {"kind": "xnkMemberAccessExpr", "memberExpr": o, "memberName": m}
def this(): return {"kind": "xnkThisExpr"}
def param(n, typ): return {"kind": "xnkParameter", "paramName": n, "paramType": t(typ), "defaultValue": None}
def if_(c, body, els=None): return {"kind": "xnkIfStmt", "ifCondition": c, "ifBody": body, "elifBranches": [], "elseBody": els}
def postinc(x): return {"kind": "xnkUnaryExpr", "unaryOp": "postinc", "unaryOperand": x}
def cont(): return {"kind": "xnkContinueStmt", "label": None}
def brk(): return {"kind": "xnkBreakStmt", "label": None}
def ternary(c, a, b): return {"kind": "xnkExternal_Ternary", "extTernaryCondition": c, "extTernaryThen": a, "extTernaryElse": b}
def interp(*parts):
    return {"kind": "xnkExternal_StringInterp", "extInterpParts": [p if isinstance(p, dict) else s(p) for p in parts],
            "extInterpIsExpr": [isinstance(p, dict) and p["kind"] != "xnkStringLit" for p in parts]}
def fn(name, params, rtype, body, static=True):
    return {"kind": "xnkFuncDecl", "funcName": name, "params": params,
            "returnType": t(rtype) if rtype else None, "body": body, "isAsync": False,
            "funcIsStatic": static, "funcVisibility": "public"}
def prop(name, typ, getter=None):
    return {"kind": "xnkExternal_Property", "extPropName": name, "extPropType": t(typ),
            "extPropVisibility": "public", "extPropIsStatic": False,
            "extPropHasGetter": True, "extPropHasSetter": getter is None,
            "extPropGetterBody": getter, "extPropSetterBody": None, "extPropInitializer": None}
def prop_rw(name, typ, getter, setter):
    p = prop(name, typ, getter)
    p["extPropHasSetter"] = True
    p["extPropSetterBody"] = setter
    return p
def for_(init, cond, step, body):
    return {"kind": "xnkExternal_ForStmt", "extForInit": init, "extForCond": cond,
            "extForIncrement": step, "extForBody": body}
def writeline(x): return call(member(ident("Console"), "WriteLine"), x)
def case(values, body): return {"kind": "xnkCaseClause", "caseValues": values, "caseBody": body, "caseFallthrough": False}

shape = {"kind": "xnkExternal_Interface", "extInterfaceName": "IShape", "extInterfaceBaseTypes": [],
         "extInterfaceMembers": [fn("Area", [], "double", None, static=False)]}
box = {"kind": "xnkClassDecl", "typeNameDecl": "Box", "baseTypes": [t("IShape")], "members": [
    prop("Width", "int"), prop("Height", "int"),
    prop("Cells", "int", getter=block(ret(bin("mul", member(this(), "Width"), member(this(), "Height"))))),
    fn("Area", [], "double", block(ret(ident("Cells"))), static=False)]}
temp = {"kind": "xnkClassDecl", "typeNameDecl": "Temp", "baseTypes": [], "members": [
    prop("Celsius", "int"),
    prop_rw("Fahrenheit", "int",
            block(ret(bin("add", bin("div", bin("mul", ident("Celsius"), i(9)), i(5)), i(32)))),
            block(asgn(ident("Celsius"), bin("div", bin("mul", bin("sub", ident("value"), i(32)), i(5)), i(9)))))]}
sign = fn("Sign", [param("x", "int")], "string", block(ret(
    ternary(bin("gt", ident("x"), i(0)), s("pos"),
            ternary(bin("lt", ident("x"), i(0)), s("neg"), s("zero"))))))
count_odd = fn("CountOdd", [param("limit", "int")], "int", block(
    var("n", i(0), t("int")),
    for_(var("i", i(0), t("int")), bin("lt", ident("i"), ident("limit")), bin("adda", ident("i"), i(1)),
         block(if_(bin("eq", bin("mod", ident("i"), i(2)), i(0)), block(cont())), postinc(ident("n")))),
    ret(ident("n"))))
every_third = fn("EveryThird", [param("limit", "int")], "int", block(
    var("s", i(0), t("int")),
    for_(var("i", i(0), t("int")), bin("lt", ident("i"), ident("limit")), bin("adda", ident("i"), i(3)),
         block(if_(bin("eq", ident("i"), i(6)), block(cont())), bin("adda", ident("s"), ident("i")))),
    ret(ident("s"))))
digits = fn("Digits", [param("x", "int")], "int", block(
    var("count", i(0), t("int")),
    {"kind": "xnkExternal_DoWhile", "extDoWhileCondition": bin("gt", ident("x"), i(0)),
     "extDoWhileBody": block(postinc(ident("count")), asgn(ident("x"), bin("div", ident("x"), i(10))),
                             if_(bin("eq", ident("x"), i(5)), block(cont())))},
    ret(ident("count"))))
day = fn("Day", [param("d", "int")], "string", block(
    var("s", s(""), t("string")),
    {"kind": "xnkSwitchStmt", "switchExpr": ident("d"), "switchCases": [
        case([i(0)], block()),
        case([i(6)], block(asgn(ident("s"), s("weekend")), brk())),
        dict(case([i(1)], block(asgn(ident("s"), s("mon")))), caseFallthrough=True),
        case([i(2)], block(asgn(ident("s"), bin("add", ident("s"), s("-early"))), brk())),
        {"kind": "xnkDefaultClause", "defaultBody": block(asgn(ident("s"), s("mid")), brk())}]},
    ret(ident("s"))))
scan = fn("Scan", [param("n", "int")], "int", block(
    var("acc", i(0), t("int")), var("i", i(0), t("int")),
    {"kind": "xnkWhileStmt", "whileCondition": bin("lt", ident("i"), ident("n")), "whileBody": block(
        {"kind": "xnkSwitchStmt", "switchExpr": bin("mod", ident("i"), i(3)), "switchCases": [
            case([i(0)], block(if_(bin("gt", ident("i"), i(4)), block(brk())),
                               bin("adda", ident("acc"), i(100)), brk())),
            case([i(1)], block(bin("adda", ident("acc"), i(1)), brk())),
            {"kind": "xnkDefaultClause", "defaultBody": block(bin("adda", ident("acc"), i(10)), brk())}]},
        postinc(ident("i")))},
    ret(ident("acc"))))
pick = fn("Pick", [param("x", "int"), param("limit", "int")], "int", block(
    {"kind": "xnkSwitchStmt", "switchExpr": bin("mul", ident("x"), i(2)), "switchCases": [
        case([ident("limit")], block(ret(i(1)))),
        case([i(0)], block(ret(i(2)))),
        {"kind": "xnkDefaultClause", "defaultBody": block(ret(i(3)))}]}))
kind = fn("Kind", [param("x", "int")], "string", block(
    {"kind": "xnkExternal_GoTaglessSwitch", "extGoTaglessSwitchCases": [
        case([bin("lt", ident("x"), i(0)), bin("gt", ident("x"), i(100)), bin("eq", ident("x"), i(50))],
             block(ret(s("odd")))),
        case([bin("eq", bin("mod", ident("x"), i(2)), i(0))], block(ret(s("even")))),
        {"kind": "xnkDefaultClause", "defaultBody": block(ret(s("other")))}]}))
b = ident("b")
main = fn("Main", [], "int", block(
    var("b", new("Box"), t("Box")),
    asgn(member(b, "Width"), i(3)), asgn(member(b, "Height"), i(4)),
    writeline(interp("box ", member(b, "Width"), "x", member(b, "Height"), " = ", member(b, "Cells"))),
    writeline(bin("add", bin("add", call(ident("Sign"), i(3)), call(ident("Sign"), i(-2))), call(ident("Sign"), i(0)))),
    writeline(interp(call(ident("CountOdd"), i(10)), " ", call(ident("EveryThird"), i(20)), " ",
                     call(ident("Digits"), i(12345)))),
    writeline(interp(call(ident("Day"), i(0)), " ", call(ident("Day"), i(1)), " ",
                     call(ident("Day"), i(2)), " ", call(ident("Day"), i(4)))),
    var("t", new("Temp"), t("Temp")),
    asgn(member(ident("t"), "Fahrenheit"), i(212)),
    var("nick", {"kind": "xnkNilLit"}, t("string")),
    writeline(interp(member(ident("t"), "Celsius"), "C=", member(ident("t"), "Fahrenheit"), "F ",
                     bin("nullcoalesce", ident("nick"), s("anon")))),
    writeline(interp(call(ident("Scan"), i(9)), " ", call(ident("Pick"), i(5), i(10)),
                     call(ident("Pick"), i(0), i(10)), call(ident("Pick"), i(3), i(10)))),
    writeline(interp(call(ident("Kind"), i(-1)), " ", call(ident("Kind"), i(101)), " ",
                     call(ident("Kind"), i(50)), " ", call(ident("Kind"), i(4)), " ", call(ident("Kind"), i(7)))),
    ret(bin("add", bin("add", call(ident("CountOdd"), i(10)), call(ident("EveryThird"), i(20))),
            call(ident("Digits"), i(12345))))))
program = {"kind": "xnkClassDecl", "typeNameDecl": "Program", "baseTypes": [], "members": [
    sign, count_odd, every_third, digits, day, scan, pick, kind, main]}
f = {"kind": "xnkFile", "fileName": "lowering.cs", "sourceLang": "csharp",
     "moduleDecls": [shape, box, temp, program]}
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "cases", "lowering.xljs")
with open(out, "w") as fh:
    json.dump(f, fh, indent=1)
print("wrote", out)
