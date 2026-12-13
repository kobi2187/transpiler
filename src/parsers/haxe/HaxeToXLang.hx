/**
 * Haxe to XLang: a compiler macro. Haxe types the input module, and this
 * converts its typed AST (exact types: Int and Float apart, every field and
 * call resolved) into the XLang JSON that src/core/xlangtypes.nim defines,
 * each kind's fields as named there and each operator as the schema spells
 * it (`add`, `lt`).
 *
 * How Haxe's constructs are written in XLang:
 * - A class is a class: its `var`s fields, its constructor's `super(...)`
 *   its base call, its statics static. An interface is an interface.
 * - An enum is a sum type (a constructor's arguments its variant's fields),
 *   or, when no constructor takes arguments, an enum. A `switch` over one,
 *   which Haxe types as a switch on the constructor's index with its
 *   arguments read off in the case, is a match of variant patterns again.
 * - `if`, `switch` and blocks are values: one in an expression is
 *   assigned in each branch (an `if` of two plain values is a ternary).
 * - `/` is true division (Int / Int is a Float in Haxe); `a...b` is the
 *   range to b - 1; `Null<T>` is an Option; a structure type (`{x:Int}`) a
 *   data class, and an object literal its construction.
 * - `Sys.println(x)` prints x's text; `trace(x)` prints "File.hx:line: x".
 *
 * Usage (from the input's directory):
 *   haxe -cp . -cp <this dir> --main Module --no-output --macro "HaxeToXLang.run('Module')"
 * prints the XLang JSON on stdout.
 */

import haxe.macro.Context;
import haxe.macro.Expr;
import haxe.macro.Type;
import haxe.Json;

using Lambda;

class HaxeToXLang {
    static var shapes:Map<String, String> = new Map();
    /** The modules whose types the module being converted uses: its imports,
     *  so a project tells apart two types of one name (h2d.col.Point,
     *  h3d.col.Point). */
    static var usedModules:Map<String, Bool> = new Map();
    /** A structure typedef's shape key → its name, over every module typed. */
    static var typedefShapes:Map<String, String> = new Map();
    /** The typer's temporaries met in this module: id → name. */
    static var temps:Map<Int, String> = new Map();
    static var extra:Array<Dynamic> = [];
    static var tempCount = 0;

    public static function run(module:String) {
        Context.onAfterTyping(function(types:Array<ModuleType>) {
            var mods = convertModules(types, m -> m == module);
            for (m in mods.keys()) Sys.println(Json.stringify(mods.get(m)));
        });
    }

    static var SKIPPED_DIRS = ["node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__"];
    /** What `new Map<K, V>()` is typed as: its abstract, or the class it picks. **/
    static var MAP_IMPLS = ["Map_Impl_", "StringMap", "IntMap", "ObjectMap", "EnumValueMap"];
    /** neutral_std's externs with no Tuck of their own: a call on one is a
     *  stub, typed from what Haxe says it gives (a cast to that type). **/
    static var PENDING_EXTERNS = ["Xml", "EReg", "Timer"];

    static function isPendingExtern(c:ClassType):Bool {
        return c.isExtern && PENDING_EXTERNS.indexOf(c.name) >= 0 && (c.pack.length == 0 || c.pack.join(".") == "haxe");
    }

    /** `x` as a value of `t`, so that the stub standing in for it returns one. **/
    static function typedAs(x:Dynamic, t:Type):Dynamic {
        return switch (Context.follow(t)) {
            case TAbstract(a, _) if (a.get().name == "Void"): x;
            default: {kind: "xnkCastExpr", castExpr: x, castType: typeOf(t)};
        }
    }

    /** Every module whose file is under `root` (outside hidden, dependency and
     *  build directories), each to `outDir/PATH.xljs`, PATH its module path
     *  (`a.b.C` is a/b/C): a library's whole source in one typing pass. With
     *  `only`, that one file (REL) alone. A module the converter cannot
     *  finish is logged and counted (src/parsers/README.md); haxe_to_xlang.sh
     *  is the command line around this. */
    /** Converts every module under `root`. With `withStd`, also the modules
        of Haxe's own standard library the program uses (`haxe.io.Bytes`),
        which are Haxe code too, except the target's externs (`js.*`): they
        are written beside the others, by module path. **/
    public static function runAll(outDir:String, root:String, ?only:String, ?withStd:Bool) {
        Context.onAfterTyping(function(types:Array<ModuleType>) {
            var full = haxe.io.Path.addTrailingSlash(sys.FileSystem.fullPath(root));
            // Haxe's std, and the converter's neutral_std that stands before it
            var stdRoots:Array<String> = [];
            if (withStd == true)
                for (cp in Context.getClassPath()) {
                    var p = cp == "" || !sys.FileSystem.exists(cp) ? null : sys.FileSystem.fullPath(cp);
                    if (p == null) continue;
                    if ((sys.FileSystem.exists(p + "/haxe/io/Bytes.hx") && sys.FileSystem.exists(p + "/StdTypes.hx"))
                        || haxe.io.Path.withoutDirectory(haxe.io.Path.removeTrailingSlashes(p)) == "neutral_std")
                        stdRoots.push(haxe.io.Path.addTrailingSlash(p));
                }
            function stdRootOf(f:String):Null<String> {
                for (r in stdRoots) if (StringTools.startsWith(f, r)) return r;
                return null;
            }
            function relOf(file:String):Null<String> {
                var f = sys.FileSystem.fullPath(file);
                if (f == null) return null;
                var stdRoot = stdRootOf(f);
                if (stdRoot != null) {
                    var rel = f.substr(stdRoot.length);
                    var top = rel.split("/")[0];
                    // the target's externs, and the compiler's own (macro) API;
                    // but a target's own std (`js/_std/haxe/io/Bytes.hx`) is Haxe code
                    if (["js", "cpp", "cs", "java", "jvm", "hl", "lua", "neko", "php", "python", "flash", "eval", "sys"].indexOf(top) >= 0
                        && rel.split("/")[1] != "_std")
                        return null;
                    if (top == "haxe" && rel.split("/")[1] == "macro") return null;
                    // JavaScript glue, untyped: haxecompat has its functions
                    if (rel == "js/_std/HxOverrides.hx") return null;
                    return only == null ? "std/" + rel : null;
                }
                if (!StringTools.startsWith(f, full)) return null;
                var rel = f.substr(full.length);
                for (part in rel.split("/").slice(0, -1))
                    if (StringTools.startsWith(part, ".") || SKIPPED_DIRS.indexOf(part) >= 0) return null;
                return only == null || rel == only ? rel : null;
            }
            var failures = new Map<String, String>();
            stdExterns = stdRoots;
            var mods = convertModules(types, null, f -> relOf(f) != null, failures);
            stdExterns = null;
            if (stdRoots.length > 0) {
                // only the std modules the program reaches through its imports
                var isStd = new Map<String, Bool>();
                for (t in types) {
                    var mf = moduleOf(t);
                    var f = sys.FileSystem.exists(mf.file) ? sys.FileSystem.fullPath(mf.file) : null;
                    if (f != null && stdRootOf(f) != null) isStd.set(mf.module, true);
                }
                var reached = new Map<String, Bool>();
                var work = [for (m in mods.keys()) if (!isStd.exists(m)) m];
                while (work.length > 0) {
                    var m = work.pop();
                    if (reached.exists(m) || !mods.exists(m)) continue;
                    reached.set(m, true);
                    for (d in (mods.get(m).moduleDecls : Array<Dynamic>))
                        if (d.kind == "xnkImport") work.push(d.importPath);
                }
                for (m in [for (k in mods.keys()) k]) if (!reached.exists(m)) mods.remove(m);
            }
            var relOfModule = new Map<String, String>();
            for (t in types) {
                var mf = moduleOf(t);
                var rel = relOf(mf.file);
                if (rel != null) relOfModule.set(mf.module, rel);
            }
            var rels = [for (m in relOfModule.keys()) relOfModule.get(m)];
            rels.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
            var failed:Array<String> = [];
            for (m in mods.keys()) {
                // a module's path is its name (`h2d.col.Point` is h2d/col/Point):
                // the same as its file's for most, and apart for the modules a
                // file holds besides (a `@:generic` class's instances) and for
                // a platform file (`System.js.hx` is module hxd.System)
                var dest = outDir + "/" + m.split(".").join("/") + ".xljs";
                sys.FileSystem.createDirectory(haxe.io.Path.directory(dest));
                sys.io.File.saveContent(dest, Json.stringify(mods.get(m)));
            }
            for (m in failures.keys()) {
                failed.push(relOfModule.get(m) + ": " + failures.get(m));
                Sys.stderr().writeString("FAIL " + failed[failed.length - 1] + "\n");
            }
            failed.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
            Sys.stderr().writeString(rels.length + " files: " + (rels.length - failed.length) + " converted, "
                                     + failed.length + " failed\n");
            for (f in failed) Sys.stderr().writeString("  " + f + "\n");
        });
    }

    static function moduleOf(t:ModuleType):{module:String, file:String} {
        var b:BaseType = switch (t) {
            case TClassDecl(c): c.get();
            case TEnumDecl(e): e.get();
            case TTypeDecl(d): d.get();
            case TAbstract(a): a.get();
        };
        return {module: b.module, file: Context.getPosInfos(b.pos).file};
    }

    static var stdExterns:Null<Array<String>> = null;

    static function convertModules(types:Array<ModuleType>, ?wantModule:String->Bool, ?wantFile:String->Bool,
                                   ?failures:Map<String, String>):Map<String, Dynamic> {
        var byModule = new Map<String, Array<ModuleType>>();
        var files = new Map<String, String>();
        // a structure literal is typed by its fields, not by the typedef it
        // was written for: it takes that typedef's name wherever one matches
        typedefShapes = new Map();
        for (t in types) switch (t) {
            case TTypeDecl(d):
                var dt = d.get();
                if (dt.params.length == 0) switch (Context.follow(dt.type)) {
                    case TAnonymous(a):
                        var key = shapeKey(a.get());
                        if (!typedefShapes.exists(key)) typedefShapes.set(key, dt.name);
                    default:
                }
            default:
        }
        for (t in types) {
            var mf = moduleOf(t);
            if (wantModule != null && !wantModule(mf.module)) continue;
            // an extern of Haxe's std (`Math`, `Array` on JavaScript) has no
            // Haxe body: each backend maps it itself
            if (stdExterns != null && Lambda.exists(stdExterns, r -> StringTools.startsWith(sys.FileSystem.fullPath(mf.file), r)))
                switch (t) {
                    case TClassDecl(c) if (c.get().isExtern): continue;
                    default:
                }
            if (wantFile != null && !wantFile(mf.file)) continue;
            if (!byModule.exists(mf.module)) byModule.set(mf.module, []);
            byModule.get(mf.module).push(t);
            files.set(mf.module, mf.file);
        }
        var out = new Map<String, Dynamic>();
        for (m in byModule.keys()) {
            shapes = new Map();
            temps = new Map();
            usedModules = new Map();
            extra = [];
            try {
                var decls:Array<Dynamic> = [];
                for (t in byModule.get(m)) {
                    switch (t) {
                        case TClassDecl(c): decls.push(classDecl(c.get()));
                        case TEnumDecl(e): decls.push(enumDecl(e.get()));
                        case TTypeDecl(d):
                            var td = typedefDecl(d.get());
                            if (td != null) decls.push(td);
                        default:
                    }
                }
                var imports:Array<Dynamic> = [];
                var used = [for (u in usedModules.keys()) if (u != m) u];
                used.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
                for (u in used) imports.push({kind: "xnkImport", importPath: u});
                out.set(m, {kind: "xnkFile", fileName: haxe.io.Path.withoutDirectory(files.get(m)),
                            sourceLang: "haxe", moduleDecls: imports.concat(extra).concat(decls)});
            } catch (e:Dynamic) {
                var st = haxe.CallStack.exceptionStack();
                var where = [for (c in st.slice(st.length - 14)) Std.string(c)].join(" < ");
                if (failures != null) failures.set(m, "converter crashed: " + Std.string(e) + " at " + where);
                else throw e;
            }
        }
        return out;
    }

    // =========================================================================
    // Builders
    // =========================================================================

    static function ident(n:String):Dynamic return {kind: "xnkIdentifier", identName: n};
    static function named(n:String):Dynamic return {kind: "xnkNamedType", typeName: n};
    static function block(s:Array<Dynamic>):Dynamic return {kind: "xnkBlockStmt", blockBody: s};
    static function ret(v:Dynamic):Dynamic return {kind: "xnkReturnStmt", returnExpr: v};
    static function asgn(l:Dynamic, r:Dynamic):Dynamic return {kind: "xnkAsgn", asgnLeft: l, asgnRight: r};
    static function member(e:Dynamic, n:String):Dynamic
        return {kind: "xnkMemberAccessExpr", memberExpr: e, memberName: n};
    static function call(c:Dynamic, args:Array<Dynamic>, ctor = false):Dynamic
        return {kind: "xnkCallExpr", callee: c, args: args, isConstructor: ctor};
    static function binary(op:String, l:Dynamic, r:Dynamic):Dynamic
        return {kind: "xnkBinaryExpr", binaryOp: op, binaryLeft: l, binaryRight: r};
    static function intLit(v:String):Dynamic return {kind: "xnkIntLit", literalValue: v};
    static function strLit(v:String):Dynamic return {kind: "xnkStringLit", literalValue: v};
    static function generic(n:String, args:Array<Dynamic>):Dynamic
        return {kind: "xnkGenericType", genericTypeName: n, genericBase: null, genericArgs: args};
    static function ifStmt(c:Dynamic, body:Dynamic, els:Dynamic):Dynamic
        return {kind: "xnkIfStmt", ifCondition: c, ifBody: body, elifBranches: [], elseBody: els};
    static function toInt(x:Dynamic):Dynamic return {kind: "xnkCastExpr", castExpr: x, castType: named("int")};
    /** The Float under `x`, `(cast x)` or `x` itself, else null. */
    static function floatUnder(x:TypedExpr):Null<TypedExpr> {
        return switch (x.expr) {
            case TParenthesis(i), TMeta(_, i), TCast(i, null): floatUnder(i);
            default: isFloat(x.t) ? x : null;
        }
    }

    static function isFloat(t:Type):Bool
        return switch (Context.followWithAbstracts(t)) { case TAbstract(a, _): a.get().name == "Float"; default: false; };
    static function unknown(what:String):Dynamic return {kind: "xnkUnknown", unknownData: what};

    // =========================================================================
    // Types
    // =========================================================================

    static function local(v:TVar):String {
        // the typer's own temporaries (`for` over an array, inlined calls)
        // are all named "`": each one is a distinct variable
        // (numbered per module: the typer's ids move with everything it read)
        // an abstract's methods take its underlying value as a parameter named
        // `this`, which every target language reads as a receiver instead
        // Two variables of one fn may share a name (the inliner puts a
        // callee's `b` beside the caller's): the second is `b2`, by its id
        if (v.name.length == 0 || v.name.charAt(0) == "`") {
            if (!temps.exists(v.id)) temps.set(v.id, "hx" + (Lambda.count(temps) + 1));
            return temps.get(v.id);
        }
        if (fnLocals.exists(v.id)) return fnLocals.get(v.id);
        var base = v.name == "this" ? "thisValue" : v.name;
        var name = base;
        var n = 2;
        while (fnNames.exists(name)) name = base + (n++);
        fnNames.set(name, true);
        fnLocals.set(v.id, name);
        return name;
    }

    /** Each fn's locals are named afresh. **/
    static function newFn() {
        fnLocals = new Map();
        fnNames = new Map();
        aliases = new Map();
    }

    /** The inliner's `_this` locals that stand for a place (`var _this =
     *  this.b`, then `_this.items.push(x)`): the place itself is read and
     *  written instead, as a reference would reach it. A copy in a local
     *  would take the writes and lose them, since a Tuck value is never
     *  shared (GAPS.md 1). */
    static var aliases:Map<Int, TypedExpr> = new Map();

    static function isPlace(e:TypedExpr):Bool {
        return switch (e.expr) {
            case TConst(TThis), TLocal(_): true;
            case TField(obj, FInstance(_, _, _) | FAnon(_) | FStatic(_, _)): isPlace(obj);
            case TParenthesis(i), TMeta(_, i): isPlace(i);
            default: false;
        }
    }

    static var fnLocals:Map<Int, String> = new Map();
    static var fnNames:Map<String, Bool> = new Map();

    static function typeOf(t:Type):Dynamic {
        switch (t) {
            case TAbstract(a, params):
                var at = a.get();
                switch (at.name) {
                    case "Int", "UInt": return named("int");
                    case "Float": return named("float64");
                    case "Bool": return named("bool");
                    case "Void": return named("void");
                    case "Null": return generic("Option", [typeOf(params[0])]);
                    case "Map", "IMap":
                        if (params.length == 2)
                            return {kind: "xnkMapType", keyType: typeOf(params[0]), valueType: typeOf(params[1])};
                    default:
                }
                // an abstract over a type is that type at run time: its
                // methods are already static calls taking `this`
                if (!at.meta.has(":coreType"))
                    return typeOf(haxe.macro.TypeTools.applyTypeParameters(at.type, at.params, params));
                return named(at.name);
            case TInst(c, params):
                var ct = c.get();
                switch (ct.name) {
                    case "String": return named("string");
                    case "Array": return generic("Array", [typeOf(params[0])]);
                    default:
                }
                if (ct.kind.match(KTypeParameter(_))) return named(ct.name);
                usedModules.set(ct.module, true);
                // a generic class's arguments are part of its type (`IMap<Int, Int>`)
                if (params.length > 0) return generic(ct.name, [for (p in params) typeOf(p)]);
                return named(ct.name);
            case TEnum(e, _):
                usedModules.set(e.get().module, true);
                return named(e.get().name);
            case TType(d, params):
                var dt = d.get();
                switch (Context.follow(t)) {
                    // a generic structure keeps its arguments (`Iterator<Xml>`)
                    case TAnonymous(_) if (params.length > 0): return generic(dt.name, [for (p in params) typeOf(p)]);
                    case TAnonymous(_): return named(dt.name);
                    default: return typeOf(Context.follow(t));
                }
            case TAnonymous(a): return named(shapeClass(a.get()));
            case TFun(args, r):
                return {kind: "xnkFuncType", funcParams: [for (a in args) typeOf(a.t)], funcReturnType: typeOf(r)};
            case TMono(m):
                var inner = m.get();
                return inner == null ? named("Any") : typeOf(inner);
            case TLazy(f): return typeOf(f());
            default: return named("Any");
        }
    }

    static var keying = 0;

    static function shapeKey(a:AnonType):String {
        var fields = a.fields.copy();
        fields.sort((x, y) -> x.name < y.name ? -1 : 1);
        // a structure inside one being keyed (it may hold the outer one): Haxe's spelling
        if (keying > 0) return [for (f in fields) f.name + ":" + haxe.macro.TypeTools.toString(f.type)].join(",");
        // by the types as converted: two Haxe spellings of one type (a
        // typedef, an abstract over it) are one shape
        keying++;
        try {
            var key = [for (f in fields) f.name + ":" + haxe.Json.stringify(typeOf(f.type))].join(",");
            keying--;
            return key;
        } catch (e:Dynamic) {
            keying--;
            throw e;
        }
    }

    /** A structure type (`{x:Int, y:Int}`): a data class, one per shape. */
    static function shapeClass(a:AnonType):String {
        var key = shapeKey(a);
        if (typedefShapes.exists(key)) return typedefShapes.get(key);
        if (shapes.exists(key)) return shapes.get(key);
        var name = "Shape" + (Lambda.count(shapes) + 1);
        shapes.set(key, name);
        extra.push(classNode(name, [], [for (f in a.fields) field(f.name, typeOf(f.type), null, false)], false));
        return name;
    }

    // =========================================================================
    // Declarations
    // =========================================================================

    static function field(name:String, t:Dynamic, init:Dynamic, isStatic:Bool, isFinal = false):Dynamic {
        return {kind: "xnkFieldDecl", fieldName: name, fieldType: t, fieldInitializer: init,
                fieldIsStatic: isStatic, fieldIsFinal: isFinal, fieldIsVolatile: false, fieldIsTransient: false,
                fieldIsPrivate: false, fieldIsProtected: false, fieldIsPublic: true};
    }

    static function classNode(name:String, bases:Array<Dynamic>, members:Array<Dynamic>, isInterface:Bool,
                              isAbstract = false):Dynamic {
        return {kind: isInterface ? "xnkInterfaceDecl" : "xnkClassDecl", typeNameDecl: name, baseTypes: bases,
                members: members, typeIsStatic: false, typeIsFinal: false, typeIsAbstract: isInterface || isAbstract,
                typeIsPrivate: false, typeIsProtected: false, typeIsPublic: true};
    }

    static function params(f:TFunc):Array<Dynamic> {
        return [for (a in f.args) {kind: "xnkParameter", paramName: local(a.v), paramType: typeOf(a.v.t),
                                   defaultValue: a.value == null ? null : expr(a.value)}];
    }

    static function method(cf:ClassField, isStatic:Bool, isInterface:Bool):Dynamic {
        newFn();
        var e = cf.expr();
        var ps:Array<Dynamic> = [];
        var rt:Dynamic = named("void");
        var body = block([]);
        switch (Context.follow(cf.type)) {
            case TFun(args, r):
                rt = typeOf(r);
                if (e == null) ps = [for (a in args) {kind: "xnkParameter", paramName: a.name, paramType: typeOf(a.t), defaultValue: null}];
            default:
        }
        if (e != null) switch (e.expr) {
            case TFunction(f):
                ps = params(f);
                body = blockOf(f.expr);
            default:
        }
        return {kind: "xnkMethodDecl", receiver: null, methodName: cf.name, mparams: ps, mreturnType: rt,
                mbody: body, methodGenericParams: [], methodIsAsync: false, methodIsStatic: isStatic,
                methodIsAbstract: isInterface || e == null, methodIsFinal: false, methodIsPrivate: false,
                methodIsProtected: false, methodIsPublic: true};
    }

    static function classDecl(c:ClassType):Dynamic {
        var members:Array<Dynamic> = [];
        for (cf in c.fields.get()) {
            switch (cf.kind) {
                case FVar(_, _):
                    var e = cf.expr();
                    members.push(field(cf.name, typeOf(cf.type), e == null ? null : expr(e), false));
                case FMethod(_):
                    members.push(method(cf, false, c.isInterface));
            }
        }
        for (cf in c.statics.get()) {
            switch (cf.kind) {
                case FVar(read, _):
                    // `static inline var` is a constant: the typer has
                    // already put its value at every read
                    var e = cf.expr();
                    members.push(field(cf.name, typeOf(cf.type), e == null ? null : expr(e), true,
                                       cf.isFinal || read.match(AccInline)));
                case FMethod(_):
                    members.push(method(cf, true, false));
            }
        }
        if (c.constructor != null) members.push(constructor(c.constructor.get()));
        var bases:Array<Dynamic> = [];
        // a base's module is imported like any type the class names
        if (c.superClass != null) {
            bases.push(named(c.superClass.t.get().name));
            usedModules.set(c.superClass.t.get().module, true);
        }
        for (i in c.interfaces) {
            bases.push(named(i.t.get().name));
            usedModules.set(i.t.get().module, true);
        }
        return classNode(c.name, bases, members, c.isInterface, c.isAbstract);
    }

    /** `new(...)`: a `super(...)` in it is its base call. */
    static function constructor(cf:ClassField):Dynamic {
        newFn();
        var ps:Array<Dynamic> = [];
        var inits:Array<Dynamic> = [];
        var body:Array<Dynamic> = [];
        var e = cf.expr();
        if (e != null) switch (e.expr) {
            case TFunction(f):
                ps = params(f);
                for (s in statementsOf(f.expr)) {
                    switch (s.expr) {
                        case TCall({expr: TConst(TSuper)}, args):
                            inits.push({kind: "xnkBaseCall", arguments: [for (a in args) expr(a)]});
                        default:
                            body = body.concat(stmt(s));
                    }
                }
            default:
        }
        return {kind: "xnkConstructorDecl", constructorParams: ps, constructorInitializers: inits,
                constructorBody: block(body), constructorIsPrivate: false, constructorIsProtected: false,
                constructorIsPublic: true};
    }

    static function enumDecl(e:EnumType):Dynamic {
        var hasArgs = false;
        for (n in e.names) switch (e.constructs.get(n).type) {
            case TFun(_, _): hasArgs = true;
            default:
        }
        if (!hasArgs) {
            return {kind: "xnkEnumDecl", enumName: e.name,
                    enumMembers: [for (n in e.names) {kind: "xnkEnumMember", enumMemberName: n, enumMemberValue: null,
                                                      enumMemberArgs: []}],
                    enumBody: [], enumIsPrivate: false, enumIsProtected: false, enumIsPublic: true};
        }
        var variants:Array<Dynamic> = [];
        for (n in e.names) {
            var fields:Array<Dynamic> = [];
            switch (e.constructs.get(n).type) {
                case TFun(args, _):
                    for (a in args) fields.push(field(a.name, typeOf(a.t), null, false));
                default:
            }
            variants.push({kind: "xnkSumVariant", variantName: n, variantFields: fields, variantIsTuple: false});
        }
        return {kind: "xnkSumTypeDecl", sumName: e.name, sumGenericParams: [], sumVariants: variants,
                sumIsPublic: true};
    }

    static function typedefDecl(d:DefType):Dynamic {
        switch (Context.follow(d.type)) {
            case TAnonymous(a):
                var af = a.get();
                return classNode(d.name, [], [for (f in af.fields) field(f.name, typeOf(f.type), null, false)], false);
            default:
                return {kind: "xnkTypeAlias", aliasName: d.name, aliasGenericParams: [], aliasTarget: typeOf(d.type)};
        }
    }

    // =========================================================================
    // Statements; a value handed to a sink
    // =========================================================================

    static function statementsOf(e:TypedExpr):Array<TypedExpr> {
        if (e == null) return [];
        return switch (e.expr) {
            case TBlock(el): el;
            case TMeta(_, inner): statementsOf(inner);
            default: [e];
        }
    }

    static function blockOf(e:TypedExpr):Dynamic {
        var out:Array<Dynamic> = [];
        for (s in statementsOf(e)) out = out.concat(stmt(s));
        return block(out);
    }

    static function isSimple(e:TypedExpr):Bool {
        return switch (e.expr) {
            case TBlock(el): el.length == 1 && isSimple(el[0]);
            case TIf(_, a, b): b != null && isSimple(a) && isSimple(b);
            case TSwitch(_, _, _), TTry(_, _), TWhile(_, _, _), TFor(_, _, _), TReturn(_), TThrow(_): false;
            case TParenthesis(i), TMeta(_, i): isSimple(i);
            default: true;
        }
    }

    static function single(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TBlock([one]): single(one);
            case TParenthesis(i), TMeta(_, i): single(i);
            default: e;
        }
    }

    /** The statements that compute `e` and hand its value to `sink`. */
    static function valueStmts(e:TypedExpr, sink:Dynamic->Dynamic):Array<Dynamic> {
        switch (e.expr) {
            case TIf(c, a, b) if (b != null && (!isSimple(e) || enumTest(c) != null)):
                var t = enumTest(c);
                if (t != null) return [enumIf(t, a, b, x -> block(valueBlock(x, sink)))];
                return [ifStmt(expr(c), block(valueBlock(a, sink)), block(valueBlock(b, sink)))];
            case TSwitch(_, _, _): return [switchStmt(e, sink)];
            case TBlock(el) if (el.length != 1):
                return valueBlock(e, sink);
            case TParenthesis(i), TMeta(_, i): return valueStmts(i, sink);
            case TReturn(_), TThrow(_), TBreak, TContinue: return stmt(e);
            default: return [sink(expr(e))];
        }
    }

    static function valueBlock(e:TypedExpr, sink:Dynamic->Dynamic):Array<Dynamic> {
        var ss = statementsOf(e);
        var out:Array<Dynamic> = [];
        for (i in 0...ss.length) out = out.concat(i == ss.length - 1 ? valueStmts(ss[i], sink) : stmt(ss[i]));
        return out;
    }

    static function stmt(e:TypedExpr):Array<Dynamic> {
        switch (e.expr) {
            case TBlock(el):
                var out:Array<Dynamic> = [];
                var i = 0;
                while (i < el.length) {
                    var kv = i + 1 < el.length ? keyValueLoop(el[i], el[i + 1]) : null;
                    if (kv != null) {
                        out.push(kv);
                        i += 2;
                        continue;
                    }
                    out = out.concat(stmt(el[i]));
                    i++;
                }
                return [block(out)];
            case TVar(v, init) if (v.name == "_this" && init != null && isPlace(init)):
                aliases.set(v.id, init);
                return [];
            case TVar(v, init):
                if (init != null && !isSimple(init)) {
                    var decl:Dynamic = {kind: "xnkVarDecl", declName: local(v), declType: typeOf(v.t), initializer: null};
                    var out:Array<Dynamic> = [decl];
                    return out.concat(valueStmts(init, x -> asgn(ident(local(v)), x)));
                }
                return [{kind: "xnkVarDecl", declName: local(v), declType: typeOf(v.t),
                         initializer: init == null ? null : expr(init)}];
            case TIf(c, a, b):
                var t = enumTest(c);
                if (t != null) return [enumIf(t, a, b, blockOf)];
                return [ifStmt(expr(c), blockOf(a), b == null ? null : blockOf(b))];
            case TWhile(c, body, normal):
                if (normal) return [{kind: "xnkWhileStmt", whileCondition: expr(c), whileBody: blockOf(body)}];
                return [{kind: "xnkDoWhileStmt", whileCondition: expr(c), whileBody: blockOf(body)}];
            case TFor(v, it, body):
                return [{kind: "xnkForeachStmt", foreachVar: ident(local(v)), foreachIter: iterOf(it),
                         foreachBody: blockOf(body)}];
            case TSwitch(_, _, _): return [switchStmt(e, null)];
            case TReturn(v):
                // `return switch ...` / `return if ...`: each arm returns
                if (v == null) return [ret(null)];
                return valueStmts(v, x -> ret(x));
            case TBreak: return [{kind: "xnkBreakStmt", label: null}];
            case TContinue: return [{kind: "xnkContinueStmt", label: null}];
            case TThrow(v): return [{kind: "xnkThrowStmt", throwExpr: expr(v)}];
            case TTry(body, catches):
                return [{kind: "xnkTryStmt", tryBody: blockOf(body),
                         catchClauses: [for (c in catches) {kind: "xnkCatchStmt", catchType: typeOf(c.v.t),
                                                             catchVar: local(c.v), catchBody: blockOf(c.expr)}],
                         finallyClause: null}];
            case TBinop(OpAssign, l, r) if (!isSimple(r)):
                var target = expr(l);
                return valueStmts(r, x -> asgn(target, x));
            case TMeta(_, inner), TParenthesis(inner): return stmt(inner);
            default: return [expr(e)];
        }
    }

    /** `for (k => v in m)`, which Haxe types as a loop over
     *  `m.keyValueIterator()`'s `hasNext` and `next`: a foreach of the pair
     *  over `m` itself (a map's keys and values, an array's indices and
     *  elements). Null when `decl` and `loop` are anything else. */
    static function keyValueLoop(decl:TypedExpr, loop:TypedExpr):Dynamic {
        var it:TVar = null;
        var coll:TypedExpr = null;
        switch (decl.expr) {
            case TVar(v, init) if (init != null):
                switch (stripMeta(init).expr) {
                    case TCall(f, []):
                        switch (stripMeta(f).expr) {
                            case TField(obj, fa) if (fieldName(fa) == "keyValueIterator"):
                                it = v;
                                coll = obj;
                            default:
                        }
                    case TNew(c, _, [arr]) if (c.get().name == "ArrayKeyValueIterator"):
                        // an Array's `keyValueIterator()`, inlined
                        it = v;
                        coll = arr;
                    default:
                }
            default:
        }
        if (it == null) return null;
        var body:Array<TypedExpr> = switch (loop.expr) {
            case TWhile(_, b, true): statementsOf(b);
            default: null;
        }
        if (body == null || body.length < 3) return null;
        var pair:TVar = switch (body[0].expr) {
            case TVar(v, _): v;
            default: null;
        }
        if (pair == null) return null;
        function part(e:TypedExpr, name:String):TVar {
            return switch (e.expr) {
                case TVar(v, init) if (init != null):
                    switch (stripMeta(init).expr) {
                        case TField(o, fa) if (fieldName(fa) == name):
                            switch (stripMeta(o).expr) {
                                case TLocal(p) if (p.id == pair.id): v;
                                default: null;
                            }
                        default: null;
                    }
                default: null;
            }
        }
        var k = part(body[1], "key");
        var v = part(body[2], "value");
        if (k == null || v == null) return null;
        var rest:Array<Dynamic> = [];
        for (s in body.slice(3)) rest = rest.concat(stmt(s));
        return {kind: "xnkForeachStmt",
                foreachVar: {kind: "xnkTupleExpr", elements: [ident(local(k)), ident(local(v))]},
                foreachIter: expr(coll), foreachBody: block(rest)};
    }

    static function fieldName(fa:FieldAccess):String {
        return switch (fa) {
            case FInstance(_, _, cf), FStatic(_, cf), FAnon(cf), FClosure(_, cf): cf.get().name;
            case FDynamic(s): s;
            case FEnum(_, ef): ef.name;
        }
    }

    /** `0...n`: the range to n - 1; an array or anything else as it is. */
    static function iterOf(it:TypedExpr):Dynamic {
        switch (it.expr) {
            case TBinop(OpInterval, a, b): return binary("range", expr(a), binary("sub", expr(b), intLit("1")));
            case TNew(c, _, [a, b]) if (c.get().name == "IntIterator"):
                return binary("range", expr(a), binary("sub", expr(b), intLit("1")));
            case TParenthesis(i), TMeta(_, i): return iterOf(i);
            default: return expr(it);
        }
    }

    /** A `switch`: a match. Over an enum, which Haxe types as a switch on the
     *  constructor's index with its arguments read in the case, the case is
     *  a variant pattern binding those arguments. */
    static function switchStmt(e:TypedExpr, sink:Dynamic->Dynamic):Dynamic {
        var body = (x:TypedExpr) -> sink == null ? blockOf(x) : block(valueBlock(x, sink));
        switch (e.expr) {
            case TSwitch(subj, cases, edef):
                var en:EnumType = null;
                var target = subj;
                switch (stripMeta(subj).expr) {
                    case TEnumIndex(x):
                        target = x;
                        switch (Context.follow(x.t)) {
                            case TEnum(r, _): en = r.get();
                            default:
                        }
                    default:
                }
                var arms:Array<Dynamic> = [];
                for (c in cases) {
                    var alts:Array<Dynamic> = [];
                    var caseBody = c.expr;
                    for (v in c.values) {
                        if (en != null) {
                            var idx = switch (stripMeta(v).expr) { case TConst(TInt(i)): i; default: -1; };
                            var arm = variantArm(en, idx, caseBody);
                            caseBody = arm.rest;
                            alts.push(arm.pat);
                        } else {
                            alts.push(expr(v));
                        }
                    }
                    var pat:Dynamic = alts.length == 1 ? alts[0] : {kind: "xnkOrPattern", orAlternatives: alts};
                    arms.push({kind: "xnkMatchArm", armPattern: pat, armGuard: null, armBody: body(caseBody)});
                }
                if (edef != null) arms.push({kind: "xnkMatchArm", armPattern: {kind: "xnkWildcardPattern"},
                                             armGuard: null, armBody: body(edef)});
                return {kind: "xnkMatchStmt", matchSubject: expr(target), matchArms: arms};
            default:
                return unknown("switch");
        }
    }

    /** The pattern for constructor `idx` of `en`: the case's leading `var x =
     *  <argument i>`s are its bindings, and the rest of the case its body. */
    static function variantArm(en:EnumType, idx:Int, body:TypedExpr):{pat:Dynamic, rest:TypedExpr} {
        var name = idx >= 0 && idx < en.names.length ? en.names[idx] : "?";
        var ctor = en.constructs.get(name);
        var nargs = ctor == null ? 0 : switch (ctor.type) { case TFun(a, _): a.length; default: 0; };
        var subs:Array<Dynamic> = [for (_ in 0...nargs) {kind: "xnkWildcardPattern"}];
        var rest:Array<TypedExpr> = [];
        var leading = true;
        for (s in statementsOf(body)) {
            switch (s.expr) {
                case TVar(bv, {expr: TEnumParameter(_, _, i)}) if (leading && i < nargs):
                    subs[i] = {kind: "xnkBindingPattern", bindName: local(bv), bindSubpattern: null};
                default:
                    leading = false;
                    rest.push(s);
            }
        }
        var pat = {kind: "xnkVariantPattern", patTypeName: en.name, patVariantName: name,
                   patPositional: nargs > 0 ? subs : [], patNamed: [], patHasRest: false};
        return {pat: pat, rest: {expr: TBlock(rest), t: body.t, pos: body.pos}};
    }

    /** `x.index == k` on an enum value: how Haxe types a switch of one
     *  constructor, and `x.match(Foo(_))`. */
    static function enumTest(c:TypedExpr):{x:TypedExpr, en:EnumType, idx:Int} {
        switch (stripMeta(c).expr) {
            case TBinop(OpEq, a, b):
                var ia = stripMeta(a), ib = stripMeta(b);
                switch [ia.expr, ib.expr] {
                    case [TEnumIndex(x), TConst(TInt(k))], [TConst(TInt(k)), TEnumIndex(x)]:
                        switch (Context.follow(x.t)) {
                            case TEnum(r, _): return {x: x, en: r.get(), idx: k};
                            default:
                        }
                    default:
                }
            default:
        }
        return null;
    }

    /** `if (x.index == k) a else b`: a match of that constructor, else `b`. */
    static function enumIf(t:{x:TypedExpr, en:EnumType, idx:Int}, a:TypedExpr, b:TypedExpr,
                           body:TypedExpr->Dynamic):Dynamic {
        var arm = variantArm(t.en, t.idx, a);
        var arms:Array<Dynamic> = [{kind: "xnkMatchArm", armPattern: arm.pat, armGuard: null, armBody: body(arm.rest)}];
        arms.push({kind: "xnkMatchArm", armPattern: {kind: "xnkWildcardPattern"}, armGuard: null,
                   armBody: b == null ? block([]) : body(b)});
        return {kind: "xnkMatchStmt", matchSubject: expr(t.x), matchArms: arms};
    }

    static function stripMeta(e:TypedExpr):TypedExpr {
        return switch (e.expr) {
            case TMeta(_, i), TParenthesis(i): stripMeta(i);
            default: e;
        }
    }

    // =========================================================================
    // Expressions
    // =========================================================================

    static function binop(op:Binop):String {
        return switch (op) {
            case OpAdd: "add"; case OpSub: "sub"; case OpMult: "mul"; case OpDiv: "div"; case OpMod: "mod";
            case OpEq: "eq"; case OpNotEq: "neq"; case OpLt: "lt"; case OpLte: "le"; case OpGt: "gt";
            case OpGte: "ge"; case OpBoolAnd: "and"; case OpBoolOr: "or"; case OpAnd: "bitand";
            case OpOr: "bitor"; case OpXor: "bitxor"; case OpShl: "shl"; case OpShr: "shr"; case OpUShr: "shru";
            case OpNullCoal: "nullcoalesce";
            default: null;
        }
    }

    static function expr(e:TypedExpr):Dynamic {
        switch (e.expr) {
            case TConst(c):
                return switch (c) {
                    case TInt(i): intLit(Std.string(i));
                    case TFloat(s): {kind: "xnkFloatLit", literalValue: s.indexOf(".") >= 0 || s.toLowerCase().indexOf("e") >= 0 ? s : s + ".0"};
                    case TString(s): strLit(s);
                    case TBool(b): {kind: "xnkBoolLit", boolValue: b};
                    case TNull: {kind: "xnkNilLit"};
                    case TThis: {kind: "xnkThisExpr"};
                    case TSuper: {kind: "xnkBaseExpr"};
                };
            case TLocal(v) if (aliases.exists(v.id)): return expr(aliases.get(v.id));
            case TLocal(v): return ident(local(v));
            case TIdent(s): return ident(s);
            case TParenthesis(i), TMeta(_, i): return expr(i);
            case TCast(i, _): return expr(i);
            case TTypeExpr(m): return ident(moduleTypeName(m));
            case TArray(a, i): return {kind: "xnkIndexExpr", indexExpr: expr(a), indexArgs: [expr(i)]};
            case TArrayDecl(el): return {kind: "xnkSequenceLiteral", elements: [for (x in el) expr(x)], collectionType: null};
            case TObjectDecl(fields):
                var t = typeOf(e.t);
                return call(t, [for (f in fields) {kind: "xnkArgument", argName: f.name, argValue: expr(f.expr)}], true);
            case TBinop(OpAssign, l, r): return asgn(expr(l), expr(r));
            case TBinop(OpAssignOp(op), l, r): return binary(binop(op) + "a", expr(l), expr(r));
            case TBinop(OpInterval, a, b): return binary("range", expr(a), binary("sub", expr(b), intLit("1")));
            case TBinop(OpOr, l, {expr: TConst(TInt(0))}) if (floatUnder(l) != null):
                // `Std.int(x)` as the JS target inlines it, `(cast x) | 0`:
                // truncation
                return toInt(expr(floatUnder(l)));
            case TBinop(op, l, r):
                var o = binop(op);
                return o == null ? unknown(Std.string(op)) : binary(o, expr(l), expr(r));
            case TUnop(op, post, x):
                var o = switch (op) {
                    case OpIncrement: post ? "postinc" : "preinc";
                    case OpDecrement: post ? "postdec" : "predec";
                    case OpNot: "not"; case OpNeg: "neg"; case OpNegBits: "bitnot";
                    default: null;
                };
                return o == null ? unknown("unop") : {kind: "xnkUnaryExpr", unaryOp: o, unaryOperand: expr(x)};
            case TField(obj, fa): return fieldExpr(obj, fa);
            case TCall(f, args): return callExpr(f, args, e);
            case TNew(c, params, args) if (MAP_IMPLS.indexOf(c.get().name) >= 0):
                // `new Map<K, V>()` (its abstract's multiType constructor, or
                // the map class it picks): an empty map of the expression's type
                return call(typeOf(e.t), [], true);
            case TNew(c, params, args):
                var ct = c.get();
                var t = (ct.name == "Array" || (ct.name == "List" && ct.pack.join(".") == "haxe.ds"))
                    ? generic(ct.name, [for (p in params) typeOf(p)]) : named(ct.name);
                return call(t, [for (a in args) expr(a)], true);
            case TFunction(f):
                return {kind: "xnkLambdaExpr", lambdaParams: params(f), lambdaReturnType: typeOf(f.t),
                        lambdaBody: blockOf(f.expr)};
            case TIf(c, a, b) if (b != null && isSimple(a) && isSimple(b)):
                return {kind: "xnkExternal_Ternary", extTernaryCondition: expr(c),
                        extTernaryThen: expr(single(a)), extTernaryElse: expr(single(b))};
            case TBlock([one]): return expr(one);
            case TEnumIndex(x): return call(member(expr(x), "index"), []);
            case TBlock(_), TVar(_, _), TIf(_, _, _), TWhile(_, _, _), TFor(_, _, _), TSwitch(_, _, _),
                 TReturn(_), TBreak, TContinue, TThrow(_), TTry(_, _):
                // a statement where a value is read: its statements as a block
                var ss = stmt(e);
                return ss.length == 1 ? ss[0] : block(ss);
            default:
                // a kind neither reading handles (an enum argument read outside
                // a switch's bindings): named, never bounced back to `stmt`
                return unknown(Std.string(e.expr).split("(")[0]);
        }
    }

    static function moduleTypeName(m:ModuleType):String {
        switch (m) {
            case TClassDecl(c): usedModules.set(c.get().module, true);
            case TEnumDecl(e): usedModules.set(e.get().module, true);
            default:
        }
        return switch (m) {
            case TClassDecl(c): c.get().name;
            case TEnumDecl(e): e.get().name;
            case TTypeDecl(t): t.get().name;
            case TAbstract(a): a.get().name;
        };
    }

    static function fieldExpr(obj:TypedExpr, fa:FieldAccess):Dynamic {
        switch (fa) {
            case FInstance(c, _, cf) if (cf.get().name == "b" && c.get().name == "Bytes" && c.get().pack.join(".") == "haxe.io"):
                // a js program's view of its Bytes (a Uint8Array): the bytes
                return expr(obj);
            case FInstance(c, _, cf) if (isPendingExtern(c.get()) && cf.get().kind.match(FVar(_, _))):
                return typedAs(member(expr(obj), cf.get().name), cf.get().type);
            case FInstance(_, _, cf), FClosure(_, cf): return member(expr(obj), cf.get().name);
            case FStatic(c, cf):
                usedModules.set(c.get().module, true);
                return member(ident(c.get().name), cf.get().name);
            case FAnon(cf): return member(expr(obj), cf.get().name);
            case FDynamic(s): return member(expr(obj), s);
            case FEnum(en, ef):
                usedModules.set(en.get().module, true);
                return member(ident(en.get().name), ef.name);
        }
    }

    /** `trace(x)`: "File.hx:line: x" **/
    static function traceCall(x:Dynamic, whole:TypedExpr):Dynamic {
        var info = Context.getPosInfos(whole.pos);
        var file = haxe.io.Path.withoutDirectory(info.file);
        var lineNo = sys.io.File.getContent(info.file).substr(0, info.min).split("\n").length;
        return call(ident("println"), [binary("add", strLit(file + ":" + lineNo + ": "), x)]);
    }

    static function callExpr(f:TypedExpr, args:Array<TypedExpr>, whole:TypedExpr):Dynamic {
        var xs = [for (a in args) expr(a)];
        switch (stripMeta(f).expr) {
            case TField(_, FInstance(c, _, _) | FStatic(c, _)) if (isPendingExtern(c.get())):
                return typedAs(call(expr(f), xs), whole.t);
            case TField(_, FStatic(c, cf)):
                var cn = c.get().name;
                var fn = cf.get().name;
                if (cn == "Std" && fn == "int" && xs.length == 1) return toInt(xs[0]);
                // `Std.string(x)` is what `"" + x` gives
                if (cn == "Std" && fn == "string" && xs.length == 1) return binary("add", strLit(""), xs[0]);
                if (cn == "Sys" && (fn == "println" || fn == "print")) return call(ident(fn == "println" ? "println" : "print"), xs);
                if (cn == "Log" && fn == "trace") return traceCall(xs[0], whole);
            case TIdent("`trace") if (xs.length >= 1):
                // the js target's `trace(x)`: the same "File.hx:line: x"
                return traceCall(xs[0], whole);
            case TConst(TSuper):
                return {kind: "xnkBaseCall", arguments: xs};
            default:
        }
        return call(expr(f), xs);
    }
}
