#!/usr/bin/env python3
"""Python source -> canonical XLang JSON (the schema in src/core/xlangtypes.nim).

Usage: python_to_xlang_canonical.py FILE.py > FILE.xljs
       python_to_xlang_canonical.py DIR [OUTDIR]   (src/parsers/README.md)

Python declares a local by assigning it, anywhere in a function; XLang's
locals are block scoped. A name whose first assignment is at the function's
top level is declared there (an xnkVarDecl); a name first assigned inside a
block is declared at the top of the function, typed from that assignment,
and the assignment becomes a plain one. `self.x = ...` in a class's methods
declares the field `x` (typed from its annotation, else from the value).

What has no canonical node (comprehensions, generators, `with`, `global`)
is emitted as an xnkExternal_* kind or reported on stderr.
"""
import ast
import json
import os
import sys

BINOPS = {ast.Add: "add", ast.Sub: "sub", ast.Mult: "mul", ast.Div: "div",
          ast.FloorDiv: "intdiv", ast.Mod: "mod", ast.Pow: "pow",
          ast.BitAnd: "bitand", ast.BitOr: "bitor", ast.BitXor: "bitxor",
          ast.LShift: "shl", ast.RShift: "shr"}
AUGOPS = {ast.Add: "adda", ast.Sub: "suba", ast.Mult: "mula", ast.Div: "diva",
          ast.Mod: "moda", ast.BitAnd: "bitanda", ast.BitOr: "bitora",
          ast.BitXor: "bitxora", ast.LShift: "shla", ast.RShift: "shra",
          ast.Pow: "powa"}
CMPOPS = {ast.Eq: "eq", ast.NotEq: "neq", ast.Lt: "lt", ast.LtE: "le",
          ast.Gt: "gt", ast.GtE: "ge", ast.Is: "is", ast.IsNot: "isnot",
          ast.In: "in", ast.NotIn: "notin"}
UNOPS = {ast.USub: "neg", ast.UAdd: "pos", ast.Not: "not", ast.Invert: "bitnot"}


def named(name):
    return {"kind": "xnkNamedType", "typeName": name}


def list_of(t):
    return {"kind": "xnkGenericType", "genericTypeName": "List",
            "genericBase": named("List"), "genericArgs": [t]} if t else None


def self_field(v):
    """`f` when `v` is `self.f`."""
    if isinstance(v, ast.Attribute) and isinstance(v.value, ast.Name) and v.value.id == "self":
        return v.attr
    return None


def is_named(t, name):
    return t is not None and t.get("kind") == "xnkNamedType" and t.get("typeName") == name


def ident(name):
    return {"kind": "xnkIdentifier", "identName": name}


def block(stmts):
    return {"kind": "xnkBlockStmt", "blockBody": stmts}


class Converter:
    def __init__(self, filename):
        self.filename = filename
        self.in_class = None      # the ClassDef being converted
        self.in_method = False
        self.scopes = []          # per function: {name: type node or None}
        self.fn_returns = {}      # top-level fn name -> its return annotation
        self.classes = set()
        self.field_types = {}     # the class being converted: field name -> type
        self.warnings = []

    # --- types ------------------------------------------------------------

    def type_of_annotation(self, a):
        if a is None:
            return None
        if isinstance(a, ast.Constant) and a.value is None:
            return named("void")
        if isinstance(a, ast.Constant) and isinstance(a.value, str):
            return named(a.value)
        if isinstance(a, ast.Name):
            return named({"list": "List", "dict": "Dict", "set": "Set"}.get(a.id, a.id))
        if isinstance(a, ast.Attribute):
            return named(a.attr)
        if isinstance(a, ast.Subscript):
            base = self.type_of_annotation(a.value)
            args = a.slice.elts if isinstance(a.slice, ast.Tuple) else [a.slice]
            targs = [self.type_of_annotation(x) for x in args]
            bname = base.get("typeName", "")
            if bname in ("Dict", "dict") and len(targs) == 2:
                return {"kind": "xnkMapType", "keyType": targs[0], "valueType": targs[1]}
            if bname == "Optional" and len(targs) == 1:
                return {"kind": "xnkGenericType", "genericTypeName": "Optional",
                        "genericBase": named("Optional"), "genericArgs": targs}
            return {"kind": "xnkGenericType", "genericTypeName": bname,
                    "genericBase": base, "genericArgs": targs}
        if isinstance(a, ast.BinOp) and isinstance(a.op, ast.BitOr):
            # `T | None`
            if isinstance(a.right, ast.Constant) and a.right.value is None:
                t = self.type_of_annotation(a.left)
                return {"kind": "xnkGenericType", "genericTypeName": "Optional",
                        "genericBase": named("Optional"), "genericArgs": [t]}
        return None

    def elem_of(self, t):
        """The element type of a value of type `t` when iterated."""
        if t is None:
            return None
        if is_named(t, "str"):
            return named("str")
        if t.get("kind") == "xnkMapType":
            return t.get("keyType")
        if t.get("kind") == "xnkGenericType" and t.get("genericArgs") and \
           t.get("genericTypeName") in ("List", "list", "Set", "set", "Sequence", "Iterable",
                                         "FrozenSet", "Collection", "Iterator", "Tuple"):
            return t["genericArgs"][0]
        return None

    def bind_loop_var(self, target, it):
        """Type the names a loop over `it` binds (`enumerate`, `d.items()` included)."""
        scope = self.scopes[-1]
        if isinstance(target, ast.Name):
            if isinstance(it, ast.Call) and isinstance(it.func, ast.Name) and it.func.id == "range":
                scope[target.id] = named("int")
            else:
                scope[target.id] = self.elem_of(self.infer(it))
            return
        if isinstance(target, ast.Tuple) and len(target.elts) == 2 and \
           all(isinstance(x, ast.Name) for x in target.elts):
            a, b = target.elts
            if isinstance(it, ast.Call) and isinstance(it.func, ast.Name) and \
               it.func.id == "enumerate" and it.args:
                scope[a.id] = named("int")
                scope[b.id] = self.elem_of(self.infer(it.args[0]))
            elif isinstance(it, ast.Call) and isinstance(it.func, ast.Attribute) and \
                    it.func.attr == "items":
                m = self.infer(it.func.value)
                if m is not None and m.get("kind") == "xnkMapType":
                    scope[a.id] = m.get("keyType")
                    scope[b.id] = m.get("valueType")

    def infer(self, v):
        """The type of expression `v`, as far as this file says; None if unknown."""
        if isinstance(v, ast.Constant):
            if isinstance(v.value, bool):
                return named("bool")
            if isinstance(v.value, int):
                return named("int")
            if isinstance(v.value, float):
                return named("float")
            if isinstance(v.value, str):
                return named("str")
            return None
        if isinstance(v, ast.JoinedStr):
            return named("str")
        if isinstance(v, ast.Name):
            for s in reversed(self.scopes):
                if v.id in s and s[v.id] is not None:
                    return s[v.id]
            return None
        if isinstance(v, ast.BinOp):
            l, r = self.infer(v.left), self.infer(v.right)
            if isinstance(v.op, ast.Div):
                return named("float")
            if l and r and l.get("typeName") == r.get("typeName"):
                return l
            if l and r and {l.get("typeName"), r.get("typeName")} == {"int", "float"}:
                return named("float")
            return l or r
        if isinstance(v, ast.UnaryOp):
            return named("bool") if isinstance(v.op, ast.Not) else self.infer(v.operand)
        if isinstance(v, (ast.Compare, ast.BoolOp)):
            return named("bool")
        if isinstance(v, ast.IfExp):
            return self.infer(v.body) or self.infer(v.orelse)
        if isinstance(v, ast.List):
            el = self.infer(v.elts[0]) if v.elts else None
            return {"kind": "xnkGenericType", "genericTypeName": "List",
                    "genericBase": named("List"), "genericArgs": [el]} if el else None
        if isinstance(v, ast.Dict):
            if v.keys and v.keys[0] is not None:
                k, x = self.infer(v.keys[0]), self.infer(v.values[0])
                if k and x:
                    return {"kind": "xnkMapType", "keyType": k, "valueType": x}
            return None
        if isinstance(v, ast.Attribute) and isinstance(v.value, ast.Name) and \
           v.value.id == "self":
            return self.field_types.get(v.attr)
        if isinstance(v, ast.Subscript):
            t = self.infer(v.value)
            if isinstance(v.slice, ast.Slice):
                return t
            if t is not None and t.get("kind") == "xnkMapType":
                return t.get("valueType")
            return self.elem_of(t)
        if isinstance(v, (ast.ListComp, ast.SetComp, ast.GeneratorExp, ast.DictComp)):
            self.scopes.append({})
            for g in v.generators:
                self.bind_loop_var(g.target, g.iter)
            if isinstance(v, ast.DictComp):
                k, x = self.infer(v.key), self.infer(v.value)
                r = {"kind": "xnkMapType", "keyType": k, "valueType": x} if k and x else None
            else:
                r = list_of(self.infer(v.elt))
            self.scopes.pop()
            return r
        if isinstance(v, ast.Call) and isinstance(v.func, ast.Attribute):
            m = v.func.attr
            recv = self.infer(v.func.value)
            if isinstance(v.func.value, ast.Name) and v.func.value.id == "dict" and m == "fromkeys":
                e = self.elem_of(self.infer(v.args[0])) if v.args else None
                return {"kind": "xnkMapType", "keyType": e, "valueType": named("int")} if e else None
            if is_named(recv, "str"):
                if m in ("lower", "upper", "strip", "lstrip", "rstrip", "replace", "join",
                         "format", "casefold", "title", "capitalize", "zfill", "ljust", "rjust"):
                    return named("str")
                if m in ("split", "splitlines"):
                    return list_of(named("str"))
                if m in ("find", "index", "count", "rfind"):
                    return named("int")
                if m.startswith("is") or m in ("startswith", "endswith"):
                    return named("bool")
            if recv is not None and recv.get("kind") == "xnkMapType":
                if m == "get":
                    return recv.get("valueType")
                if m == "keys":
                    return list_of(recv.get("keyType"))
                if m == "values":
                    return list_of(recv.get("valueType"))
            if m == "copy":
                return recv
        if isinstance(v, ast.Call) and isinstance(v.func, ast.Name):
            f = v.func.id
            arg = self.infer(v.args[0]) if v.args else None
            if f in ("list", "sorted", "reversed", "set", "frozenset", "tuple") and v.args:
                if arg is not None and arg.get("kind") == "xnkMapType":
                    return list_of(arg.get("keyType"))
                return list_of(self.elem_of(arg))
            if f in ("max", "min") and len(v.args) == 1:
                return self.elem_of(arg)
            if f in ("max", "min", "abs"):
                return arg
            if f == "sum":
                return self.elem_of(arg)
            if f in ("str", "repr", "chr", "format"):
                return named("str")
            if f in ("int", "len", "ord", "round", "hash"):
                return named("int")
            if f in ("float", "abs") and f == "float":
                return named("float")
            if f in ("bool", "isinstance"):
                return named("bool")
            if f in self.classes:
                return named(f)
            if f in self.fn_returns and self.fn_returns[f] is not None:
                return self.fn_returns[f]
        return None

    # --- module -----------------------------------------------------------

    def module(self, tree):
        for n in tree.body:
            if isinstance(n, ast.ClassDef):
                self.classes.add(n.name)
            if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)):
                self.fn_returns[n.name] = self.type_of_annotation(n.returns)
        decls = []
        for n in tree.body:
            if isinstance(n, ast.If) and self.is_main_guard(n):
                continue   # `if __name__ == "__main__": main()`: fn main runs at start
            if isinstance(n, ast.Expr) and isinstance(n.value, ast.Call) and \
               isinstance(n.value.func, ast.Name) and n.value.func.id == "main":
                continue   # a bare `main()` at the end: likewise
            if isinstance(n, (ast.Import, ast.ImportFrom)):
                continue
            if isinstance(n, ast.Expr) and isinstance(n.value, ast.Constant) and \
               isinstance(n.value.value, str):
                continue   # a docstring
            d = self.module_decl(n)
            if d is not None:
                decls.append(d)
        return {"kind": "xnkFile", "fileName": self.filename, "sourceLang": "python",
                "moduleDecls": decls}

    @staticmethod
    def is_main_guard(n):
        t = n.test
        return isinstance(t, ast.Compare) and isinstance(t.left, ast.Name) and \
            t.left.id == "__name__"

    def module_decl(self, n):
        if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)):
            return self.function(n)
        if isinstance(n, ast.ClassDef):
            return self.class_def(n)
        if isinstance(n, (ast.Assign, ast.AnnAssign)):
            target = n.targets[0] if isinstance(n, ast.Assign) else n.target
            if isinstance(target, ast.Name) and n.value is not None:
                t = self.type_of_annotation(getattr(n, "annotation", None)) or self.infer(n.value)
                kind = "xnkConstDecl" if target.id.isupper() else "xnkVarDecl"
                d = {"kind": kind, "declName": target.id, "declType": t,
                     "initializer": self.expr(n.value)}
                if kind == "xnkConstDecl" and t is None:
                    d.pop("declType")
                return d
        return self.stmt(n)

    # --- classes and functions -----------------------------------------------

    def class_def(self, n):
        saved = self.in_class
        self.in_class = n
        members, fields = [], {}
        # fields: class-level annotations and assignments, then `self.x = ...` in methods
        for m in n.body:
            if isinstance(m, ast.AnnAssign) and isinstance(m.target, ast.Name):
                fields[m.target.id] = (self.type_of_annotation(m.annotation), m.value)
            elif isinstance(m, ast.Assign) and len(m.targets) == 1 and isinstance(m.targets[0], ast.Name):
                fields[m.targets[0].id] = (self.infer(m.value), m.value)
        saved_fields = self.field_types
        self.field_types = {k: t for k, (t, _) in fields.items() if t is not None}
        # `self.x = v` in the methods, in source order, each local typed by
        # its first assignment so `self.x = local` takes the local's type;
        # twice, so a field read before the method that sets it is typed
        for _ in range(2):
            for m in n.body:
                if isinstance(m, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    defaults = [None] * (len(m.args.args) - len(m.args.defaults)) + \
                        list(m.args.defaults)
                    params = {a.arg: self.type_of_annotation(a.annotation) or
                              (self.infer(d) if d is not None else None)
                              for a, d in zip(m.args.args, defaults)}
                    self.scopes.append(params)
                    self.collect_fields(m.body, fields)
                    self.scopes.pop()
        self.field_types = saved_fields
        for name, (t, init) in fields.items():
            members.append({"kind": "xnkFieldDecl", "fieldName": name,
                            "fieldType": t or named("object"),
                            "fieldInitializer": self.expr(init) if init is not None else None,
                            "fieldIsStatic": False, "fieldIsFinal": False,
                            "fieldIsPublic": not name.startswith("_"),
                            "fieldIsPrivate": name.startswith("_")})
        for m in n.body:
            if isinstance(m, (ast.FunctionDef, ast.AsyncFunctionDef)):
                members.append(self.function(m, method=True))
        self.in_class = saved
        return {"kind": "xnkClassDecl", "typeNameDecl": n.name,
                "baseTypes": [named(b.id) for b in n.bases if isinstance(b, ast.Name) and b.id != "object"],
                "members": members}

    def collect_fields(self, stmts, fields):
        scope = self.scopes[-1]
        for k in stmts:
            targets = []
            if isinstance(k, ast.Assign):
                targets = [(t, k.value, None) for t in k.targets]
            elif isinstance(k, ast.AnnAssign):
                targets = [(k.target, k.value, k.annotation)]
            elif isinstance(k, ast.For):
                self.bind_loop_var(k.target, k.iter)
            elif isinstance(k, ast.Expr) and isinstance(k.value, ast.Call):
                # `self.xs.append(x)`: a field first set to `[]` holds x's type
                c = k.value
                f = self_field(c.func.value) if isinstance(c.func, ast.Attribute) else None
                if f and c.func.attr in ("append", "add", "insert") and c.args and \
                   fields.get(f, (None,))[0] is None and f in fields:
                    x = self.infer(c.args[-1])
                    if x is not None:
                        fields[f] = (list_of(x), None)
                        self.field_types[f] = fields[f][0]
            for t, v, ann in targets:
                f = self_field(t.value) if isinstance(t, ast.Subscript) else None
                if f and f in fields and fields[f][0] is None and v is not None:
                    # `self.d[k] = v`: a field first set to `{}` maps k's type to v's
                    kt, vt = self.infer(t.slice), self.infer(v)
                    if kt is not None and vt is not None:
                        fields[f] = ({"kind": "xnkMapType", "keyType": kt, "valueType": vt}, None)
                        self.field_types[f] = fields[f][0]
                ty = self.type_of_annotation(ann) or (self.infer(v) if v is not None else None)
                if isinstance(t, ast.Name) and scope.get(t.id) is None:
                    scope[t.id] = ty
                if isinstance(t, ast.Attribute) and isinstance(t.value, ast.Name) and \
                   t.value.id == "self" and fields.get(t.attr, (None,))[0] is None:
                    fields[t.attr] = (ty, None)
                    if ty is not None:
                        self.field_types[t.attr] = ty
            for child in self.child_blocks(k):
                self.collect_fields(child, fields)

    def function(self, n, method=False):
        static = any(isinstance(d, ast.Name) and d.id in ("staticmethod", "classmethod")
                     for d in n.decorator_list)
        args = n.args.args
        params = []
        defaults = [None] * (len(args) - len(n.args.defaults)) + list(n.args.defaults)
        scope = {}
        for a, dv in zip(args, defaults):
            t = self.type_of_annotation(a.annotation)
            if t is None and dv is not None:
                t = self.infer(dv)
            scope[a.arg] = t
            params.append({"kind": "xnkParameter", "paramName": a.arg,
                           "paramType": t, "defaultValue": self.expr(dv) if dv is not None else None})
        saved = self.in_method
        self.in_method = method and not static
        self.scopes.append(scope)
        saved_pending = getattr(self, "pending_decl", set())
        body = self.function_body(n.body)
        self.pending_decl = saved_pending
        self.scopes.pop()
        self.in_method = saved
        return {"kind": "xnkFuncDecl", "funcName": n.name, "params": params,
                "returnType": self.type_of_annotation(n.returns),
                "body": body, "isAsync": isinstance(n, ast.AsyncFunctionDef),
                "funcIsStatic": static, "funcVisibility": "public"}

    def function_body(self, stmts):
        """The body, with locals first assigned inside a block declared up front."""
        scope = self.scopes[-1]
        top_first, nested_first = [], []
        seen = set(scope)

        def visit(ss, top):
            for s in ss:
                if isinstance(s, ast.For):
                    self.bind_loop_var(s.target, s.iter)
                for name in self.assigned_names(s):
                    if name not in seen:
                        seen.add(name)
                        (top_first if top else nested_first).append(name)
                for child in self.child_blocks(s):
                    visit(child, False)
        visit(stmts, True)
        hoisted = []
        for name in nested_first:
            t = self.first_assignment_type(stmts, name)
            scope[name] = t
            hoisted.append({"kind": "xnkVarDecl", "declName": name,
                            "declType": t or named("object"), "initializer": None})
        self.pending_decl = set(top_first)
        out = hoisted + [x for s in stmts for x in self.stmt_list(s)]
        return block(out)

    @staticmethod
    def child_blocks(s):
        if isinstance(s, (ast.If, ast.For, ast.While)):
            return [s.body, s.orelse]
        if isinstance(s, ast.Try):
            return [s.body, s.orelse, s.finalbody] + [h.body for h in s.handlers]
        if isinstance(s, ast.With):
            return [s.body]
        return []

    @staticmethod
    def assigned_names(s):
        """Names `s` itself binds (not inside its blocks)."""
        out = []

        def target(t):
            if isinstance(t, ast.Name):
                out.append(t.id)
            elif isinstance(t, (ast.Tuple, ast.List)):
                for e in t.elts:
                    target(e)
        if isinstance(s, ast.Assign):
            for t in s.targets:
                target(t)
        elif isinstance(s, (ast.AnnAssign, ast.AugAssign)):
            target(s.target)
        elif isinstance(s, ast.For):
            pass   # the loop variable is the loop's own
        return out

    def first_assignment_type(self, stmts, name):
        for s in ast.walk(ast.Module(body=stmts, type_ignores=[])):
            if isinstance(s, ast.AnnAssign) and isinstance(s.target, ast.Name) and s.target.id == name:
                return self.type_of_annotation(s.annotation)
            if isinstance(s, ast.Assign) and any(isinstance(t, ast.Name) and t.id == name for t in s.targets):
                t = self.infer(s.value)
                if t is not None:
                    return t
        return None

    # --- statements -----------------------------------------------------------

    def stmt_list(self, s):
        r = self.stmt(s)
        if r is None:
            return []
        return r if isinstance(r, list) else [r]

    def body(self, stmts):
        return block([x for s in stmts for x in self.stmt_list(s)])

    def stmt(self, s):
        if isinstance(s, ast.Expr):
            if isinstance(s.value, ast.Constant) and isinstance(s.value.value, str):
                return None   # a docstring
            if isinstance(s.value, ast.Yield):
                return {"kind": "xnkIteratorYield",
                        "iteratorYieldValue": self.expr(s.value.value) if s.value.value else None}
            if isinstance(s.value, ast.YieldFrom):
                return {"kind": "xnkIteratorDelegate", "iteratorDelegateExpr": self.expr(s.value.value)}
            return self.expr(s.value)
        if isinstance(s, ast.Return):
            return {"kind": "xnkReturnStmt", "returnExpr": self.expr(s.value) if s.value else None}
        if isinstance(s, ast.Assign):
            return self.assign(s.targets, s.value, None)
        if isinstance(s, ast.AnnAssign):
            if s.value is None:
                return None
            return self.assign([s.target], s.value, s.annotation)
        if isinstance(s, ast.AugAssign):
            op = AUGOPS.get(type(s.op))
            if isinstance(s.op, ast.FloorDiv):
                return {"kind": "xnkAsgn", "asgnLeft": self.expr(s.target),
                        "asgnRight": {"kind": "xnkBinaryExpr", "binaryLeft": self.expr(s.target),
                                      "binaryOp": "intdiv", "binaryRight": self.expr(s.value)}}
            return {"kind": "xnkBinaryExpr", "binaryLeft": self.expr(s.target),
                    "binaryOp": op, "binaryRight": self.expr(s.value)}
        if isinstance(s, ast.If):
            return self.if_stmt(s)
        if isinstance(s, ast.While):
            if s.orelse:
                self.warn("while ... else", s)
            return {"kind": "xnkWhileStmt", "whileCondition": self.expr(s.test),
                    "whileBody": self.body(s.body)}
        if isinstance(s, ast.For):
            if s.orelse:
                self.warn("for ... else", s)
            return {"kind": "xnkForeachStmt", "foreachVar": self.loop_var(s.target),
                    "foreachIter": self.expr(s.iter), "foreachBody": self.body(s.body)}
        if isinstance(s, ast.Break):
            return {"kind": "xnkBreakStmt"}
        if isinstance(s, ast.Continue):
            return {"kind": "xnkContinueStmt"}
        if isinstance(s, ast.Pass):
            return None
        if isinstance(s, ast.Raise):
            return {"kind": "xnkThrowStmt",
                    "throwExpr": self.expr(s.exc) if s.exc else {"kind": "xnkStringLit", "literalValue": "re-raise"}}
        if isinstance(s, ast.Assert):
            return {"kind": "xnkAssertStmt", "assertCond": self.expr(s.test),
                    "assertMsg": self.expr(s.msg) if s.msg else None}
        if isinstance(s, (ast.FunctionDef, ast.AsyncFunctionDef)):
            return self.function(s)
        if isinstance(s, ast.ClassDef):
            return self.class_def(s)
        if isinstance(s, ast.Try):
            catches = [{"kind": "xnkCatchStmt",
                        "catchType": self.type_of_annotation(h.type) if h.type is not None else None,
                        "catchVar": h.name, "catchBody": self.body(h.body)} for h in s.handlers]
            body = self.body(s.body)
            if s.orelse:
                body["blockBody"] += self.body(s.orelse)["blockBody"]
            return {"kind": "xnkTryStmt", "tryBody": body, "catchClauses": catches,
                    "finallyClause": {"kind": "xnkFinallyStmt", "finallyBody": self.body(s.finalbody)}
                    if s.finalbody else None}
        if isinstance(s, (ast.Import, ast.ImportFrom, ast.Global, ast.Nonlocal)):
            return None
        self.warn(type(s).__name__, s)
        return None

    def loop_var(self, t):
        if isinstance(t, ast.Name):
            return ident(t.id)
        if isinstance(t, (ast.Tuple, ast.List)):
            return {"kind": "xnkTupleExpr", "elements": [self.loop_var(e) for e in t.elts]}
        return self.expr(t)

    def if_stmt(self, s):
        elifs = []
        orelse = s.orelse
        while len(orelse) == 1 and isinstance(orelse[0], ast.If):
            e = orelse[0]
            elifs.append({"condition": self.expr(e.test), "body": self.body(e.body)})
            orelse = e.orelse
        return {"kind": "xnkIfStmt", "ifCondition": self.expr(s.test),
                "ifBody": self.body(s.body), "elifBranches": elifs,
                "elseBody": self.body(orelse) if orelse else None}

    def assign(self, targets, value, annotation):
        out = []
        for t in targets:
            if isinstance(t, ast.Name) and t.id in getattr(self, "pending_decl", set()) and self.scopes:
                self.pending_decl.discard(t.id)
                ty = self.type_of_annotation(annotation)
                inferred = ty or self.infer(value)
                self.scopes[-1][t.id] = inferred
                out.append({"kind": "xnkVarDecl", "declName": t.id, "declType": ty,
                            "initializer": self.expr(value)})
            elif isinstance(t, (ast.Tuple, ast.List)):
                for e in t.elts:
                    if isinstance(e, ast.Name) and e.id in getattr(self, "pending_decl", set()):
                        self.pending_decl.discard(e.id)
                        self.scopes[-1][e.id] = None
                        out.append({"kind": "xnkVarDecl", "declName": e.id,
                                    "declType": named("object"), "initializer": None})
                out.append({"kind": "xnkAsgn",
                            "asgnLeft": {"kind": "xnkTupleExpr", "elements": [self.expr(e) for e in t.elts]},
                            "asgnRight": self.expr(value)})
            else:
                out.append({"kind": "xnkAsgn", "asgnLeft": self.expr(t), "asgnRight": self.expr(value)})
        return out

    # --- expressions ----------------------------------------------------------

    def expr(self, v):
        if v is None:
            return None
        if isinstance(v, ast.Constant):
            x = v.value
            if x is None:
                return {"kind": "xnkNilLit"}
            if isinstance(x, bool):
                return {"kind": "xnkBoolLit", "boolValue": x}
            if isinstance(x, int):
                return {"kind": "xnkIntLit", "literalValue": str(x)}
            if isinstance(x, float):
                return {"kind": "xnkFloatLit", "literalValue": repr(x)}
            if isinstance(x, str):
                return {"kind": "xnkStringLit", "literalValue": x}
            return {"kind": "xnkStringLit", "literalValue": repr(x)}
        if isinstance(v, ast.Name):
            if v.id == "self" and self.in_method:
                return {"kind": "xnkThisExpr"}
            if v.id in ("True", "False"):
                return {"kind": "xnkBoolLit", "boolValue": v.id == "True"}
            return ident(v.id)
        if isinstance(v, ast.Attribute):
            return {"kind": "xnkMemberAccessExpr", "memberExpr": self.expr(v.value), "memberName": v.attr}
        if isinstance(v, ast.BinOp):
            return {"kind": "xnkBinaryExpr", "binaryLeft": self.expr(v.left),
                    "binaryOp": BINOPS.get(type(v.op), "add"), "binaryRight": self.expr(v.right)}
        if isinstance(v, ast.BoolOp):
            op = "and" if isinstance(v.op, ast.And) else "or"
            r = self.expr(v.values[0])
            for x in v.values[1:]:
                r = {"kind": "xnkBinaryExpr", "binaryLeft": r, "binaryOp": op, "binaryRight": self.expr(x)}
            return r
        if isinstance(v, ast.UnaryOp):
            return {"kind": "xnkUnaryExpr", "unaryOp": UNOPS[type(v.op)], "unaryOperand": self.expr(v.operand)}
        if isinstance(v, ast.Compare):
            # `a < b < c` is `a < b and b < c`
            r, left = None, v.left
            for op, right in zip(v.ops, v.comparators):
                c = {"kind": "xnkBinaryExpr", "binaryLeft": self.expr(left),
                     "binaryOp": CMPOPS[type(op)], "binaryRight": self.expr(right)}
                r = c if r is None else {"kind": "xnkBinaryExpr", "binaryLeft": r,
                                         "binaryOp": "and", "binaryRight": c}
                left = right
            return r
        if isinstance(v, ast.Call):
            args = [{"kind": "xnkArgument", "argValue": self.expr(a)} for a in v.args]
            for kw in v.keywords:
                args.append({"kind": "xnkArgument", "argName": kw.arg, "argValue": self.expr(kw.value)})
            callee = self.expr(v.func)
            call = {"kind": "xnkCallExpr", "callee": callee, "args": args}
            if isinstance(v.func, ast.Name) and v.func.id in self.classes:
                call["isConstructor"] = True
            return call
        if isinstance(v, ast.Subscript):
            if isinstance(v.slice, ast.Slice):
                sl = v.slice
                return {"kind": "xnkSliceExpr", "sliceExpr": self.expr(v.value),
                        "sliceStart": self.expr(sl.lower), "sliceEnd": self.expr(sl.upper),
                        "sliceStep": self.expr(sl.step)}
            return {"kind": "xnkIndexExpr", "indexExpr": self.expr(v.value), "indexArgs": [self.expr(v.slice)]}
        if isinstance(v, ast.List):
            return {"kind": "xnkSequenceLiteral", "elements": [self.expr(e) for e in v.elts]}
        if isinstance(v, ast.Tuple):
            return {"kind": "xnkTupleExpr", "elements": [self.expr(e) for e in v.elts]}
        if isinstance(v, ast.Set):
            return {"kind": "xnkSequenceLiteral", "elements": [self.expr(e) for e in v.elts]}
        if isinstance(v, ast.Dict):
            return {"kind": "xnkMapLiteral",
                    "entries": [{"kind": "xnkDictEntry", "key": self.expr(k), "value": self.expr(x)}
                                for k, x in zip(v.keys, v.values) if k is not None]}
        if isinstance(v, ast.IfExp):
            return {"kind": "xnkExternal_Ternary", "extTernaryCondition": self.expr(v.test),
                    "extTernaryThen": self.expr(v.body), "extTernaryElse": self.expr(v.orelse)}
        if isinstance(v, ast.JoinedStr):
            # f"a{x}b": "a" + str(x) + "b"
            parts = []
            for p in v.values:
                if isinstance(p, ast.Constant):
                    parts.append({"kind": "xnkStringLit", "literalValue": p.value})
                elif isinstance(p, ast.FormattedValue):
                    if p.format_spec is not None:
                        self.warn("f-string format spec", v)
                    parts.append({"kind": "xnkCallExpr", "callee": ident("str"),
                                  "args": [{"kind": "xnkArgument", "argValue": self.expr(p.value)}]})
            if not parts:
                return {"kind": "xnkStringLit", "literalValue": ""}
            r = parts[0]
            for p in parts[1:]:
                r = {"kind": "xnkBinaryExpr", "binaryLeft": r, "binaryOp": "add", "binaryRight": p}
            return r
        if isinstance(v, (ast.ListComp, ast.SetComp, ast.GeneratorExp, ast.DictComp)):
            fors = [{"kind": "xnkCompFor", "vars": [self.loop_var(g.target)],
                     "iter": self.expr(g.iter)} for g in v.generators]
            ifs = [self.expr(c) for g in v.generators for c in g.ifs]
            if isinstance(v, ast.DictComp):
                body = {"kind": "xnkDictEntry", "key": self.expr(v.key), "value": self.expr(v.value)}
            else:
                body = self.expr(v.elt)
            return {"kind": "xnkExternal_Comprehension", "extCompExpr": body,
                    "extCompFors": fors, "extCompIf": ifs}
        if isinstance(v, ast.Lambda):
            return {"kind": "xnkLambdaExpr",
                    "lambdaParams": [{"kind": "xnkParameter", "paramName": a.arg, "paramType": None,
                                      "defaultValue": None} for a in v.args.args],
                    "lambdaReturnType": None,
                    "lambdaBody": self.expr(v.body)}
        self.warn(type(v).__name__, v)
        return {"kind": "xnkIdentifier", "identName": "untranslated_" + type(v).__name__}

    def warn(self, what, node):
        self.warnings.append("line %s: %s not translated" % (getattr(node, "lineno", "?"), what))


SKIPPED_DIRS = {"node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__"}


def convert_path(path):
    """One file's XLang, and its warnings. A syntax error is raised."""
    with open(path, encoding="utf-8") as f:
        tree = ast.parse(f.read(), filename=path)
    c = Converter(os.path.basename(path))
    return c.module(tree), c.warnings


def reason(e):
    if isinstance(e, SyntaxError):
        return "syntax error at %s:%s: %s" % (e.lineno, e.offset, e.msg)
    return ("%s: %s" % (type(e).__name__, e)).replace("\n", " ")


def convert_dir(top, out):
    """Every .py file under `top`, each to `out`/REL.xljs. A file that fails
    is logged and counted; the run goes on. Returns the exit status."""
    files = []
    for d, dirs, names in os.walk(top):
        dirs[:] = sorted(n for n in dirs if not (n.startswith(".") or n in SKIPPED_DIRS))
        files += [os.path.relpath(os.path.join(d, n), top) for n in names if n.endswith(".py")]
    files.sort()
    failures = []
    for rel in files:
        try:
            tree, warnings = convert_path(os.path.join(top, rel))
            for w in warnings:
                print("%s: %s" % (rel, w), file=sys.stderr)
            dest = os.path.join(out, rel[:-3] + ".xljs")
            os.makedirs(os.path.dirname(dest) or ".", exist_ok=True)
            with open(dest, "w", encoding="utf-8") as f:
                json.dump(tree, f, indent=1)
                f.write("\n")
        except Exception as e:  # the file's failure, not the run's
            failures.append("%s: %s" % (rel, reason(e)))
            print("FAIL " + failures[-1], file=sys.stderr)
    print("%d files: %d converted, %d failed" % (len(files), len(files) - len(failures), len(failures)),
          file=sys.stderr)
    for m in failures:
        print("  " + m, file=sys.stderr)
    return 1 if failures else 0


def main():
    if len(sys.argv) not in (2, 3):
        print("\n".join(__doc__.strip().splitlines()[2:4]), file=sys.stderr)
        sys.exit(2)
    path = sys.argv[1]
    if os.path.isdir(path):
        sys.exit(convert_dir(path, sys.argv[2] if len(sys.argv) == 3 else path))
    if not os.path.isfile(path):
        print("%s: no such file or directory" % path, file=sys.stderr)
        sys.exit(2)
    try:
        out, warnings = convert_path(path)
    except Exception as e:
        print("%s: %s" % (path, reason(e)), file=sys.stderr)
        sys.exit(1)
    for w in warnings:
        print(w, file=sys.stderr)
    json.dump(out, sys.stdout, indent=1)
    print()


if __name__ == "__main__":
    main()
