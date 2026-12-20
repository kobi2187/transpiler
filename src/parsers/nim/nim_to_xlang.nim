## Nim to XLang: reads a Nim file with the Nim compiler's own parser (at run
## time, `compiler/parser`) and writes the XLang JSON that
## src/core/xlangtypes.nim defines. The tree is built as `XLangNode`s, so the
## compiler checks every kind's fields, and written with std/jsonutils, the
## library the loader reads it back with.
##
## How Nim's constructs are written in XLang:
## - A proc's result: a body that names `result` declares it first (at its
##   type's zero value) and returns it at the end; otherwise the body's last
##   expression is the value, pushed into the branches of a final `if`,
##   `case` or block, as Nim types them.
## - An `if`, `case` or block in an expression is computed into a variable,
##   assigned in each branch; an `if` of two plain values is a ternary.
## - `a..b` is the inclusive range, `a..<b` the range to b - 1, `countup` and
##   `countdown` likewise; `div` and `mod` are integer division and
##   remainder, `/` true division, `&` concatenation, `$x` x's text.
## - `inc x` / `dec x` are `x += 1` / `x -= 1`; `echo a, b` prints a's text
##   followed by b's, with nothing between.
## - `Rect(w: 2, h: 3)` constructs an object by field name; `(a, b)` and
##   `(name: n)` are tuples, `let (a, b) = t` unpacks one.
## - A parameter `x: var T` is passed by reference: a pointer, so a target
##   that copies values writes the callee's changes back.
## - Top-level statements and `when isMainModule:` are the program's main.
##
## Usage: nim_to_xlang <input.nim>   (XLang JSON on stdout)

import std/[algorithm, json, jsonutils, options, os, strutils, sets]
import compiler/[parser, idents, options as copts, ast, lineinfos, msgs, pathutils]
import ../../core/xlangtypes

# =============================================================================
# Small builders
# =============================================================================

proc ident(name: string): XLangNode = XLangNode(kind: xnkIdentifier, identName: name)
proc named(name: string): XLangNode = XLangNode(kind: xnkNamedType, typeName: name)
proc blk(stmts: seq[XLangNode]): XLangNode = XLangNode(kind: xnkBlockStmt, blockBody: stmts)
proc ret(v: Option[XLangNode]): XLangNode = XLangNode(kind: xnkReturnStmt, returnExpr: v)
proc asgn(l, r: XLangNode): XLangNode = XLangNode(kind: xnkAsgn, asgnLeft: l, asgnRight: r)
proc intLit(v: string): XLangNode = XLangNode(kind: xnkIntLit, literalValue: v)
proc strLit(v: string): XLangNode = XLangNode(kind: xnkStringLit, literalValue: v)
proc binary(op: BinaryOp, l, r: XLangNode): XLangNode =
  XLangNode(kind: xnkBinaryExpr, binaryOp: op, binaryLeft: l, binaryRight: r)
proc call(callee: XLangNode, args: seq[XLangNode], ctor = false): XLangNode =
  XLangNode(kind: xnkCallExpr, callee: callee, args: args, isConstructor: ctor)
proc member(e: XLangNode, name: string): XLangNode =
  XLangNode(kind: xnkMemberAccessExpr, memberExpr: e, memberName: name)
proc ifStmt(c, body: XLangNode, els: Option[XLangNode]): XLangNode =
  XLangNode(kind: xnkIfStmt, ifCondition: c, ifBody: body, elseBody: els)

var src: string   # the file's text, for an unknown node's source
var userProcs: HashSet[string]   # the file's own procs: `inc` may be one of them
var refTypes: HashSet[string]    # the file's `ref object` types: references wherever they go

proc unknown(n: PNode, why = ""): XLangNode =
  XLangNode(kind: xnkUnknown, unknownData: (if why.len > 0: why & ": " else: "") & $n.kind)

proc name(n: PNode): string =
  ## An identifier's text, through `*` export marks, backquotes and pragmas.
  case n.kind
  of nkIdent: n.ident.s
  of nkSym: n.sym.name.s
  of nkPostfix: name(n[1])          # `name*`
  of nkAccQuoted:
    var s = ""
    for c in n: s.add name(c)
    s
  of nkPragmaExpr: name(n[0])
  of nkDotExpr: name(n[0]) & "." & name(n[1])
  else: ""

proc isEmpty(n: PNode): bool = n.isNil or n.kind == nkEmpty

# =============================================================================
# Types
# =============================================================================

proc convType(n: PNode): XLangNode
proc expr(n: PNode): XLangNode

proc genericType(base: string, args: seq[XLangNode]): XLangNode =
  XLangNode(kind: xnkGenericType, genericTypeName: base, genericArgs: args)

proc convType(n: PNode): XLangNode =
  if n.isEmpty: return nil
  case n.kind
  of nkIdent, nkSym, nkAccQuoted: named(name(n))
  of nkDotExpr: named(name(n))
  of nkBracketExpr:
    let base = name(n[0])
    var args: seq[XLangNode]
    for i in 1 ..< n.len: args.add convType(n[i])
    if base == "array" and n.len == 3:
      # `array[N, T]` (N a count or a range, `0..3`): its size when it is a count
      let size = if n[1].kind in {nkIntLit .. nkUInt64Lit, nkIdent, nkSym}: some(expr(n[1]))
                 else: none(XLangNode)
      XLangNode(kind: xnkArrayType, elementType: convType(n[2]), arraySize: size)
    elif base in ["Table", "TableRef", "OrderedTable", "OrderedTableRef"] and args.len == 2:
      XLangNode(kind: xnkMapType, keyType: args[0], valueType: args[1])
    else:
      genericType(base, args)
  of nkVarTy:
    # `var T`: passed by reference
    XLangNode(kind: xnkPointerType, referentType: convType(n[0]))
  of nkRefTy, nkPtrTy: convType(n[0])
  of nkTupleTy, nkTupleClassTy:
    var els: seq[XLangNode]
    for d in n:
      if d.kind == nkIdentDefs:
        for i in 0 ..< d.len - 2:
          els.add XLangNode(kind: xnkParameter, paramName: name(d[i]), paramType: some(convType(d[^2])))
    XLangNode(kind: xnkTupleType, tupleTypeElements: els)
  of nkProcTy:
    var ps: seq[XLangNode]
    let fp = n[0]
    for i in 1 ..< fp.len:
      let d = fp[i]
      for j in 0 ..< d.len - 2: ps.add convType(d[^2])
    XLangNode(kind: xnkFuncType, funcParams: ps,
              funcReturnType: if fp[0].isEmpty: none(XLangNode) else: some(convType(fp[0])))
  of nkPar, nkTupleConstr:
    # `(int, int)`: a tuple type
    if n.len == 1 and n.kind == nkPar: convType(n[0])
    else:
      var els: seq[XLangNode]
      for c in n: els.add XLangNode(kind: xnkParameter, paramType: some(convType(c)))
      XLangNode(kind: xnkTupleType, tupleTypeElements: els)
  else: named("Any")

proc paramType(n: PNode): XLangNode =
  ## A parameter's type: `var T`, and a `ref object` type, are references
  ## (a pointer, which a target that copies values writes back through).
  let t = convType(n)
  if n.kind in {nkIdent, nkSym, nkAccQuoted} and name(n) in refTypes:
    return XLangNode(kind: xnkPointerType, referentType: t)
  t

# =============================================================================
# Expressions and statements
# =============================================================================

proc stmts(n: PNode): seq[XLangNode]
proc stmtsValue(n: PNode, sink: proc (v: XLangNode): XLangNode): seq[XLangNode]
proc blockOf(n: PNode): XLangNode = blk(stmts(n))

var tempCount = 0
proc fresh(base: string): string =
  inc tempCount
  base & $tempCount

const binOps = [("+", opAdd), ("-", opSub), ("*", opMul), ("/", opDiv), ("div", opIntDiv),
                ("mod", opMod), ("&", opConcat), ("==", opEqual), ("!=", opNotEqual),
                ("<", opLess), ("<=", opLessEqual), (">", opGreater), (">=", opGreaterEqual),
                ("and", opLogicalAnd), ("or", opLogicalOr), ("xor", opBitXor),
                ("shl", opShiftLeft), ("shr", opShiftRight), ("in", opIn), ("notin", opNotIn),
                ("is", opIs), ("+=", opAddAssign), ("-=", opSubAssign), ("*=", opMulAssign),
                ("/=", opDivAssign), ("&=", opConcatAssign), ("..", opRange)]

proc binOpOf(s: string): Option[BinaryOp] =
  for (k, v) in binOps:
    if k == s: return some(v)
  none(BinaryOp)

proc isSimple(n: PNode): bool =
  ## An expression that needs no statements: not an `if`, `case`, block or
  ## statement list (unless that holds one simple expression).
  case n.kind
  of nkStmtList, nkStmtListExpr:
    n.len == 1 and isSimple(n[0])
  of nkIfExpr, nkIfStmt:
    for b in n:
      if b.len == 0 or not isSimple(b[^1]): return false
    n[^1].kind in {nkElse, nkElseExpr}
  of nkCaseStmt, nkBlockStmt, nkBlockExpr, nkTryStmt, nkWhileStmt, nkForStmt: false
  else: true

proc single(n: PNode): PNode =
  if n.kind in {nkStmtList, nkStmtListExpr} and n.len == 1: single(n[0]) else: n

proc ifValue(n: PNode): XLangNode =
  ## `if a: x elif b: y else: z` of plain values: nested ternaries.
  var acc: XLangNode = nil
  for i in countdown(n.len - 1, 0):
    let b = n[i]
    if b.kind in {nkElse, nkElseExpr}:
      acc = expr(single(b[0]))
    else:
      acc = XLangNode(kind: xnkExternal_Ternary, extTernaryCondition: expr(b[0]),
                      extTernaryThen: expr(single(b[1])), extTernaryElse: acc)
  acc

proc argsOf(n: PNode, start = 1): seq[XLangNode] =
  for i in start ..< n.len:
    let a = n[i]
    if a.kind == nkExprEqExpr:
      result.add XLangNode(kind: xnkArgument, argName: some(name(a[0])), argValue: expr(a[1]))
    else:
      result.add expr(a)

proc rangeOf(lo, hi: XLangNode, exclusive: bool): XLangNode =
  binary(opRange, lo, if exclusive: binary(opSub, hi, intLit("1")) else: hi)

proc interp(parts: seq[XLangNode]): XLangNode =
  ## The text of each part, one after another (`echo a, b`, `&` of `$`s).
  var flags: seq[bool]
  for p in parts: flags.add(p.kind != xnkStringLit)
  XLangNode(kind: xnkExternal_StringInterp, extInterpParts: parts, extInterpIsExpr: flags)

proc callExpr(n: PNode): XLangNode =
  let callee = n[0]
  let cname = if callee.kind in {nkIdent, nkAccQuoted, nkSym}: name(callee) else: ""
  case cname
  of "echo":
    var parts: seq[XLangNode]
    for i in 1 ..< n.len: parts.add expr(n[i])
    return call(ident("echo"), @[interp(parts)])
  of "inc", "dec":
    if n.len in 2..3 and cname notin userProcs:
      let by = if n.len == 3: expr(n[2]) else: intLit("1")
      return binary(if cname == "inc": opAddAssign else: opSubAssign, expr(n[1]), by)
  of "countup", "countdown":
    if n.len == 3:
      # `countdown(a, b)`: a down to b
      if cname == "countup": return rangeOf(expr(n[1]), expr(n[2]), false)
      return call(ident("countdown"), argsOf(n))
  of "$":
    if n.len == 2: return call(ident("$"), @[expr(n[1])])
  of "len", "high", "low", "ord", "chr", "abs", "min", "max", "toFloat", "toInt", "float",
     "int", "string":
    discard
  else: discard
  if callee.kind == nkDotExpr:
    return call(member(expr(callee[0]), name(callee[1])), argsOf(n))
  if callee.kind == nkBracketExpr:
    # `newSeq[int](n)`, `initTable[string, int]()`: a generic call
    return call(expr(callee[0]), argsOf(n))
  call(expr(callee), argsOf(n))

proc lambda(n: PNode): XLangNode =
  let fp = n[paramsPos]
  var ps: seq[XLangNode]
  for i in 1 ..< fp.len:
    let d = fp[i]
    for j in 0 ..< d.len - 2:
      ps.add XLangNode(kind: xnkParameter, paramName: name(d[j]),
                       paramType: if d[^2].isEmpty: none(XLangNode) else: some(convType(d[^2])),
                       defaultValue: if d[^1].isEmpty: none(XLangNode) else: some(expr(d[^1])))
  let body = n[bodyPos]
  let b = if isSimple(body): expr(single(body))
          else: blk(stmtsValue(body, proc (v: XLangNode): XLangNode = ret(some(v))))
  XLangNode(kind: xnkLambdaExpr, lambdaParams: ps,
            lambdaReturnType: if fp[0].isEmpty: none(XLangNode) else: some(convType(fp[0])),
            lambdaBody: b)

proc expr(n: PNode): XLangNode =
  case n.kind
  of nkIdent, nkSym, nkAccQuoted:
    let s = name(n)
    case s
    of "true": XLangNode(kind: xnkBoolLit, boolValue: true)
    of "false": XLangNode(kind: xnkBoolLit, boolValue: false)
    of "result": ident("result")
    else: ident(s)
  of nkCharLit: XLangNode(kind: xnkCharLit, literalValue: $char(n.intVal))
  of nkIntLit .. nkUInt64Lit: intLit($n.intVal)
  of nkFloatLit .. nkFloat128Lit: XLangNode(kind: xnkFloatLit, literalValue: $n.floatVal)
  of nkStrLit .. nkTripleStrLit: strLit(n.strVal)
  of nkNilLit: XLangNode(kind: xnkNilLit)
  of nkPar:
    if n.len == 1 and n[0].kind != nkExprColonExpr: expr(n[0])
    else:
      var els: seq[XLangNode]
      for c in n: els.add expr(if c.kind == nkExprColonExpr: c[1] else: c)
      XLangNode(kind: xnkTupleExpr, elements: els)
  of nkTupleConstr:
    var els: seq[XLangNode]
    for c in n: els.add expr(if c.kind == nkExprColonExpr: c[1] else: c)
    XLangNode(kind: xnkTupleExpr, elements: els)
  of nkBracket:
    var els: seq[XLangNode]
    for c in n: els.add expr(c)
    XLangNode(kind: xnkSequenceLiteral, elements: els)
  of nkTableConstr:
    var es: seq[XLangNode]
    for c in n:
      if c.kind == nkExprColonExpr:
        es.add XLangNode(kind: xnkDictEntry, key: expr(c[0]), value: expr(c[1]))
    XLangNode(kind: xnkMapLiteral, entries: es)
  of nkInfix:
    let op = name(n[0])
    case op
    of "..<": rangeOf(expr(n[1]), expr(n[2]), true)
    of "..": rangeOf(expr(n[1]), expr(n[2]), false)
    of "%%", "/%": binary(opMod, expr(n[1]), expr(n[2]))
    else:
      let b = binOpOf(op)
      if b.isSome: binary(b.get, expr(n[1]), expr(n[2]))
      else: call(ident(op), @[expr(n[1]), expr(n[2])])
  of nkPrefix:
    let op = name(n[0])
    case op
    of "-": XLangNode(kind: xnkUnaryExpr, unaryOp: opNegate, unaryOperand: expr(n[1]))
    of "+": expr(n[1])
    of "not": XLangNode(kind: xnkUnaryExpr, unaryOp: opNot, unaryOperand: expr(n[1]))
    of "$": call(ident("$"), @[expr(n[1])])
    of "@":
      # `@[1, 2]`: a seq of the array's elements
      expr(n[1])
    else: call(ident(op), @[expr(n[1])])
  of nkCall, nkCommand, nkCallStrLit: callExpr(n)
  of nkDotExpr:
    member(expr(n[0]), name(n[1]))
  of nkBracketExpr:
    var idx: seq[XLangNode]
    for i in 1 ..< n.len: idx.add expr(n[i])
    XLangNode(kind: xnkIndexExpr, indexExpr: expr(n[0]), indexArgs: idx)
  of nkObjConstr:
    # `Rect(w: 2, h: 3)`: the object by field name
    var args: seq[XLangNode]
    for i in 1 ..< n.len:
      let c = n[i]
      if c.kind == nkExprColonExpr:
        args.add XLangNode(kind: xnkArgument, argName: some(name(c[0])), argValue: expr(c[1]))
    call(convType(n[0]), args, ctor = true)
  of nkIfExpr, nkIfStmt:
    if isSimple(n): ifValue(n) else: unknown(n, "an if whose branches have statements, as a value")
  of nkStmtListExpr, nkStmtList:
    if n.len == 1: expr(n[0]) else: unknown(n, "statements as a value")
  of nkLambda, nkDo: lambda(n)
  of nkCast, nkConv, nkHiddenStdConv:
    expr(n[1])
  of nkDerefExpr, nkHiddenDeref, nkAddr, nkHiddenAddr: expr(n[0])
  of nkCurly:
    var els: seq[XLangNode]
    for c in n: els.add expr(c)
    XLangNode(kind: xnkSequenceLiteral, elements: els)
  of nkAsgn: asgn(expr(n[0]), expr(n[1]))
  else: unknown(n)

# --- statements ---------------------------------------------------------------------

proc varSection(n: PNode, mutable: bool): seq[XLangNode]

proc statementsOf(n: PNode): seq[PNode] =
  if n.kind in {nkStmtList, nkStmtListExpr}:
    for c in n: result.add c
  elif not n.isEmpty:
    result.add n

proc valueStmts(n: PNode, sink: proc (v: XLangNode): XLangNode): seq[XLangNode]

proc stmtsValue(n: PNode, sink: proc (v: XLangNode): XLangNode): seq[XLangNode] =
  ## The statements of `n`; its last one's value handed to `sink`.
  let ss = statementsOf(n)
  for i, s in ss:
    if i == ss.len - 1: result.add valueStmts(s, sink)
    else: result.add stmts(s)

proc isEffect(n: PNode): bool =
  ## A statement done for its effect: it has no value to hand on.
  case n.kind
  of nkAsgn, nkWhileStmt, nkForStmt, nkReturnStmt, nkRaiseStmt, nkDiscardStmt, nkBreakStmt,
     nkContinueStmt, nkVarSection, nkLetSection, nkConstSection, nkProcDef, nkFuncDef,
     nkTypeSection, nkEmpty, nkCommentStmt, nkImportStmt: true
  of nkCall, nkCommand:
    name(n[0]) in ["echo", "inc", "dec", "add", "write", "writeLine", "assert", "doAssert",
                   "quit", "del", "delete", "insert", "incl", "excl", "sort", "reverse"] or
      (n[0].kind == nkDotExpr and name(n[0][1]) in ["add", "insert", "del", "delete", "incl", "excl",
                                                     "sort", "reverse", "setLen"])
  of nkInfix:
    name(n[0]) in ["+=", "-=", "*=", "/=", "&="]
  of nkIfStmt:
    n[^1].kind notin {nkElse, nkElseExpr}
  else: false

proc caseStmt(n: PNode, sink: Option[proc (v: XLangNode): XLangNode]): XLangNode

proc branchBody(n: PNode, sink: Option[proc (v: XLangNode): XLangNode]): XLangNode =
  if sink.isSome: blk(stmtsValue(n, sink.get)) else: blockOf(n)

proc ifChain(n: PNode, sink: Option[proc (v: XLangNode): XLangNode]): XLangNode =
  ## `if/elif/else`: nested ifs in the else branches.
  var acc = none(XLangNode)
  for i in countdown(n.len - 1, 0):
    let b = n[i]
    if b.kind in {nkElse, nkElseExpr}:
      acc = some(branchBody(b[0], sink))
    else:
      let s = ifStmt(expr(b[0]), branchBody(b[1], sink), acc)
      acc = some(s)
  acc.get

proc valueStmts(n: PNode, sink: proc (v: XLangNode): XLangNode): seq[XLangNode] =
  case n.kind
  of nkIfStmt, nkIfExpr:
    if isEffect(n): stmts(n) else: @[ifChain(n, some(sink))]
  of nkCaseStmt: @[caseStmt(n, some(sink))]
  of nkStmtList, nkStmtListExpr: stmtsValue(n, sink)
  of nkBlockStmt, nkBlockExpr: @[blk(stmtsValue(n[1], sink))]
  of nkPar:
    if n.len == 1: valueStmts(n[0], sink) else: @[sink(expr(n))]
  else:
    if isEffect(n): stmts(n) else: @[sink(expr(n))]

proc caseStmt(n: PNode, sink: Option[proc (v: XLangNode): XLangNode]): XLangNode =
  ## `case x of a, b: ... of c..d: ... else: ...`: a match, its arms in order.
  var arms: seq[XLangNode]
  for i in 1 ..< n.len:
    let b = n[i]
    case b.kind
    of nkOfBranch:
      var alts: seq[XLangNode]
      for j in 0 ..< b.len - 1:
        let v = b[j]
        if v.kind == nkRange or (v.kind == nkInfix and name(v[0]) == ".."):
          alts.add binary(opRange, expr(v[^2]), expr(v[^1]))
        elif v.kind in {nkIdent, nkSym}:
          alts.add XLangNode(kind: xnkVariantPattern, patVariantName: name(v))
        else:
          alts.add expr(v)
      let pat = if alts.len == 1: alts[0] else: XLangNode(kind: xnkOrPattern, orAlternatives: alts)
      arms.add XLangNode(kind: xnkMatchArm, armPattern: pat, armBody: branchBody(b[^1], sink))
    of nkElifBranch:
      arms.add XLangNode(kind: xnkMatchArm, armPattern: XLangNode(kind: xnkWildcardPattern),
                         armGuard: some(expr(b[0])), armBody: branchBody(b[1], sink))
    of nkElse:
      arms.add XLangNode(kind: xnkMatchArm, armPattern: XLangNode(kind: xnkWildcardPattern),
                         armBody: branchBody(b[0], sink))
    else: discard
  XLangNode(kind: xnkMatchStmt, matchSubject: expr(n[0]), matchArms: arms)

proc forStmt(n: PNode): XLangNode =
  ## `for x in xs`, `for i, x in xs` (an index and an element), `for k, v
  ## in t.pairs`.
  let iterN = n[^2]
  let body = blockOf(n[^1])
  var iter = expr(iterN)
  if iterN.kind in {nkCall, nkCommand, nkDotExpr} and iterN.len >= 1:
    # `xs.items`, `pairs(t)`: the collection itself, which a loop visits
    let callee = if iterN.kind == nkDotExpr: iterN[1] else: iterN[0]
    let target = if iterN.kind == nkDotExpr: iterN[0]
                 elif iterN.len >= 2: iterN[1] else: nil
    if target != nil and name(callee) in ["items", "mitems", "pairs", "mpairs", "keys", "values"]:
      iter = expr(target)
      if name(callee) == "keys": iter = call(member(expr(target), "keys"), @[])
      if name(callee) == "values": iter = call(member(expr(target), "values"), @[])
  let vars = n.len - 2
  let v = if vars == 1: ident(name(n[0]))
          else: XLangNode(kind: xnkTupleExpr, elements: @[ident(name(n[0])), ident(name(n[1]))])
  XLangNode(kind: xnkForeachStmt, foreachVar: v, foreachIter: iter, foreachBody: body)

proc tryStmt(n: PNode): XLangNode =
  var clauses: seq[XLangNode]
  var fin = none(XLangNode)
  for i in 1 ..< n.len:
    let b = n[i]
    if b.kind == nkExceptBranch:
      var t = none(XLangNode)
      var v = none(string)
      if b.len > 1:
        let e = b[0]
        if e.kind == nkInfix and name(e[0]) == "as":
          t = some(convType(e[1]))
          v = some(name(e[2]))
        else:
          t = some(convType(e))
      clauses.add XLangNode(kind: xnkCatchStmt, catchType: t, catchVar: v, catchBody: blockOf(b[^1]))
    elif b.kind == nkFinally:
      fin = some(XLangNode(kind: xnkFinallyStmt, finallyBody: blockOf(b[0])))
  XLangNode(kind: xnkTryStmt, tryBody: blockOf(n[0]), catchClauses: clauses, finallyClause: fin)

proc stmts(n: PNode): seq[XLangNode] =
  case n.kind
  of nkEmpty, nkCommentStmt, nkPragma, nkImportStmt, nkFromStmt, nkIncludeStmt, nkExportStmt: @[]
  of nkStmtList, nkStmtListExpr:
    var r: seq[XLangNode]
    for c in n: r.add stmts(c)
    r
  of nkVarSection: varSection(n, true)
  of nkLetSection, nkConstSection: varSection(n, false)
  of nkAsgn: @[asgn(expr(n[0]), expr(n[1]))]
  of nkIfStmt: @[ifChain(n, none(proc (v: XLangNode): XLangNode))]
  of nkWhenStmt:
    # `when cond:` of a constant cond the compiler decides; the first branch
    # that is not `defined(...)` is kept
    for b in n:
      if b.kind == nkElifBranch and name(b[0]) == "isMainModule": return stmts(b[1])
    if n.len > 0 and n[^1].kind == nkElse: stmts(n[^1][0]) else: @[]
  of nkCaseStmt: @[caseStmt(n, none(proc (v: XLangNode): XLangNode))]
  of nkWhileStmt:
    @[XLangNode(kind: xnkWhileStmt, whileCondition: expr(n[0]), whileBody: blockOf(n[1]))]
  of nkForStmt: @[forStmt(n)]
  of nkBlockStmt, nkBlockExpr:
    let body = blockOf(n[1])
    if n[0].isEmpty: @[body]
    else: @[XLangNode(kind: xnkLabeledStmt, labelName: name(n[0]), labeledStmt: body)]
  of nkBreakStmt:
    @[XLangNode(kind: xnkBreakStmt, label: if n[0].isEmpty: none(string) else: some(name(n[0])))]
  of nkContinueStmt: @[XLangNode(kind: xnkContinueStmt)]
  of nkReturnStmt:
    @[ret(if n[0].isEmpty: none(XLangNode) else: some(expr(n[0])))]
  of nkDiscardStmt:
    if n[0].isEmpty: @[] else: @[expr(n[0])]
  of nkRaiseStmt: @[XLangNode(kind: xnkThrowStmt, throwExpr: expr(n[0]))]
  of nkTryStmt: @[tryStmt(n)]
  of nkProcDef, nkFuncDef: @[]   # a nested proc: handled with closures, not here
  else: @[expr(n)]

proc varSection(n: PNode, mutable: bool): seq[XLangNode] =
  for d in n:
    case d.kind
    of nkIdentDefs, nkConstDef:
      let t = if d[^2].isEmpty: none(XLangNode) else: some(convType(d[^2]))
      for i in 0 ..< d.len - 2:
        let nm = name(d[i])
        let v = d[^1]
        if not v.isEmpty and not isSimple(v):
          # a value that needs statements: declared, then assigned in each branch
          result.add XLangNode(kind: xnkVarDecl, declName: nm, declType: t)
          result.add valueStmts(v, proc (x: XLangNode): XLangNode = asgn(ident(nm), x))
        else:
          let init = if v.isEmpty: none(XLangNode) else: some(expr(single(v)))
          if mutable:
            result.add XLangNode(kind: xnkVarDecl, declName: nm, declType: t, initializer: init)
          else:
            result.add XLangNode(kind: xnkLetDecl, declName: nm, declType: t, initializer: init)
    of nkVarTuple:
      # `let (a, b) = t`
      var targets: seq[XLangNode]
      for i in 0 ..< d.len - 2: targets.add ident(name(d[i]))
      result.add XLangNode(kind: xnkTupleUnpacking, unpackTargets: targets, unpackExpr: expr(d[^1]))
    else: discard

# =============================================================================
# Declarations
# =============================================================================

proc mentionsResult(n: PNode): bool =
  if n.isNil: return false
  if n.kind == nkIdent and n.ident.s == "result": return true
  if n.kind in {nkProcDef, nkFuncDef, nkLambda, nkDo}: return false
  for c in n:
    if mentionsResult(c): return true
  false

proc params(fp: PNode): seq[XLangNode] =
  for i in 1 ..< fp.len:
    let d = fp[i]
    for j in 0 ..< d.len - 2:
      result.add XLangNode(kind: xnkParameter, paramName: name(d[j]),
                           paramType: if d[^2].isEmpty: none(XLangNode) else: some(paramType(d[^2])),
                           defaultValue: if d[^1].isEmpty: none(XLangNode) else: some(expr(d[^1])))

proc genericParams(gp: PNode): seq[XLangNode] =
  if gp.isEmpty: return
  for d in gp:
    for j in 0 ..< d.len - 2:
      result.add XLangNode(kind: xnkGenericParameter, genericParamName: name(d[j]))

proc procBody(n: PNode): XLangNode =
  ## A proc's body. One that names `result` declares it at its type's zero
  ## value and returns it at the end; otherwise the last expression is the
  ## value.
  let fp = n[paramsPos]
  let body = n[bodyPos]
  if fp[0].isEmpty or body.isEmpty: return blockOf(body)
  if mentionsResult(body):
    var ss = @[XLangNode(kind: xnkVarDecl, declName: "result", declType: some(convType(fp[0])))]
    ss.add stmts(body)
    # a bare `return` returns `result`
    proc fixReturns(x: XLangNode) =
      if x.isNil: return
      if x.kind == xnkReturnStmt and x.returnExpr.isNone: x.returnExpr = some(ident("result"))
    for s in ss:
      var stack = @[s]
      while stack.len > 0:
        let x = stack.pop()
        if x.isNil: continue
        fixReturns(x)
        case x.kind
        of xnkBlockStmt: stack.add x.blockBody
        of xnkIfStmt:
          stack.add x.ifBody
          if x.elseBody.isSome: stack.add x.elseBody.get
        of xnkWhileStmt: stack.add x.whileBody
        of xnkForeachStmt: stack.add x.foreachBody
        of xnkMatchStmt:
          for a in x.matchArms: stack.add a.armBody
        of xnkLabeledStmt: stack.add x.labeledStmt
        of xnkTryStmt:
          stack.add x.tryBody
          for c in x.catchClauses: stack.add c.catchBody
        else: discard
    ss.add ret(some(ident("result")))
    return blk(ss)
  blk(stmtsValue(body, proc (v: XLangNode): XLangNode = ret(some(v))))

proc procDecl(n: PNode): XLangNode =
  let fp = n[paramsPos]
  XLangNode(kind: xnkFuncDecl, funcName: name(n[namePos]), params: params(fp),
            returnType: if fp[0].isEmpty: some(named("void")) else: some(convType(fp[0])),
            body: procBody(n), funcVisibility: "public",
            funcGenericParams: genericParams(n[genericParamsPos]))

proc typeDef(d: PNode): XLangNode =
  ## `T = object ...`, `T = ref object of Base ...`, `T = enum ...`,
  ## `T = distinct int`, `T = seq[int]`.
  let nm = name(d[0])
  var body = d[2]
  if body.kind in {nkRefTy, nkPtrTy}: body = body[0]
  case body.kind
  of nkObjectTy:
    var bases: seq[XLangNode]
    if not body[1].isEmpty and body[1].kind == nkOfInherit: bases.add convType(body[1][0])
    var fields: seq[XLangNode]
    if not body[2].isEmpty:
      for f in body[2]:
        if f.kind == nkIdentDefs:
          for i in 0 ..< f.len - 2:
            fields.add XLangNode(kind: xnkFieldDecl, fieldName: name(f[i]), fieldType: convType(f[^2]),
                                 fieldInitializer: if f[^1].isEmpty: none(XLangNode) else: some(expr(f[^1])),
                                 fieldIsPublic: true)
    XLangNode(kind: xnkClassDecl, typeNameDecl: nm, baseTypes: bases, members: fields, typeIsPublic: true)
  of nkEnumTy:
    var ms: seq[XLangNode]
    for i in 1 ..< body.len:
      let m = body[i]
      if m.kind == nkEnumFieldDef:
        ms.add XLangNode(kind: xnkEnumMember, enumMemberName: name(m[0]), enumMemberValue: some(expr(m[1])))
      else:
        ms.add XLangNode(kind: xnkEnumMember, enumMemberName: name(m))
    XLangNode(kind: xnkEnumDecl, enumName: nm, enumMembers: ms, enumIsPublic: true)
  of nkDistinctTy:
    XLangNode(kind: xnkTypeAlias, aliasName: nm, aliasTarget: convType(body[0]))
  else:
    XLangNode(kind: xnkTypeAlias, aliasName: nm, aliasTarget: convType(body))

proc convertFile(root: PNode, file: string): XLangNode =
  var decls, main: seq[XLangNode]
  var hasMain = false
  for s in root:
    if s.kind in {nkProcDef, nkFuncDef} and name(s[namePos]) == "main": hasMain = true
    if s.kind in {nkProcDef, nkFuncDef, nkMethodDef}: userProcs.incl name(s[namePos])
    if s.kind == nkTypeSection:
      for d in s:
        if d.kind == nkTypeDef and d[2].kind == nkRefTy: refTypes.incl name(d[0])
  for s in root:
    case s.kind
    of nkProcDef, nkFuncDef, nkMethodDef, nkIteratorDef:
      if s.kind == nkIteratorDef:
        decls.add XLangNode(kind: xnkUnknown, unknownData: "iterator " & name(s[namePos]))
      elif not s[bodyPos].isEmpty:
        decls.add procDecl(s)
    of nkTypeSection:
      for d in s:
        if d.kind == nkTypeDef: decls.add typeDef(d)
    of nkConstSection, nkLetSection, nkVarSection:
      decls.add varSection(s, s.kind == nkVarSection)
    of nkImportStmt:
      for m in s:
        let path = if m.kind == nkInfix: name(m[1]) & "/" & name(m[2]) else: name(m)
        decls.add XLangNode(kind: xnkImport, importPath: path)
    of nkTemplateDef, nkMacroDef:
      decls.add XLangNode(kind: xnkUnknown, unknownData: "template or macro " & name(s[namePos]))
    of nkEmpty, nkCommentStmt, nkFromStmt, nkIncludeStmt, nkExportStmt, nkPragma: discard
    else:
      main.add stmts(s)
  # top-level statements are the program; `main()` beside the file's own
  # `proc main` is only its entry
  let onlyMain = main.len == 1 and hasMain and main[0].kind == xnkCallExpr and
                 main[0].callee.kind == xnkIdentifier and main[0].callee.identName == "main" and
                 main[0].args.len == 0
  if main.len > 0 and not onlyMain:
    decls.add XLangNode(kind: xnkFuncDecl, funcName: if hasMain: "programMain" else: "main",
                        returnType: some(named("void")), body: blk(main), funcVisibility: "public")
  XLangNode(kind: xnkFile, fileName: file.extractFilename, sourceLang: "nim", moduleDecls: decls)

# =============================================================================
# The command line (src/parsers/README.md): FILE, or DIR [OUTDIR]
# =============================================================================

const SkippedDirs = ["node_modules", "vendor", "target", "build", "obj", "bin", "out", "__pycache__"]

proc convertPath(file: string): string =
  ## One file's XLang text. A parse error is raised as the file's failure.
  src = readFile(file)
  let conf = newConfigRef()
  conf.errorMax = high(int)   # report, never quit: the caller decides
  var firstError = ""
  conf.structuredErrorHook = proc (config: ConfigRef; info: TLineInfo; msg: string;
                                   severity: Severity) {.gcsafe.} =
    if severity == Severity.Error and firstError.len == 0:
      firstError = "parse error at " & $info.line & ":" & $(info.col + 1) & ": " & msg
  let n = parseString(src, newIdentCache(), conf, file)
  if conf.errorCounter > 0:
    raise newException(ValueError, if firstError.len > 0: firstError else: "parse error")
  pretty(convertFile(n, file).toJson(ToJsonOptions(enumMode: joptEnumString)))

proc reason(e: ref Exception): string =
  (if e.msg.len > 0: e.msg else: $e.name).replace("\n", " ")

proc sourcesUnder(dir: string): seq[string] =
  ## Every .nim file under `dir`, relative to it, in path order.
  for kind, p in walkDir(dir):
    let name = p.extractFilename
    case kind
    of pcDir, pcLinkToDir:
      if not (name.startsWith(".") or name in SkippedDirs):
        for r in sourcesUnder(p): result.add name / r
    of pcFile, pcLinkToFile:
      if name.endsWith(".nim"): result.add name
  result.sort()

proc convertDir(dir, outDir: string): int =
  ## Every .nim file under `dir`, each to `outDir`/REL.xljs. A file that fails
  ## is logged and counted; the run goes on. Returns the exit status.
  let files = sourcesUnder(dir)
  var failures: seq[string]
  for rel in files:
    try:
      let text = convertPath(dir / rel)
      let dest = outDir / rel.changeFileExt("xljs")
      createDir(dest.parentDir)
      writeFile(dest, text & "\n")
    except Exception as e:   # the file's failure (a crash in the converter too)
      failures.add rel & ": " & reason(e)
      stderr.writeLine "FAIL ", failures[^1]
  stderr.writeLine files.len, " files: ", files.len - failures.len, " converted, ",
                   failures.len, " failed"
  for m in failures: stderr.writeLine "  ", m
  if failures.len > 0: 1 else: 0

when isMainModule:
  if paramCount() < 1 or paramCount() > 2:
    stderr.writeLine "Usage: nim_to_xlang FILE.nim | DIR [OUTDIR]"
    quit 2
  let path = paramStr(1)
  if dirExists(path):
    quit convertDir(path, if paramCount() == 2: paramStr(2) else: path)
  if not fileExists(path):
    stderr.writeLine path, ": no such file or directory"
    quit 2
  try:
    stdout.writeLine convertPath(path)
  except Exception as e:
    stderr.writeLine path, ": ", reason(e)
    if existsEnv("XL_TRACE"): stderr.writeLine e.getStackTrace()
    quit 1
