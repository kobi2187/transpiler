/**
 * D source -> canonical XLang JSON (the schema in src/core/xlangtypes.nim).
 *
 * Reads D with libdparse (fetch-libdparse.sh) and writes XLang itself; the
 * JSON-dialect converter it once fed is retired. libdparse is a syntax tree,
 * so types are what the source writes; `auto` locals are left to the
 * backend's inference, as Crystal's and Nim's are.
 *
 * Usage (src/parsers/README.md):
 *   d_to_xlang FILE.d          its XLang on stdout
 *   d_to_xlang DIR [OUTDIR]    every .d file under DIR, to OUTDIR/REL.xljs
 *
 * What the schema has no node for is lowered here into core kinds:
 * `foreach_reverse` into a counting loop, `case a: .. case b:` into a range
 * pattern, a struct literal `Point(3, 4)` into a construction by field
 * name, `writeln(a, b)` into one printed concatenation. What is not
 * translated is an xnkUnknown naming the construct.
 */
module d_to_xlang;

import std.algorithm : map, canFind, endsWith, startsWith, sort;
import std.array : array, join, replace, split;
import std.conv : to, ConvException;
import std.file : readText, dirEntries, SpanMode, exists, isDir, isFile, mkdirRecurse, write;
import std.json;
import std.path : absolutePath, baseName, buildPath, dirName, relativePath, setExtension, pathSplitter;
import std.stdio : stderr, writeln;
import std.string : strip;

import dparse.ast;
import dparse.lexer;
import dparse.parser;
import dparse.rollback_allocator;

alias J = JSONValue;

// =============================================================================
// Builders
// =============================================================================

J nul() { return J(null); }
J arr(J[] xs) { return J(xs); }

J node(string kind) {
    J j = J.emptyObject;
    j["kind"] = kind;
    return j;
}

J ident(string n) { auto j = node("xnkIdentifier"); j["identName"] = n; return j; }
J named(string n) { auto j = node("xnkNamedType"); j["typeName"] = n; return j; }
J block(J[] ss) { auto j = node("xnkBlockStmt"); j["blockBody"] = arr(ss); return j; }
J intLit(string v) { auto j = node("xnkIntLit"); j["literalValue"] = v; return j; }
J strLit(string v) { auto j = node("xnkStringLit"); j["literalValue"] = v; return j; }
J unknown(string what) { auto j = node("xnkUnknown"); j["unknownData"] = what; return j; }

J binary(string op, J l, J r) {
    auto j = node("xnkBinaryExpr");
    j["binaryOp"] = op;
    j["binaryLeft"] = l;
    j["binaryRight"] = r;
    return j;
}

J unary(string op, J x) {
    auto j = node("xnkUnaryExpr");
    j["unaryOp"] = op;
    j["unaryOperand"] = x;
    return j;
}

J member(J e, string n) {
    auto j = node("xnkMemberAccessExpr");
    j["memberExpr"] = e;
    j["memberName"] = n;
    return j;
}

J call(J callee, J[] args, bool ctor = false) {
    auto j = node("xnkCallExpr");
    j["callee"] = callee;
    j["args"] = arr(args);
    j["isConstructor"] = ctor;
    return j;
}

J namedArg(string name, J v) {
    auto j = node("xnkArgument");
    j["argName"] = name;
    j["argValue"] = v;
    return j;
}

J asgn(J l, J r) { auto j = node("xnkAsgn"); j["asgnLeft"] = l; j["asgnRight"] = r; return j; }

J varDecl(string name, J type, J init, bool immutable_ = false) {
    auto j = node(immutable_ ? "xnkLetDecl" : "xnkVarDecl");
    j["declName"] = name;
    j["declType"] = type;
    j["initializer"] = init;
    return j;
}

J ifStmt(J cond, J body, J els) {
    auto j = node("xnkIfStmt");
    j["ifCondition"] = cond;
    j["ifBody"] = body;
    j["elifBranches"] = arr([]);
    j["elseBody"] = els;
    return j;
}

J extFor(J init, J cond, J incr, J body) {
    auto j = node("xnkExternal_ForStmt");
    j["extForInit"] = init;
    j["extForCond"] = cond;
    j["extForIncrement"] = incr;
    j["extForBody"] = body;
    return j;
}

// =============================================================================
// Literals
// =============================================================================

/// The value a string literal's token spells: quotes, escapes and suffix
/// removed. libdparse keeps the source text of the token.
string decodeString(string t) {
    if (t.length > 0 && (t[$ - 1] == 'c' || t[$ - 1] == 'w' || t[$ - 1] == 'd')) t = t[0 .. $ - 1];
    if (t.startsWith("r\"")) return t[2 .. $ - 1];
    if (t.startsWith("`")) return t[1 .. $ - 1];
    if (t.startsWith("q{")) return t[2 .. $ - 1];
    if (t.length >= 2 && (t[0] == '"' || t[0] == '\'')) t = t[1 .. $ - 1];
    string o;
    for (size_t i = 0; i < t.length; i++) {
        char c = t[i];
        if (c != '\\' || i + 1 >= t.length) { o ~= c; continue; }
        char e = t[++i];
        switch (e) {
            case 'n': o ~= '\n'; break;
            case 't': o ~= '\t'; break;
            case 'r': o ~= '\r'; break;
            case '0': o ~= '\0'; break;
            case 'a': o ~= '\a'; break;
            case 'b': o ~= '\b'; break;
            case 'f': o ~= '\f'; break;
            case 'v': o ~= '\v'; break;
            case 'x':
                if (i + 2 < t.length) {
                    o ~= cast(char) to!int(t[i + 1 .. i + 3], 16);
                    i += 2;
                }
                break;
            case 'u', 'U': {
                size_t n = e == 'u' ? 4 : 8;
                if (i + n < t.length) {
                    import std.utf : encode;
                    char[4] buf;
                    auto len = encode(buf, cast(dchar) to!uint(t[i + 1 .. i + 1 + n], 16));
                    o ~= buf[0 .. len];
                    i += n;
                }
                break;
            }
            default: o ~= e;
        }
    }
    return o;
}

/// An integer literal's decimal value: `1_000`, `0x1F`, `0b101`, `10L`,
/// `5u` all become plain digits.
string decodeInt(string t) {
    t = t.replace("_", "");
    while (t.length > 0 && (t[$ - 1] == 'L' || t[$ - 1] == 'u' || t[$ - 1] == 'U')) t = t[0 .. $ - 1];
    try {
        if (t.startsWith("0x") || t.startsWith("0X")) return to!string(to!ulong(t[2 .. $], 16));
        if (t.startsWith("0b") || t.startsWith("0B")) return to!string(to!ulong(t[2 .. $], 2));
        return to!string(to!ulong(t));
    } catch (ConvException) {
        return t;
    }
}

string decodeFloat(string t) {
    t = t.replace("_", "");
    while (t.length > 0 && (t[$ - 1] == 'f' || t[$ - 1] == 'F' || t[$ - 1] == 'L' || t[$ - 1] == 'i'))
        t = t[0 .. $ - 1];
    if (t.endsWith(".")) t ~= "0";
    if (t.startsWith(".")) t = "0" ~ t;
    return t;
}

// =============================================================================
// Operators
// =============================================================================

string binop(string op) {
    switch (op) {
        case "+": return "add";
        case "-": return "sub";
        case "*": return "mul";
        case "/": return "div";
        case "%": return "mod";
        case "~": return "concat";
        case "^^": return "pow";
        case "<<": return "shl";
        case ">>": return "shr";
        case ">>>": return "shru";
        case "&": return "bitand";
        case "|": return "bitor";
        case "^": return "bitxor";
        case "==": return "eq";
        case "!=": return "neq";
        case "<": return "lt";
        case "<=": return "le";
        case ">": return "gt";
        case ">=": return "ge";
        case "&&": return "and";
        case "||": return "or";
        default: return null;
    }
}

string assignop(string op) {
    if (op == "=") return "";
    auto b = binop(op[0 .. $ - 1]);
    return b is null ? null : b ~ "a";
}

// =============================================================================
// The converter
// =============================================================================

enum Prot { pub, prot, priv }

final class Converter {
    string fileName;
    /// each struct's field names, in order: a struct literal `Point(3, 4)`
    /// with no constructor sets them positionally
    string[][string] structFields;
    bool[string] structHasCtor;
    bool[string] enumNames;
    int temps;
    /// the arrays being indexed, innermost last: what `$` is the length of
    J[] indexed;

    this(string fileName) { this.fileName = fileName; }

    string temp(string base) { return "__" ~ base ~ to!string(++temps); }

    // --- types ---------------------------------------------------------------

    J type(const Type t) {
        if (t is null) return nul();
        J base = type2(t.type2);
        foreach (s; t.typeSuffixes) {
            if (s.star != tok!"") {
                auto p = node("xnkPointerType");
                p["referentType"] = base;
                base = p;
            } else if (s.array && s.type !is null) {
                // `V[K]`: an associative array
                auto m = node("xnkMapType");
                m["keyType"] = type(s.type);
                m["valueType"] = base;
                base = m;
            } else if (s.array) {
                auto a = node("xnkArrayType");
                a["elementType"] = base;
                a["arraySize"] = s.low !is null ? expr(s.low) : nul();
                base = a;
            } else if (s.delegateOrFunction != tok!"") {
                auto f = node("xnkFuncType");
                J[] ps;
                if (s.parameters !is null)
                    foreach (p; s.parameters.parameters) ps ~= type(p.type);
                f["funcParams"] = arr(ps);
                f["funcReturnType"] = base;
                base = f;
            }
        }
        return base;
    }

    J type2(const Type2 t) {
        if (t is null) return named("auto");
        if (t.builtinType != tok!"") return named(str(t.builtinType));
        if (t.typeIdentifierPart !is null) return typePart(t.typeIdentifierPart);
        if (t.type !is null) return type(t.type);   // const(T), immutable(T)
        return unknown("type");
    }

    J typePart(const TypeIdentifierPart p) {
        string name;
        const(TemplateArguments)* targs;
        auto iot = p.identifierOrTemplateInstance;
        if (iot.templateInstance !is null) {
            name = iot.templateInstance.identifier.text;
            targs = &iot.templateInstance.templateArguments;
        } else {
            name = iot.identifier.text;
        }
        if (p.typeIdentifierPart !is null) {
            // a qualified name: `std.typecons.Tuple`, kept by its last part
            return typePart(p.typeIdentifierPart);
        }
        if (targs !is null && *targs !is null) {
            auto g = node("xnkGenericType");
            g["genericTypeName"] = name;
            g["genericBase"] = nul();
            g["genericArgs"] = arr(templateArgs(*targs));
            return g;
        }
        return named(name);
    }

    J[] templateArgs(const TemplateArguments a) {
        J[] out_;
        if (a.templateSingleArgument !is null) {
            auto tk = a.templateSingleArgument.token;
            out_ ~= named(tk.text.length ? tk.text : str(tk.type));
        } else if (a.namedTemplateArgumentList !is null) {
            foreach (item; a.namedTemplateArgumentList.items)
                if (item.type !is null) out_ ~= type(item.type);
                else out_ ~= unknown("template value argument");
        }
        return out_;
    }

    // --- the module ------------------------------------------------------------

    J convert(const Module m) {
        // struct fields first: a literal may come before its struct
        foreach (d; m.declarations) collectStructs(d);
        J[] decls;
        foreach (d; m.declarations) decls ~= declaration(d, false, Prot.pub);
        auto f = node("xnkFile");
        f["fileName"] = baseName(fileName);
        f["sourceLang"] = "d";
        f["moduleDecls"] = arr(decls);
        return f;
    }

    void collectStructs(const Declaration d) {
        foreach (inner; d.declarations) collectStructs(inner);
        if (d.enumDeclaration !is null) enumNames[d.enumDeclaration.name.text] = true;
        auto s = d.structDeclaration;
        if (s is null || s.structBody is null) return;
        string[] fields;
        bool ctor;
        foreach (m; s.structBody.declarations) {
            if (m.constructor !is null) ctor = true;
            if (m.variableDeclaration !is null && !isStatic(m))
                foreach (dc; m.variableDeclaration.declarators) fields ~= dc.name.text;
        }
        structFields[s.name.text] = fields;
        structHasCtor[s.name.text] = ctor;
    }

    static bool hasAttr(const Declaration d, IdType t) {
        foreach (a; d.attributes) if (a.attribute.type == t) return true;
        return false;
    }

    static bool isStatic(const Declaration d) { return hasAttr(d, tok!"static"); }

    Prot protOf(const Declaration d, Prot current) {
        if (hasAttr(d, tok!"private")) return Prot.priv;
        if (hasAttr(d, tok!"protected")) return Prot.prot;
        if (hasAttr(d, tok!"public") || hasAttr(d, tok!"package") || hasAttr(d, tok!"export")) return Prot.pub;
        return current;
    }

    /// The XLang declarations for `d`: one, several (a declarator list, an
    /// attribute block), or none (a `version` specification).
    J[] declaration(const Declaration d, bool inType, Prot prot) {
        prot = protOf(d, prot);
        J[] out_;
        foreach (inner; d.declarations) out_ ~= declaration(inner, inType, prot);
        if (d.functionDeclaration !is null)
            out_ ~= inType ? method(d.functionDeclaration, d, prot) : func(d.functionDeclaration);
        else if (d.classDeclaration !is null)
            out_ ~= typeDecl("xnkClassDecl", d.classDeclaration.name.text, d.classDeclaration.baseClassList,
                             d.classDeclaration.structBody, hasAttr(d, tok!"abstract"), hasAttr(d, tok!"final"));
        else if (d.interfaceDeclaration !is null)
            out_ ~= typeDecl("xnkInterfaceDecl", d.interfaceDeclaration.name.text, d.interfaceDeclaration.baseClassList,
                             d.interfaceDeclaration.structBody, true, false);
        else if (d.structDeclaration !is null)
            out_ ~= typeDecl("xnkStructDecl", d.structDeclaration.name.text, null,
                             d.structDeclaration.structBody, false, true);
        else if (d.enumDeclaration !is null)
            out_ ~= enumDecl(d.enumDeclaration);
        else if (d.variableDeclaration !is null)
            out_ ~= inType ? fields(d.variableDeclaration, d, prot) : moduleVars(d.variableDeclaration, d);
        else if (d.constructor !is null)
            out_ ~= constructor(d.constructor, prot);
        else if (d.importDeclaration !is null) {
            foreach (si; d.importDeclaration.singleImports) out_ ~= importNode(si.identifierChain);
            if (d.importDeclaration.importBindings !is null)
                out_ ~= importNode(d.importDeclaration.importBindings.singleImport.identifierChain);
        } else if (d.aliasDeclaration !is null)
            out_ ~= aliasDecl(d.aliasDeclaration);
        else if (d.attributeDeclaration !is null) {
            // `private:` applies to what follows; the caller tracks it
        } else if (d.versionSpecification !is null || d.debugSpecification !is null ||
                   d.staticAssertDeclaration !is null || d.pragmaDeclaration !is null) {
            // no run-time meaning
        } else if (d.destructor !is null)
            out_ ~= unknown("destructor");
        else if (d.templateDeclaration !is null)
            out_ ~= unknown("template declaration " ~ d.templateDeclaration.name.text);
        else if (d.mixinDeclaration !is null || d.mixinTemplateDeclaration !is null)
            out_ ~= unknown("mixin");
        else if (d.conditionalDeclaration !is null)
            out_ ~= unknown("static if / version block");
        else if (d.unionDeclaration !is null)
            out_ ~= unknown("union");
        else if (d.anonymousEnumDeclaration !is null)
            out_ ~= anonymousEnum(d.anonymousEnumDeclaration);
        else if (d.staticConstructor !is null || d.sharedStaticConstructor !is null)
            out_ ~= unknown("static constructor");
        else if (d.aliasThisDeclaration !is null)
            out_ ~= unknown("alias this");
        return out_;
    }

    J importNode(const IdentifierChain c) {
        auto j = node("xnkImport");
        j["importPath"] = c.identifiers.map!(t => t.text).join(".");
        return j;
    }

    J aliasDecl(const AliasDeclaration a) {
        if (a.initializers.length == 1 && a.initializers[0].type !is null) {
            auto j = node("xnkTypeAlias");
            j["aliasName"] = a.initializers[0].name.text;
            j["aliasGenericParams"] = arr([]);
            j["aliasTarget"] = type(a.initializers[0].type);
            return j;
        }
        if (a.declaratorIdentifierList !is null && a.type !is null) {
            auto j = node("xnkTypeAlias");
            j["aliasName"] = a.declaratorIdentifierList.identifiers[0].text;
            j["aliasGenericParams"] = arr([]);
            j["aliasTarget"] = type(a.type);
            return j;
        }
        return unknown("alias");
    }

    // --- functions --------------------------------------------------------------

    J[] params(const Parameters ps) {
        J[] out_;
        if (ps is null) return out_;
        foreach (p; ps.parameters) {
            J t = type(p.type);
            foreach (a; p.parameterAttributes)
                if (a.idType == tok!"ref" || a.idType == tok!"out") {
                    // the caller sees what the callee writes through it
                    auto r = node("xnkPointerType");
                    r["referentType"] = t;
                    t = r;
                }
            auto j = node("xnkParameter");
            j["paramName"] = p.name.text;
            j["paramType"] = t;
            j["defaultValue"] = p.default_ !is null ? expr(p.default_) : nul();
            out_ ~= j;
        }
        return out_;
    }

    J[] genericParams(const TemplateParameters tps) {
        J[] out_;
        if (tps is null || tps.templateParameterList is null) return out_;
        foreach (tp; tps.templateParameterList.items)
            if (tp.templateTypeParameter !is null) {
                auto g = node("xnkGenericParameter");
                g["genericParamName"] = tp.templateTypeParameter.identifier.text;
                g["genericParamConstraints"] = arr([]);
                g["bounds"] = arr([]);
                out_ ~= g;
            }
        return out_;
    }

    J functionBody(const FunctionBody b) {
        if (b is null) return nul();
        if (b.specifiedFunctionBody !is null && b.specifiedFunctionBody.blockStatement !is null)
            return blockOf(b.specifiedFunctionBody.blockStatement);
        if (b.shortenedFunctionBody !is null) {
            // `int f() => x;`
            auto r = node("xnkReturnStmt");
            r["returnExpr"] = expr(b.shortenedFunctionBody.expression);
            return block([r]);
        }
        return nul();   // abstract, or an interface's
    }

    J returnType(const FunctionDeclaration f) {
        return f.returnType !is null ? type(f.returnType) : nul();   // `auto`: inferred
    }

    J func(const FunctionDeclaration f) {
        auto j = node("xnkFuncDecl");
        j["funcName"] = f.name.text;
        j["params"] = arr(params(f.parameters));
        j["returnType"] = returnType(f);
        j["body"] = functionBody(f.functionBody);
        j["funcIsStatic"] = false;
        j["funcVisibility"] = "public";
        j["isAsync"] = false;
        j["funcGenericParams"] = arr(genericParams(f.templateParameters));
        return j;
    }

    J method(const FunctionDeclaration f, const Declaration d, Prot prot) {
        auto j = node("xnkMethodDecl");
        j["receiver"] = nul();
        j["methodName"] = f.name.text;
        j["mparams"] = arr(params(f.parameters));
        j["mreturnType"] = returnType(f);
        auto b = functionBody(f.functionBody);
        j["mbody"] = b;
        j["methodGenericParams"] = arr(genericParams(f.templateParameters));
        j["methodIsAsync"] = false;
        j["methodIsStatic"] = isStatic(d);
        j["methodIsAbstract"] = b.isNull || hasAttr(d, tok!"abstract");
        j["methodIsFinal"] = hasAttr(d, tok!"final");
        j["methodIsPrivate"] = prot == Prot.priv;
        j["methodIsProtected"] = prot == Prot.prot;
        j["methodIsPublic"] = prot == Prot.pub;
        return j;
    }

    J constructor(const Constructor c, Prot prot) {
        auto j = node("xnkConstructorDecl");
        j["constructorParams"] = arr(params(c.parameters));
        auto b = functionBody(c.functionBody);
        J[] inits;
        // `super(...)` or `this(...)` first: the chained constructor, run
        // before the body, as other front ends hand it over
        if (!b.isNull && b["blockBody"].array.length > 0) {
            auto first = b["blockBody"].array[0];
            if (first["kind"].str == "xnkBaseCall" || first["kind"].str == "xnkThisCall") {
                inits ~= first;
                b["blockBody"] = arr(b["blockBody"].array[1 .. $]);
            }
        }
        j["constructorInitializers"] = arr(inits);
        j["constructorBody"] = b.isNull ? block([]) : b;
        j["constructorIsPrivate"] = prot == Prot.priv;
        j["constructorIsProtected"] = prot == Prot.prot;
        j["constructorIsPublic"] = prot == Prot.pub;
        return j;
    }

    // --- types ------------------------------------------------------------------

    J typeDecl(string kind, string name, const BaseClassList bases, const StructBody body_,
               bool abstract_, bool final_) {
        auto j = node(kind);
        j["typeNameDecl"] = name;
        J[] bs;
        if (bases !is null)
            foreach (b; bases.items) bs ~= type2(b.type2);
        j["baseTypes"] = arr(bs);
        J[] members;
        if (body_ !is null) {
            // `private:` and `public:` set the protection of what follows
            Prot current = Prot.pub;
            foreach (m; body_.declarations) {
                if (m.attributeDeclaration !is null) {
                    auto t = m.attributeDeclaration.attribute.attribute.type;
                    if (t == tok!"private") current = Prot.priv;
                    else if (t == tok!"protected") current = Prot.prot;
                    else if (t == tok!"public" || t == tok!"package") current = Prot.pub;
                    continue;
                }
                members ~= declaration(m, true, current);
            }
        }
        j["members"] = arr(members);
        j["typeIsStatic"] = false;
        j["typeIsFinal"] = final_;
        j["typeIsAbstract"] = abstract_;
        j["typeIsPrivate"] = false;
        j["typeIsProtected"] = false;
        j["typeIsPublic"] = true;
        return j;
    }

    J[] fields(const VariableDeclaration v, const Declaration d, Prot prot) {
        J[] out_;
        bool final_ = v.storageClasses.canFind!(s => s.token.type == tok!"immutable" ||
                                                  s.token.type == tok!"const" ||
                                                  s.token.type == tok!"enum");
        J t = type(v.type);
        void one(string name, J init) {
            auto f = node("xnkFieldDecl");
            f["fieldName"] = name;
            // `enum x = 5;`, `auto y = ...;`: the type is the value's, which
            // the backend infers from the initializer
            f["fieldType"] = t.isNull ? named("auto") : t;
            f["fieldInitializer"] = init;
            f["fieldIsStatic"] = isStatic(d) || final_ && !init.isNull &&
                                 v.storageClasses.canFind!(s => s.token.type == tok!"enum");
            f["fieldIsFinal"] = final_;
            f["fieldIsPrivate"] = prot == Prot.priv;
            f["fieldIsProtected"] = prot == Prot.prot;
            f["fieldIsPublic"] = prot == Prot.pub;
            f["fieldIsTransient"] = false;
            f["fieldIsVolatile"] = false;
            out_ ~= f;
        }
        foreach (dc; v.declarators) one(dc.name.text, initializer(dc.initializer));
        if (v.autoDeclaration !is null)
            foreach (p; v.autoDeclaration.parts) one(p.identifier.text, initializer(p.initializer));
        return out_;
    }

    J[] moduleVars(const VariableDeclaration v, const Declaration d) {
        return localVars(v);
    }

    J enumDecl(const EnumDeclaration e) {
        auto j = node("xnkEnumDecl");
        j["enumName"] = e.name.text;
        J[] ms;
        if (e.enumBody !is null)
            foreach (m; e.enumBody.enumMembers) {
                auto em = node("xnkEnumMember");
                em["enumMemberName"] = m.name.text;
                em["enumMemberValue"] = m.assignExpression !is null ? expr(m.assignExpression) : nul();
                em["enumMemberArgs"] = arr([]);
                ms ~= em;
            }
        j["enumMembers"] = arr(ms);
        j["enumBody"] = arr([]);
        j["enumIsPrivate"] = false;
        j["enumIsProtected"] = false;
        j["enumIsPublic"] = true;
        return j;
    }

    J[] anonymousEnum(const AnonymousEnumDeclaration e) {
        // `enum x = 5;` and `enum { a, b }`: constants
        J[] out_;
        long next = 0;
        foreach (m; e.members) {
            J v;
            if (m.assignExpression !is null) v = expr(m.assignExpression);
            else v = intLit(to!string(next));
            next++;
            out_ ~= varDecl(m.name.text, m.type !is null ? type(m.type) : nul(), v, true);
        }
        return out_;
    }

    // --- statements -------------------------------------------------------------

    J initializer(const Initializer i) {
        if (i is null || i.nonVoidInitializer is null) return nul();
        auto n = i.nonVoidInitializer;
        if (n.assignExpression !is null) return expr(n.assignExpression);
        if (n.arrayInitializer !is null) {
            J[] els;
            foreach (m; n.arrayInitializer.arrayMemberInitializations)
                els ~= m.nonVoidInitializer !is null && m.nonVoidInitializer.assignExpression !is null
                       ? expr(m.nonVoidInitializer.assignExpression) : unknown("array initializer member");
            auto s = node("xnkSequenceLiteral");
            s["elements"] = arr(els);
            s["collectionType"] = nul();
            return s;
        }
        return unknown("struct initializer");
    }

    J[] localVars(const VariableDeclaration v) {
        J[] out_;
        bool imm = v.storageClasses.canFind!(s => s.token.type == tok!"immutable" ||
                                                s.token.type == tok!"const" ||
                                                s.token.type == tok!"enum");
        foreach (dc; v.declarators)
            out_ ~= varDecl(dc.name.text, type(v.type), initializer(dc.initializer), imm);
        if (v.autoDeclaration !is null) {
            bool aimm = v.autoDeclaration.storageClasses.canFind!(s => s.token.type == tok!"immutable" ||
                                                                     s.token.type == tok!"const" ||
                                                                     s.token.type == tok!"enum");
            foreach (p; v.autoDeclaration.parts)
                out_ ~= varDecl(p.identifier.text, nul(), initializer(p.initializer), imm || aimm);
        }
        return out_;
    }

    J blockOf(const BlockStatement b) {
        if (b is null || b.declarationsAndStatements is null) return block([]);
        return block(declsAndStmts(b.declarationsAndStatements));
    }

    J[] declsAndStmts(const DeclarationsAndStatements ds) {
        J[] out_;
        if (ds is null) return out_;
        foreach (x; ds.declarationsAndStatements) out_ ~= declOrStmt(x);
        return out_;
    }

    J[] declOrStmt(const DeclarationOrStatement x) {
        if (x is null) return [];
        if (x.declaration !is null) {
            auto d = x.declaration;
            if (d.variableDeclaration !is null) return localVars(d.variableDeclaration);
            if (d.functionDeclaration !is null) return [unknown("nested function " ~ d.functionDeclaration.name.text)];
            if (d.importDeclaration !is null) return [];
            return declaration(d, false, Prot.pub);
        }
        return statement(x.statement);
    }

    /// One statement as a block body: `if (c) x = 1;` and `if (c) { ... }` alike.
    J bodyOf(const DeclarationOrStatement x) {
        if (x !is null && x.statement !is null && x.statement.statementNoCaseNoDefault !is null &&
            x.statement.statementNoCaseNoDefault.blockStatement !is null)
            return blockOf(x.statement.statementNoCaseNoDefault.blockStatement);
        return block(declOrStmt(x));
    }

    J bodyOfStmt(const StatementNoCaseNoDefault s) {
        if (s !is null && s.blockStatement !is null) return blockOf(s.blockStatement);
        return block(stmt(s));
    }

    J[] statement(const Statement s) {
        if (s is null) return [];
        if (s.statementNoCaseNoDefault !is null) return stmt(s.statementNoCaseNoDefault);
        return [unknown("case outside a switch")];
    }

    J condition(const IfCondition c) {
        if (c is null) return nul();
        if (c.identifier != tok!"") return unknown("declaration in a condition");
        return expr(c.expression);
    }

    J[] stmt(const StatementNoCaseNoDefault s) {
        if (s is null) return [];
        if (s.blockStatement !is null) return [blockOf(s.blockStatement)];
        if (s.expressionStatement !is null) return [expr(s.expressionStatement.expression)];
        if (s.returnStatement !is null) {
            auto r = node("xnkReturnStmt");
            r["returnExpr"] = s.returnStatement.expression !is null ? expr(s.returnStatement.expression) : nul();
            return [r];
        }
        if (s.ifStatement !is null) {
            auto i = s.ifStatement;
            return [ifStmt(condition(i.condition), bodyOf(i.thenStatement),
                           i.elseStatement !is null ? bodyOf(i.elseStatement) : nul())];
        }
        if (s.whileStatement !is null) {
            auto w = node("xnkWhileStmt");
            w["whileCondition"] = condition(s.whileStatement.condition);
            w["whileBody"] = bodyOf(s.whileStatement.declarationOrStatement);
            return [w];
        }
        if (s.doStatement !is null) {
            auto w = node("xnkDoWhileStmt");
            w["whileCondition"] = expr(s.doStatement.expression);
            w["whileBody"] = bodyOfStmt(s.doStatement.statementNoCaseNoDefault);
            return [w];
        }
        if (s.forStatement !is null) {
            auto f = s.forStatement;
            auto init = declOrStmt(f.initialization);
            return [extFor(init.length == 1 ? init[0] : init.length == 0 ? nul() : block(init),
                           f.test !is null ? expr(f.test) : nul(),
                           f.increment !is null ? expr(f.increment) : nul(),
                           bodyOf(f.declarationOrStatement))];
        }
        if (s.foreachStatement !is null) return foreachStmt(s.foreachStatement);
        if (s.switchStatement !is null) return [switchStmt(s.switchStatement)];
        if (s.finalSwitchStatement !is null) return [switchStmt(s.finalSwitchStatement.switchStatement)];
        if (s.breakStatement !is null) {
            auto b = node("xnkBreakStmt");
            b["label"] = s.breakStatement.label != tok!"" ? J(s.breakStatement.label.text) : nul();
            return [b];
        }
        if (s.continueStatement !is null) {
            auto c = node("xnkContinueStmt");
            c["label"] = s.continueStatement.label != tok!"" ? J(s.continueStatement.label.text) : nul();
            return [c];
        }
        if (s.labeledStatement !is null) {
            auto l = node("xnkLabeledStmt");
            l["labelName"] = s.labeledStatement.identifier.text;
            auto inner = declOrStmt(s.labeledStatement.declarationOrStatement);
            l["labeledStmt"] = inner.length == 1 ? inner[0] : block(inner);
            return [l];
        }
        if (s.tryStatement !is null) return [tryStmt(s.tryStatement)];
        if (s.scopeGuardStatement !is null) {
            auto g = s.scopeGuardStatement;
            if (g.identifier.text == "exit") {
                // `scope(exit)` runs at scope exit, as Tuck's `defer:` does
                auto d = node("xnkDeferStmt");
                d["staticBody"] = bodyOf(g.declarationOrStatement);
                return [d];
            }
            return [unknown("scope(" ~ g.identifier.text ~ ")")];
        }
        if (s.gotoStatement !is null) return [unknown("goto")];
        if (s.withStatement !is null) return [unknown("with")];
        if (s.synchronizedStatement !is null) return [unknown("synchronized")];
        if (s.asmStatement !is null) return [unknown("asm")];
        if (s.conditionalStatement !is null) return [unknown("static if / version")];
        if (s.staticForeachStatement !is null) return [unknown("static foreach")];
        if (s.staticAssertStatement !is null || s.versionSpecification !is null ||
            s.debugSpecification !is null || s.pragmaStatement !is null) return [];
        return [unknown("statement")];
    }

    J tryStmt(const TryStatement t) {
        auto j = node("xnkTryStmt");
        j["tryBody"] = bodyOf(t.declarationOrStatement);
        J[] catches;
        if (t.catches !is null) {
            foreach (c; t.catches.catches) {
                auto k = node("xnkCatchStmt");
                k["catchType"] = type(c.type);
                k["catchVar"] = c.identifier != tok!"" ? J(c.identifier.text) : nul();
                k["catchBody"] = bodyOf(c.declarationOrStatement);
                catches ~= k;
            }
            if (t.catches.lastCatch !is null) {
                auto k = node("xnkCatchStmt");
                k["catchType"] = nul();
                k["catchVar"] = nul();
                k["catchBody"] = bodyOfStmt(t.catches.lastCatch.statementNoCaseNoDefault);
                catches ~= k;
            }
        }
        j["catchClauses"] = arr(catches);
        if (t.finally_ !is null) {
            auto f = node("xnkFinallyStmt");
            f["finallyBody"] = bodyOf(t.finally_.declarationOrStatement);
            j["finallyClause"] = f;
        } else {
            j["finallyClause"] = nul();
        }
        return j;
    }

    J[] foreachStmt(const ForeachStatement f) {
        string[] names;
        if (f.foreachType !is null) names ~= f.foreachType.identifier.text;
        if (f.foreachTypeList !is null)
            foreach (t; f.foreachTypeList.items) names ~= t.identifier.text;
        bool reverse = f.type == tok!"foreach_reverse";
        J body_ = bodyOf(f.declarationOrStatement);
        if (f.high !is null) {
            // `foreach (i; lo .. hi)`
            if (!reverse) {
                auto j = node("xnkForeachStmt");
                j["foreachVar"] = ident(names[0]);
                j["foreachIter"] = binary("range", expr(f.low), binary("sub", expr(f.high), intLit("1")));
                j["foreachBody"] = body_;
                return [j];
            }
            // backwards: hi - 1 down to lo
            auto lo = temp("lo");
            return [varDecl(lo, nul(), expr(f.low), true),
                    extFor(varDecl(names[0], nul(), binary("sub", expr(f.high), intLit("1"))),
                           binary("ge", ident(names[0]), ident(lo)),
                           binary("suba", ident(names[0]), intLit("1")), body_)];
        }
        if (!reverse) {
            auto j = node("xnkForeachStmt");
            if (names.length == 1) {
                j["foreachVar"] = ident(names[0]);
            } else {
                auto t = node("xnkTupleExpr");
                t["elements"] = arr(names.map!(n => ident(n)).array);
                j["foreachVar"] = t;
            }
            j["foreachIter"] = expr(f.low);
            j["foreachBody"] = body_;
            return [j];
        }
        // `foreach_reverse (x; xs)` / `(i, x; xs)`: an index counting down
        auto xs = temp("xs");
        auto i = names.length == 2 ? names[0] : temp("i");
        auto x = names[$ - 1];
        J[] inner = [varDecl(x, nul(), indexOf(ident(xs), ident(i)))];
        inner ~= body_["blockBody"].array;
        return [varDecl(xs, nul(), expr(f.low), true),
                extFor(varDecl(i, nul(), binary("sub", member(ident(xs), "length"), intLit("1"))),
                       binary("ge", ident(i), intLit("0")),
                       binary("suba", ident(i), intLit("1")), block(inner))];
    }

    /// `case Color.red:`: a member of an enum this file declares, as the
    /// pattern for that member; any other case value as written.
    J casePattern(J v) {
        if (v["kind"].str == "xnkMemberAccessExpr" && v["memberExpr"]["kind"].str == "xnkIdentifier" &&
            (v["memberExpr"]["identName"].str in enumNames) !is null) {
            auto p = node("xnkVariantPattern");
            p["patTypeName"] = v["memberExpr"]["identName"].str;
            p["patVariantName"] = v["memberName"].str;
            p["patPositional"] = arr([]);
            p["patNamed"] = arr([]);
            p["patHasRest"] = false;
            return p;
        }
        return v;
    }

    J indexOf(J e, J i) {
        auto j = node("xnkIndexExpr");
        j["indexExpr"] = e;
        j["indexArgs"] = arr([i]);
        return j;
    }

    /// `switch` as XLang's match: each case one arm, `case a, b:` an or
    /// pattern, `case a: .. case b:` an inclusive range, `default` the
    /// wildcard. D requires a case to end in `break`, `return`, `continue`,
    /// `throw` or `goto`; a trailing `break` is the arm's end.
    J switchStmt(const SwitchStatement sw) {
        auto j = node("xnkMatchStmt");
        j["matchSubject"] = condition(sw.condition);
        J[] arms;
        const(DeclarationOrStatement)[] items;
        if (sw.statement !is null && sw.statement.statementNoCaseNoDefault !is null &&
            sw.statement.statementNoCaseNoDefault.blockStatement !is null &&
            sw.statement.statementNoCaseNoDefault.blockStatement.declarationsAndStatements !is null)
            items = sw.statement.statementNoCaseNoDefault.blockStatement.declarationsAndStatements.declarationsAndStatements;
        // libdparse nests a case that follows a case range inside that
        // range's statements, so cases are gathered wherever they stand
        J[] pats;
        J[][] bodies;
        void gather(const(DeclarationOrStatement)[] xs) {
            foreach (it; xs) {
                auto s = it.statement;
                const(DeclarationsAndStatements) inner =
                    s is null ? null :
                    s.caseStatement !is null ? s.caseStatement.declarationsAndStatements :
                    s.caseRangeStatement !is null ? s.caseRangeStatement.declarationsAndStatements :
                    s.defaultStatement !is null ? s.defaultStatement.declarationsAndStatements : null;
                bool isCase = s !is null && (s.caseStatement !is null || s.caseRangeStatement !is null ||
                                             s.defaultStatement !is null);
                if (!isCase) {
                    if (bodies.length > 0) bodies[$ - 1] ~= declOrStmt(it);
                    continue;
                }
                J pat;
                if (s.caseStatement !is null) {
                    J[] vs;
                    foreach (v; s.caseStatement.argumentList.items) vs ~= casePattern(expr(v));
                    if (vs.length == 1) pat = vs[0];
                    else {
                        pat = node("xnkOrPattern");
                        pat["orAlternatives"] = arr(vs);
                    }
                } else if (s.caseRangeStatement !is null) {
                    pat = binary("range", expr(s.caseRangeStatement.low), expr(s.caseRangeStatement.high));
                } else {
                    pat = node("xnkWildcardPattern");
                }
                pats ~= pat;
                bodies ~= cast(J[]) [];
                if (inner !is null) gather(inner.declarationsAndStatements);
            }
        }
        gather(items);
        foreach (k, pat; pats) {
            auto ss = bodies[k];
            if (ss.length > 0 && ss[$ - 1]["kind"].str == "xnkBreakStmt" && ss[$ - 1]["label"].isNull)
                ss = ss[0 .. $ - 1];
            auto arm = node("xnkMatchArm");
            arm["armPattern"] = pat;
            arm["armGuard"] = nul();
            arm["armBody"] = block(ss);
            arms ~= arm;
        }
        j["matchArms"] = arr(arms);
        return j;
    }

    // --- expressions --------------------------------------------------------------

    J expr(const ExpressionNode n) {
        if (n is null) return nul();
        if (auto e = cast(const Expression) n) {
            if (e.items.length == 1) return expr(e.items[0]);
            return unknown("comma expression");
        }
        if (auto a = cast(const AssignExpression) n) {
            if (a.expression is null) return expr(a.ternaryExpression);
            auto op = assignop(str(a.operator));
            if (op is null) return unknown("assignment " ~ str(a.operator));
            if (op == "") return asgn(expr(a.ternaryExpression), expr(a.expression));
            return binary(op, expr(a.ternaryExpression), expr(a.expression));
        }
        if (auto t = cast(const TernaryExpression) n) {
            if (t.expression is null) return expr(t.orOrExpression);
            auto j = node("xnkExternal_Ternary");
            j["extTernaryCondition"] = expr(t.orOrExpression);
            j["extTernaryThen"] = expr(t.expression);
            j["extTernaryElse"] = expr(t.ternaryExpression);
            return j;
        }
        if (auto b = cast(const OrOrExpression) n) return binary("or", expr(b.left), expr(b.right));
        if (auto b = cast(const AndAndExpression) n) return binary("and", expr(b.left), expr(b.right));
        if (auto b = cast(const OrExpression) n) return binary("bitor", expr(b.left), expr(b.right));
        if (auto b = cast(const XorExpression) n) return binary("bitxor", expr(b.left), expr(b.right));
        if (auto b = cast(const AndExpression) n) return binary("bitand", expr(b.left), expr(b.right));
        if (auto c = cast(const CmpExpression) n) {
            if (c.shiftExpression !is null) return expr(c.shiftExpression);
            if (c.equalExpression !is null) return expr(c.equalExpression);
            if (c.identityExpression !is null) return expr(c.identityExpression);
            if (c.relExpression !is null) return expr(c.relExpression);
            if (c.inExpression !is null) return expr(c.inExpression);
            return unknown("comparison");
        }
        if (auto b = cast(const EqualExpression) n) return binary(binop(str(b.operator)), expr(b.left), expr(b.right));
        if (auto b = cast(const RelExpression) n) {
            auto op = binop(str(b.operator));
            return op is null ? unknown("comparison " ~ str(b.operator)) : binary(op, expr(b.left), expr(b.right));
        }
        if (auto b = cast(const IdentityExpression) n) return identity(b);
        if (auto b = cast(const InExpression) n)
            return binary(b.negated ? "notin" : "in", expr(b.left), expr(b.right));
        if (auto b = cast(const ShiftExpression) n) return binary(binop(str(b.operator)), expr(b.left), expr(b.right));
        if (auto b = cast(const AddExpression) n) return binary(binop(str(b.operator)), expr(b.left), expr(b.right));
        if (auto b = cast(const MulExpression) n) return binary(binop(str(b.operator)), expr(b.left), expr(b.right));
        if (auto b = cast(const PowExpression) n) return binary("pow", expr(b.left), expr(b.right));
        if (auto u = cast(const UnaryExpression) n) return unaryExpr(u);
        if (auto p = cast(const PrimaryExpression) n) return primary(p);
        if (auto f = cast(const FunctionCallExpression) n) return callExpr(f);
        if (auto i = cast(const IndexExpression) n) return indexExpr(i);
        if (auto ne = cast(const NewExpression) n) return newExpr(ne);
        if (auto f = cast(const FunctionLiteralExpression) n) return lambda(f);
        if (auto t = cast(const ThrowExpression) n) {
            auto j = node("xnkThrowStmt");
            j["throwExpr"] = expr(t.expression);
            return j;
        }
        if (auto a = cast(const AssertExpression) n) return assertion(a);
        return unknown(typeid(n).name.split(".")[$ - 1]);
    }

    J castExpr(const CastExpression c) {
        if (c.type is null) return expr(c.unaryExpression);   // cast(const)
        auto j = node("xnkCastExpr");
        j["castExpr"] = expr(c.unaryExpression);
        j["castType"] = type(c.type);
        return j;
    }

    J arrayLit(const ArrayLiteral a) {
        J[] els;
        if (a.argumentList !is null) foreach (x; a.argumentList.items) els ~= expr(x);
        auto s = node("xnkSequenceLiteral");
        s["elements"] = arr(els);
        s["collectionType"] = nul();
        return s;
    }

    J assocLit(const AssocArrayLiteral a) {
        J[] es;
        if (a.keyValuePairs !is null)
            foreach (kv; a.keyValuePairs.keyValuePairs) {
                auto e = node("xnkDictEntry");
                e["key"] = expr(kv.key);
                e["value"] = expr(kv.value);
                es ~= e;
            }
        auto m = node("xnkMapLiteral");
        m["entries"] = arr(es);
        m["mapLiteralType"] = nul();
        return m;
    }

    /// `assert(c, msg)`: a failed assertion is an AssertError thrown, which
    /// ends the program with its message, as D's does.
    J assertion(const AssertExpression a) {
        auto args = a.assertArguments;
        if (args is null) return unknown("assert");
        J msg = strLit("Assertion failure");
        if (args.messageParts.length > 0) {
            msg = expr(args.messageParts[0]);
            foreach (p; args.messageParts[1 .. $]) msg = binary("concat", msg, expr(p));
        }
        auto t = node("xnkThrowStmt");
        t["throwExpr"] = call(ident("AssertError"), [msg], true);
        return ifStmt(unary("not", expr(args.assertion)), block([t]), nul());
    }

    J identity(const IdentityExpression b) {
        // `(k in aa) !is null`: membership; `x is null`: an absent reference
        if (auto inner = inExpressionOf(b.left))
            if (isNullLiteral(b.right))
                return binary(b.negated ? "in" : "notin", expr(inner.left), expr(inner.right));
        return binary(b.negated ? "neq" : "eq", expr(b.left), expr(b.right));
    }

    const(InExpression) inExpressionOf(const ExpressionNode n) {
        if (n is null) return null;
        if (auto i = cast(const InExpression) n) return i;
        if (auto c = cast(const CmpExpression) n) return inExpressionOf(c.inExpression);
        if (auto u = cast(const UnaryExpression) n)
            if (u.primaryExpression !is null && u.prefix == tok!"" && u.suffix == tok!"")
                return inExpressionOf(u.primaryExpression);
        if (auto p = cast(const PrimaryExpression) n)
            if (p.expression !is null && p.expression.items.length == 1)
                return inExpressionOf(p.expression.items[0]);
        if (auto e = cast(const Expression) n)
            if (e.items.length == 1) return inExpressionOf(e.items[0]);
        return null;
    }

    static bool isNullLiteral(const ExpressionNode n) {
        if (auto u = cast(const UnaryExpression) n)
            return u.primaryExpression !is null && u.primaryExpression.primary.type == tok!"null";
        if (auto p = cast(const PrimaryExpression) n) return p.primary.type == tok!"null";
        return false;
    }

    J unaryExpr(const UnaryExpression u) {
        if (u.prefix != tok!"") {
            auto x = expr(u.unaryExpression);
            switch (str(u.prefix.type)) {
                case "-": return unary("neg", x);
                case "+": return unary("pos", x);
                case "!": return unary("not", x);
                case "~": return unary("bitnot", x);
                case "++": return unary("preinc", x);
                case "--": return unary("predec", x);
                case "*": return unary("deref", x);
                case "&": return unary("addrof", x);
                default: return unknown("prefix " ~ str(u.prefix.type));
            }
        }
        if (u.suffix != tok!"") {
            auto x = expr(u.unaryExpression);
            return unary(u.suffix.type == tok!"++" ? "postinc" : "postdec", x);
        }
        if (u.primaryExpression !is null) return primary(u.primaryExpression);
        if (u.functionCallExpression !is null) return callExpr(u.functionCallExpression);
        if (u.indexExpression !is null) return indexExpr(u.indexExpression);
        if (u.newExpression !is null) return newExpr(u.newExpression);
        if (u.castExpression !is null) return castExpr(u.castExpression);
        if (u.assertExpression !is null) return assertion(u.assertExpression);
        if (u.throwExpression !is null) return expr(u.throwExpression);
        if (u.identifierOrTemplateInstance !is null) {
            // `a.b`, and `x.to!string`; `int.max` reads a type's property
            auto iot = u.identifierOrTemplateInstance;
            J recv = u.unaryExpression !is null ? expr(u.unaryExpression)
                   : u.type !is null ? type(u.type) : unknown("member of nothing");
            if (iot.templateInstance !is null) {
                // `x.to!string`: a template's call through UFCS, no parentheses
                return templateCall(iot.templateInstance, [recv]);
            }
            return member(recv, iot.identifier.text);
        }
        if (u.deleteExpression !is null) return unknown("delete");
        return unknown("unary expression");
    }

    J primary(const PrimaryExpression p) {
        if (p.identifierOrTemplateInstance !is null) {
            auto iot = p.identifierOrTemplateInstance;
            if (iot.templateInstance !is null) return ident(iot.templateInstance.identifier.text);
            return ident(iot.identifier.text);
        }
        if (p.expression !is null) return expr(p.expression);
        if (p.arrayLiteral !is null) return arrayLit(p.arrayLiteral);
        if (p.assocArrayLiteral !is null) return assocLit(p.assocArrayLiteral);
        if (p.functionLiteralExpression !is null) return lambda(p.functionLiteralExpression);
        if (p.basicType != tok!"") return named(str(p.basicType.type));
        auto t = p.primary;
        switch (t.type) {
            case tok!"intLiteral", tok!"longLiteral", tok!"uintLiteral", tok!"ulongLiteral":
                return intLit(decodeInt(t.text));
            case tok!"floatLiteral", tok!"doubleLiteral", tok!"realLiteral",
                 tok!"idoubleLiteral", tok!"ifloatLiteral", tok!"irealLiteral":
                auto j = node("xnkFloatLit");
                j["literalValue"] = decodeFloat(t.text);
                return j;
            case tok!"stringLiteral", tok!"wstringLiteral", tok!"dstringLiteral":
                return strLit(decodeString(t.text));
            case tok!"characterLiteral":
                auto j = node("xnkCharLit");
                j["literalValue"] = decodeString(t.text);
                return j;
            case tok!"true", tok!"false":
                auto j = node("xnkBoolLit");
                j["boolValue"] = t.type == tok!"true";
                return j;
            case tok!"null": return ident("null");
            case tok!"this": return node("xnkThisExpr");
            case tok!"super": return node("xnkBaseExpr");
            case tok!"$":
                // inside `xs[...]`, the length of xs
                return indexed.length ? member(indexed[$ - 1], "length") : unknown("$ outside an index");
            default:
                return unknown("primary " ~ str(t.type));
        }
    }

    J[] arguments(const Arguments a) {
        J[] out_;
        if (a is null || a.namedArgumentList is null) return out_;
        foreach (x; a.namedArgumentList.items)
            out_ ~= x.name != tok!"" ? namedArg(x.name.text, expr(x.assignExpression))
                                     : expr(x.assignExpression);
        return out_;
    }

    /// `to!string(x)`, `x.to!string`, `to!int(s)`: std.conv's conversion is
    /// a cast to that type; any other template is called by its name.
    J templateCall(const TemplateInstance ti, J[] args) {
        string name = ti.identifier.text;
        if (name == "to" && args.length == 1 && ti.templateArguments !is null) {
            auto ts = templateArgs(ti.templateArguments);
            if (ts.length == 1) {
                auto j = node("xnkCastExpr");
                j["castExpr"] = args[0];
                j["castType"] = ts[0];
                return j;
            }
        }
        return call(ident(name), args);
    }

    J callExpr(const FunctionCallExpression f) {
        auto args = arguments(f.arguments);
        if (f.type !is null) {
            // `int(x)`, a basic type's construction
            auto j = node("xnkCastExpr");
            j["castExpr"] = args.length ? args[0] : nul();
            j["castType"] = type(f.type);
            return j;
        }
        auto u = f.unaryExpression;
        // `super(...)` in a constructor: the base class's
        if (u !is null && u.primaryExpression !is null && u.primaryExpression.primary.type == tok!"super") {
            auto j = node("xnkBaseCall");
            j["arguments"] = arr(args);
            return j;
        }
        // `this(...)` in a constructor: another of the class's own
        if (u !is null && u.primaryExpression !is null && u.primaryExpression.primary.type == tok!"this") {
            auto j = node("xnkThisCall");
            j["arguments"] = arr(args);
            return j;
        }
        // `name!T(args)` and `recv.name!T(args)`
        if (u !is null && u.primaryExpression !is null &&
            u.primaryExpression.identifierOrTemplateInstance !is null &&
            u.primaryExpression.identifierOrTemplateInstance.templateInstance !is null)
            return templateCall(u.primaryExpression.identifierOrTemplateInstance.templateInstance, args);
        if (f.templateArguments !is null) {
            auto callee = expr(u);
            return call(callee, args);
        }
        if (u !is null && u.identifierOrTemplateInstance !is null &&
            u.identifierOrTemplateInstance.templateInstance !is null) {
            auto recv = expr(u.unaryExpression);
            auto ti = u.identifierOrTemplateInstance.templateInstance;
            if (ti.identifier.text == "to" && args.length == 0) return templateCall(ti, [recv]);
            return call(member(recv, ti.identifier.text), args);
        }
        auto callee = expr(u);
        if (callee["kind"].str == "xnkIdentifier") {
            auto name = callee["identName"].str;
            // writeln and friends: one printed text, the values' texts joined
            if (name == "writeln" || name == "write") {
                J text = strLit("");
                foreach (i, a; args) text = i == 0 ? a : binary("concat", text, a);
                if (args.length == 0) text = strLit("");
                else if (args.length == 1) text = binary("concat", strLit(""), text);
                return call(ident(name == "writeln" ? "println" : "print"), [text]);
            }
            // a struct literal without a constructor sets its fields in order
            if (auto fs = name in structFields)
                if (!structHasCtor.get(name, false)) {
                    J[] named_;
                    foreach (i, a; args) named_ ~= i < (*fs).length ? namedArg((*fs)[i], a) : a;
                    return call(ident(name), named_, true);
                }
            if (name in structFields) return call(ident(name), args, true);
        }
        return call(callee, args);
    }

    J indexExpr(const IndexExpression i) {
        J e = expr(i.unaryExpression);
        indexed ~= e;
        scope (exit) indexed = indexed[0 .. $ - 1];
        foreach (ix; i.indexes) {
            if (ix.high !is null) {
                auto s = node("xnkSliceExpr");
                s["sliceExpr"] = e;
                s["sliceStart"] = expr(ix.low);
                s["sliceEnd"] = expr(ix.high);
                s["sliceStep"] = nul();
                e = s;
            } else if (ix.low is null) {
                // `xs[]`: the whole array
            } else {
                e = indexOf(e, expr(ix.low));
            }
        }
        return e;
    }

    J newExpr(const NewExpression n) {
        if (n.newAnonClassExpression !is null) return unknown("anonymous class");
        auto t = type(n.type);
        auto args = arguments(n.arguments);
        if (t["kind"].str == "xnkArrayType" && args.length == 0 && n.assignExpression !is null) {
            // `new int[](n)` / `new int[n]`: n zero values
            return call(ident("__newArray"), [expr(n.assignExpression)]);
        }
        if (t["kind"].str == "xnkNamedType") return call(ident(t["typeName"].str), args, true);
        return call(t, args, true);
    }

    J lambda(const FunctionLiteralExpression f) {
        auto j = node("xnkLambdaExpr");
        J[] ps;
        if (f.parameters !is null) ps = params(f.parameters);
        else if (f.identifier != tok!"") {
            auto p = node("xnkParameter");
            p["paramName"] = f.identifier.text;
            p["paramType"] = nul();
            p["defaultValue"] = nul();
            ps = [p];
        }
        j["lambdaParams"] = arr(ps);
        j["lambdaReturnType"] = f.returnType !is null ? type(f.returnType) : nul();
        if (f.assignExpression !is null) j["lambdaBody"] = expr(f.assignExpression);
        else if (f.specifiedFunctionBody !is null) j["lambdaBody"] = blockOf(f.specifiedFunctionBody.blockStatement);
        else j["lambdaBody"] = block([]);
        return j;
    }
}

// =============================================================================
// The command line (src/parsers/README.md): FILE, or DIR [OUTDIR]
// =============================================================================

/// One file's XLang text. A syntax error is thrown as the file's failure.
string convertPath(string path) {
    auto source = cast(ubyte[]) readText(path);
    LexerConfig config;
    config.fileName = path;
    config.stringBehavior = StringBehavior.source;
    StringCache cache = StringCache(StringCache.defaultBucketCount);
    auto tokens = getTokensForParser(source, config, &cache);
    RollbackAllocator rba;
    string firstError;
    void onMessage(string file, size_t line, size_t column, string message, bool isError) {
        if (isError && firstError is null)
            firstError = "syntax error at " ~ to!string(line) ~ ":" ~ to!string(column) ~ ": " ~ message;
    }
    uint errors;
    auto m = parseModule(tokens, path, &rba, &onMessage, &errors);
    if (errors > 0) throw new Exception(firstError !is null ? firstError : "syntax error");
    return new Converter(path).convert(m).toPrettyString();
}

immutable skippedDirs = ["node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__"];

bool skipped(string rel) {
    foreach (part; pathSplitter(dirName(rel)))
        if (part != "." && (part.startsWith(".") || skippedDirs.canFind(part))) return true;
    return false;
}

int convertDir(string dir, string outDir) {
    string[] files;
    // relativePath leaves a relative path as it is: both made absolute first
    auto root = absolutePath(dir);
    foreach (e; dirEntries(root, "*.d", SpanMode.depth)) {
        auto rel = relativePath(absolutePath(e.name), root);
        if (e.isFile && !skipped(rel)) files ~= rel;
    }
    files.sort();
    string[] failures;
    foreach (rel; files) {
        try {
            auto text = convertPath(buildPath(root, rel));
            auto dest = buildPath(outDir, setExtension(rel, "xljs"));
            mkdirRecurse(dirName(dest));
            write(dest, text ~ "\n");
        } catch (Throwable e) {   // the file's failure (a crash in the converter too)
            failures ~= rel ~ ": " ~ e.msg.replace("\n", " ");
            stderr.writeln("FAIL ", failures[$ - 1]);
        }
    }
    stderr.writeln(files.length, " files: ", files.length - failures.length, " converted, ",
                   failures.length, " failed");
    foreach (f; failures) stderr.writeln("  ", f);
    return failures.length > 0 ? 1 : 0;
}

int main(string[] args) {
    if (args.length < 2 || args.length > 3) {
        stderr.writeln("Usage: d_to_xlang FILE.d | DIR [OUTDIR]");
        return 2;
    }
    auto path = args[1];
    if (exists(path) && isDir(path)) return convertDir(path, args.length == 3 ? args[2] : path);
    if (!exists(path) || !isFile(path)) {
        stderr.writeln(path, ": no such file or directory");
        return 2;
    }
    try {
        writeln(convertPath(path));
    } catch (Throwable e) {
        stderr.writeln(path, ": ", e.msg.replace("\n", " "));
        return 1;
    }
    return 0;
}
