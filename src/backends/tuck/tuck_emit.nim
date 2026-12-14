## The Tuck emitter: lowered XLang (common kinds only) → Tuck source text.
##
## It prints the subset of Tuck that the common XLang kinds map onto —
## objects, interfaces, enums, fns, locals, control flow, expressions — and
## nothing of Tuck's own (actors, tasks, select, decision tables). What it
## must still do is meet the rules every Tuck program meets:
##
## * A call names its arguments after the callee's parameters, and the
##   arguments come first: `{a: 1, b: 2} add`, `calc.add {a: 1, b: 2}`.
##   Parameter names come from the `Model`.
## * A call may not sit inside another call's payload (TK-PA13), nor be the
##   receiver of a `.member`: such a call is HOISTED into a `let` placed before
##   the statement. A hoist out of a place that is not always evaluated (the
##   right of `and`/`or`, a loop condition, an `elif`) is rewritten so it is
##   still evaluated only when the source evaluated it.
## * A value `if` must be a whole right-hand side or return value.
## * `/` is spelled `/i` or `/f`; int and float never mix without `~f64`/`~int`.
## * A fn that does I/O says `[io]`, transitively (TK-EF01); an unused non-void
##   result is `discard`ed (TK-TY18); a param is never assigned (copied first).
##
## Whatever cannot be expressed becomes a hole: a typed fn in the `pending:`
## block, which Tuck checks, builds and runs (it logs when reached). So the
## output always type-checks, and every gap is listed in one place.

import std/[strutils, tables, sets, options, algorithm, hashes, unicode, math]
import ../../core/xlangtypes
import ../../core/xlang_children
import tuck_names, tuck_model, tuck_lib

type
  Form = enum
    fAtom        ## a name or literal
    fChain       ## `a.b`, `a[i]`, `a.m`: postfix chains over an atom
    fCall        ## `{..} f`, `a.m {..}`: may not nest in a payload
    fBin         ## binary operator at the top
    fUnary       ## `-x`, `not (x)`, `x ~f64`
    fIf          ## value `if c: a else: b`: only a whole RHS
    fEmptyList   ## `[]`, an empty Map: needs its type from the binding

  Ex = object
    code: string
    typ: TType
    form: Form
    prec: int    ## fBin: -1 logical, 0 comparison, 1 additive, 2 multiplicative
    ifaceRead: bool  ## `x.m`, a zero-parameter call through an interface

  Local = object
    name: string
    typ: TType

  FnOut = ref object
    fn: FnInfo
    lines: seq[string]
    directIo: bool
    callees: seq[FnInfo]
    sigCalls: seq[string]   ## fnsigs it calls through: it may reach any fn
                            ## stored in one (`sigRefs`)

  Stub = object
    name: string
    params: seq[tuple[name: string, typ: TType]]
    ret: TType
    note: string

  Comp = object
    ## A comprehension's result while its loop is written: the local it
    ## builds and the types of what the loop puts in it.
    name: string
    isMap: bool
    key, elem: TType
    guessed: bool        ## elem came from a branch, not from the context
    written: seq[tuple[at: int, line: string, value: Ex]]
      ## a choice's int-valued branch lines, to widen when a later one is a float

  Emitter* = ref object
    m: Model
    lines: seq[string]
    ind: int
    pre: seq[string]
    scopes: seq[Table[string, Local]]
    locals: NameSet
    fn: FnInfo
    cls: TypeInfo
    inCtor: bool
    finallies: seq[XLangNode]   ## the finally blocks a `return` here leaves, outermost first
    cur: FnOut
    outs: seq[FnOut]
    imports: seq[string]
    stubs: OrderedTable[string, Stub]
    helpers: OrderedTable[string, string]
    notes: seq[string]
    mutated: HashSet[string]
    mutators: HashSet[string]
    chainers: HashSet[string]   ## of them, those whose value is the receiver
    declHints: Table[string, TType]   ## a bare declaration's type, from what it is assigned
    heldBind: string   ## a binding pattern's name, for the class test it wraps
    building: HashSet[string]   ## the objects a default value is being built of
    argMutators: HashSet[string]   ## compat fns that change their first argument
                                   ## (`php_sort`, `sort_Ints`)
    loopDepth: int
    sigRefs: Table[string, seq[FnInfo]]   ## fnsig → fns taken as its values
    lifted: seq[FnInfo]                   ## lambdas lifted to fns, to emit
    closures: Table[string, tuple[f: FnInfo, caps: seq[string]]]
    debugFns: Table[string, string]   ## a type's `{:?}` helper fn, by type
    comps: seq[Comp]   ## comprehensions being built, innermost last
    choices: seq[Comp]   ## value-producing ifs and switches being written
      ## local closures of the fn being emitted, by source name: the lifted
      ## fn, and the captured locals each call passes after its arguments

const
  CompPush = " push"   ## the call a comprehension's loop makes per value
  ChoiceSet = " choose"   ## the call a value-producing branch ends in
  JvmLangs = ["java", "kotlin", "scala"]   ## whose std is Java's (jvMethod, jvQualifiedCall):
                                           ## Scala's String is java.lang.String
  ScalaSeqBuilders = ["List", "Vector", "Seq", "IndexedSeq", "Array", "ArrayBuffer",
                      "ListBuffer", "Buffer", "Iterable", "LazyList"]
  ScalaSetBuilders = ["Set", "HashSet", "LinkedHashSet"]
  ScalaSortedSetBuilders = ["SortedSet", "TreeSet"]
  ScalaMapBuilders = ["Map", "HashMap", "LinkedHashMap", "TreeMap", "SortedMap"]
  KtListBuilders = ["listOf", "mutableListOf", "arrayListOf", "arrayOf", "intArrayOf",
                    "longArrayOf", "doubleArrayOf", "floatArrayOf", "booleanArrayOf",
                    "charArrayOf", "shortArrayOf", "byteArrayOf", "emptyList",
                    "mutableSetOf", "setOf", "hashSetOf", "linkedSetOf", "emptySet",
                    "sortedSetOf"]
  KtMapBuilders = ["mapOf", "mutableMapOf", "hashMapOf", "linkedMapOf", "emptyMap",
                   "sortedMapOf"]
  SeqAppendNames = ["Add", "add", "append", "push", "Push", "addLast", "AddLast",
                    "PushBack", "push_back"]
  LenNames = ["length", "Length", "Count", "size", "len", "Len", "Size"]
  PrintLineNames = ["println", "Println", "WriteLine", "print", "log", "echo",
                    "puts", "writeln"]
  PrintNames = ["Print", "Write", "write"]

proc hash(f: FnInfo): Hash = hash(cast[pointer](f))   # identity

proc isComparison(op: BinaryOp): bool =
  op in {opEqual, opNotEqual, opLess, opLessEqual, opGreater, opGreaterEqual,
         opIdentical, opNotIdentical}

# =============================================================================
# Output primitives
# =============================================================================

proc line(e: Emitter, s: string) =
  e.lines.add spaces(e.ind) & s

proc flush(e: Emitter) =
  for p in e.pre: e.line(p)
  e.pre.setLen 0

type Mark = tuple[pre: seq[string], lines: int, lifted: int]

proc mark(e: Emitter): Mark =
  ## Where emission stands, so a probe (evaluating an expression only for its
  ## type) can take back everything it emitted: hoisted lines, and lines a
  ## store flushed out (`s.append(x)` used as a receiver).
  (e.pre, e.lines.len, e.lifted.len)

proc rewind(e: Emitter, m: Mark) =
  ## (and the lambdas it lifted: the call site lifts them again)
  e.pre = m.pre
  e.lines.setLen m.lines
  e.lifted.setLen m.lifted

proc note(e: Emitter, msg: string) =
  if msg notin e.notes: e.notes.add msg

proc useImport(e: Emitter, module: string) =
  if module notin e.imports: e.imports.add module

proc markIo(e: Emitter) =
  if e.cur != nil: e.cur.directIo = true

proc calls(e: Emitter, f: FnInfo) =
  if e.cur != nil and f != nil and f notin e.cur.callees: e.cur.callees.add f

proc ex(code: string, typ: TType, form = fAtom, prec = 10): Ex =
  Ex(code: code, typ: if typ.isNil: tUnknown else: typ, form: form, prec: prec)

# =============================================================================
# Scopes
# =============================================================================

proc pushScope(e: Emitter) = e.scopes.add initTable[string, Local]()
proc popScope(e: Emitter) = discard e.scopes.pop()

proc lookup(e: Emitter, src: string): Option[Local] =
  for i in countdown(e.scopes.high, 0):
    if src in e.scopes[i]: return some(e.scopes[i][src])
  none(Local)

proc goIntConstant(e: Emitter, n: XLangNode, want: TType): Option[Ex] =
  ## Go's untyped float constant where an int is wanted (`u >= 1e9`,
  ## `q*1e9` with `u` a uint) is an integer constant, if its value is one.
  if e.m.sourceLang != "go" or want.isNil or want.kind != tkInt or n.kind != xnkFloatLit:
    return
  try:
    let f = parseFloat(n.literalValue.replace("_", ""))
    if abs(f) < 9.0e18 and f == float(int64(f)): return some(ex($int64(f), want))
  except ValueError: discard

proc foldInt(e: Emitter, n: XLangNode): Option[BiggestInt] =
  ## The value of Go integer constant expression `n`, unless a name in it is
  ## a local (a local `s1` shadows a package const `s1`).
  var shadowed = false
  walkAll(n, proc (k: XLangNode) =
    if k.kind == xnkIdentifier and e.lookup(k.identName).isSome: shadowed = true)
  if shadowed: none(BiggestInt) else: e.m.foldGoInt(n)

proc declare(e: Emitter, src: string, typ: TType): string =
  ## A new local for source name `src`. Every local of a fn gets a distinct
  ## Tuck name: lowered loops move declarations out of the blocks that scoped
  ## them, and two names Nim would fold together are refused (TK-TY50).
  var base = valueName(src)
  if base in e.m.taken: base = base & "Local"
  result = e.locals.fresh(base)
  e.scopes[^1][src] = Local(name: result, typ: typ)

proc temp(e: Emitter, base = "tmp"): string = e.locals.fresh(base)

# =============================================================================
# Holes: typed pending stubs
# =============================================================================

proc stub(e: Emitter, base: string, params: seq[tuple[name: string, typ: TType]],
          ret: TType, note: string): string =
  ## Register a pending fn and return its name. Stubs are `[io]`: what they
  ## stand for is code we could not see, which may well do I/O.
  var name = valueName(base)
  var key = name
  var n = 2
  while key in e.stubs:
    let s = e.stubs[key]
    var same = s.params.len == params.len and sameType(s.ret, ret)
    if same:
      for i in 0 ..< params.len:
        if s.params[i].name != params[i].name or not sameType(s.params[i].typ, params[i].typ):
          same = false
    if same: return key
    key = name & $n
    inc n
  var members = false   # a member fn or field of that name shares the call namespace
  for ti in e.m.types.values:
    for f in ti.methods:
      if f.name == key: members = true
    for f in ti.fields:
      if f.name == key: members = true
  if key in libFieldNames(): members = true   # a helper record's field (Map's `values`)
  # a field of a fn's result record (write-back params come back in one, `ret.a`)
  proc resultField(f: FnInfo): bool =
    if f.ret != nil and f.ret.kind == tkRecord:
      for fl in f.ret.fields:
        if fl.name == key: return true
  for fs in e.m.fns.values:
    for f in fs:
      if f.resultField: members = true
  for ti in e.m.types.values:
    for f in ti.methods & ti.statics:
      if f.resultField: members = true
  if (key in e.m.taken or members) and key notin e.stubs:
    key = e.m.taken.fresh(key & "Stub")
  else:
    e.m.taken.incl key
  e.stubs[key] = Stub(name: key, params: params, ret: ret, note: note)
  key

proc concrete(t: TType): TType =
  ## A type a stub signature can spell: unknown parts guessed as int.
  if t.isNil or t.kind == tkUnknown: return tInt
  if t.kind in {tkSeq, tkOpt}: return TType(kind: t.kind, elem: concrete(t.elem))
  if t.kind == tkMap: return mapOf(concrete(t.key), concrete(t.elem))
  if t.kind == tkRecord:
    var fs: seq[tuple[name: string, typ: TType]]
    for f in t.fields: fs.add (f.name, concrete(f.typ))
    return recordOf(fs)
  t

proc hole(e: Emitter, what: string, expected: TType, n: XLangNode = nil): Ex =
  ## A value we cannot translate: a call to a parameterless pending fn of the
  ## expected type.
  let ret = if expected.isNil or expected.kind == tkVoid: tInt else: concrete(expected)
  let name = e.stub("untranslated" & typeName(what), @[], ret,
                    "stands in for: " & what)
  e.note "untranslated " & what
  e.markIo()
  ex("{} " & name, ret, fCall)

# =============================================================================
# Forms: where an expression may stand
# =============================================================================

proc hoist(e: Emitter, x: Ex): Ex =
  let name = e.temp()
  if x.form == fEmptyList or (x.typ.kind == tkOpt and x.typ.elem.isKnown):
    # an optional is stated: its value may be a plain T (`Some(x)`) or `none`
    e.pre.add "let " & name & ": " & $concrete(x.typ) & " = " & x.code
  else:
    e.pre.add "let " & name & " = " & x.code
  ex(name, x.typ)

proc asPayload(e: Emitter, x: Ex): Ex =
  # an empty Map is a call (`{..} Map`), which a payload cannot hold
  if x.form in {fCall, fIf} or (x.form == fEmptyList and x.typ.kind == tkMap): e.hoist(x)
  else: x

proc isIdentCode(c: string): bool =
  c.len > 0 and c[0] in IdentStartChars and c.allCharsInSet(IdentChars)

proc named(e: Emitter, x: Ex): Ex =
  ## `x` as a local's name: what a presence test (`.ok`) narrows.
  if isIdentCode(x.code): x else: e.hoist(x)

proc nested(e: Emitter, body: proc (): Ex): (seq[string], Ex) =
  ## `body`'s value, and the lines it hoisted, kept apart from the lines
  ## hoisted so far: they go inside a block (indent them).
  let saved = e.pre
  e.pre = @[]
  let r = body()
  result = (e.pre, r)
  e.pre = saved

proc preBlock(e: Emitter, head: string, body: seq[string]) =
  ## A hoisted `head:` block of `body`'s lines.
  e.pre.add head
  for l in body: e.pre.add "  " & l

proc asReceiver(e: Emitter, x: Ex): Ex =
  if x.form in {fCall, fIf, fBin, fUnary, fEmptyList}: return e.hoist(x)
  # `s.area.toStr` with `s` an interface value reaches the Tuck compiler's
  # Nim emitter with the inner call unlowered (an assertion); bound first, it
  # lowers
  if x.ifaceRead: return e.hoist(x)
  if x.form == fAtom and x.code.len > 0 and x.code[0] in {'0'..'9', '-'} and
     (x.code[0] == '-' or '.' in x.code):
    # `1.5.toStr` lexes as a broken number, and `-2.toStr` as `-(2.toStr)`
    return ex("(" & x.code & ")", x.typ)
  x

proc asOperand(e: Emitter, x: Ex, opPrec: int, right: bool): Ex =
  result = x
  case x.form
  of fIf: result = e.hoist(x)
  of fBin:
    if x.prec < opPrec or (right and x.prec == opPrec) or
       (x.prec <= 0 and opPrec <= 0):
      result.code = "(" & x.code & ")"
      result.form = fAtom
  of fEmptyList: result = e.hoist(x)
  else: discard

proc pushValue(e: Emitter, x: Ex): Ex =
  ## The value a `push` appends. Anything but a name or a field read is bound
  ## to a `let` first: a call nested in an operator there crashes the Tuck
  ## compiler's Nim lowering (a node id held twice), and the in-place append
  ## wants a plain value anyway.
  if x.form in {fAtom, fChain} and not x.code.startsWith("["): x else: e.hoist(x)

proc asCondition(e: Emitter, x: Ex): Ex =
  if x.form == fIf: e.hoist(x) else: x

proc truthy(e: Emitter, x0: Ex): Ex =
  ## A value tested as a condition (Python's `while n:`, C's `if (p)`): a
  ## number is true when it is not zero, a str or a container when it is not
  ## empty, an optional when it holds a value.
  let x = e.asCondition(x0)
  case x.typ.kind
  of tkInt: ex(e.asOperand(x, 0, false).code & " != 0", tBool, fBin, 0)
  of tkFloat: ex(e.asOperand(x, 0, false).code & " != 0.0", tBool, fBin, 0)
  of tkStr: ex(e.asOperand(x, 0, false).code & " != \"\"", tBool, fBin, 0)
  of tkSeq:
    e.useImport "seq"
    ex(e.asReceiver(x).code & ".len != 0", tBool, fBin, 0)
  of tkMap:
    e.useImport "seq"
    ex(e.asReceiver(x).code & ".keys.len != 0", tBool, fBin, 0)
  of tkOpt: ex(e.asReceiver(x).code & ".ok", tBool, fChain)
  else: x


# =============================================================================
# Types and defaults
# =============================================================================

proc helper(e: Emitter, name, body: string) =
  if name notin e.helpers: e.helpers[name] = body

proc useLibFn(e: Emitter, l: LibFn) =
  ## Compat fn or type `l` is called: its module is imported.
  e.useImport l.module
  if l.io: e.markIo()

proc useLib(e: Emitter, name: string) =
  e.useLibFn LibFns[name]

proc libCall(e: Emitter, name: string, args: seq[Ex], ret: TType): Ex =
  ## A call to helper `name`, `args` in its parameter order.
  e.useLib name
  let ps = paramNames(name)
  var parts: seq[string]
  for i, a in args:
    parts.add ps[i] & ": " & e.asPayload(a).code
  ex("{" & parts.join(", ") & "} " & name, ret, fCall)

proc expr(e: Emitter, n: XLangNode, expected: TType = nil): Ex

proc condOf(e: Emitter, n: XLangNode): Ex =
  ## Condition `n` as a bool.
  e.truthy(e.expr(n, tBool))

proc built(ti: TypeInfo): string =
  ## What a value of object `ti` is built with: its name, or for a record
  ## written as a one-variant sum (`asVariant`) that variant.
  if ti.asVariant: ti.name & "." & ti.name else: ti.name

proc markVariantRecords(m: Model) =
  ## A data record (no methods; constructors build it) that holds a sum type
  ## which holds the record again (Haxe's macro AST: `Expr` holds an
  ## `ExprDef`, whose variants hold `Expr`s) cannot be a Tuck record: a record
  ## has no variant to end the chain (TK-TY17). As a one-variant sum, the
  ## cycle runs through sums only, whose recursive edges Tuck gives handles,
  ## and the sum's other variants end it.
  var byName: Table[string, TypeInfo]
  for ti in m.types.values: byName[ti.name] = ti
  proc targets(ti: TypeInfo): seq[TypeInfo] =
    proc reach(t: TType, into: var seq[TypeInfo]) =
      if t.isNil: return
      case t.kind
      of tkNamed:
        if t.name in byName: into.add byName[t.name]
      of tkOpt: reach(t.elem, into)
      else: discard
    var r: seq[TypeInfo]
    case ti.kind
    of tyObject:
      for f in ti.fields: reach(f.typ, r)
    of tySum:
      for v in ti.variants:
        for f in v.fields: reach(f.typ, r)
    else: discard
    r
  for ti in m.types.values:
    if ti.kind != tyObject or ti.methods.len > 0 or ti.fields.len == 0:
      continue
    # does a path of fields from ti come back to ti through a sum? A sum's
    # other variants end the chain; record to record (`next: Node`), nothing
    # does, and that stays refused (GAPS.md 2)
    var seen: HashSet[string]
    var stack: seq[(TypeInfo, bool)]
    for t in targets(ti): stack.add (t, t.kind == tySum)
    var found = false
    while stack.len > 0 and not found:
      let (cur, viaSum) = stack.pop()
      if cur == ti:
        if viaSum: found = true
        continue
      let key = cur.name & (if viaSum: "+" else: "-")
      if key in seen: continue
      seen.incl key
      for t in targets(cur): stack.add (t, viaSum or t.kind == tySum)
    if found: ti.asVariant = true

proc defaultValue(e: Emitter, t: TType, depth = 0): Ex =
  ## Tuck has no uninitialised `var`: every declaration gets a value.
  if t.isNil: return e.hole("default value", tInt)
  case t.kind
  of tkInt, tkUnknown: ex("0", tInt)
  of tkFloat: ex("0.0", tFloat)
  of tkStr: ex("\"\"", tStr)
  of tkBool: ex("false", tBool)
  of tkVoid: ex("0", tInt)
  of tkFn: e.hole("nil fn value", t)   # Tuck has no absent fn
  of tkSeq:
    if t.size != nil and depth < 8:
      # Go `var a [N]T`: N zero values
      let n = e.foldInt(t.size)
      let count = if n.isSome: ex($n.get, tInt) else: e.expr(t.size, tInt)
      return e.libCall("seqFilled", @[e.defaultValue(t.elem, depth + 1), count], t)
    Ex(code: "[]", typ: t, form: fEmptyList)
  of tkMap:
    e.useLib "Map"
    Ex(code: "{keys: [], values: []} Map", typ: t, form: fEmptyList)
  of tkOpt: ex("none", t)
  of tkRecord:
    var parts: seq[string]
    for f in t.fields:
      parts.add f.name & ": " & e.asPayload(e.defaultValue(f.typ, depth + 1)).code
    ex("{" & parts.join(", ") & "}", t, fCall)
  of tkNamed:
    let ti = e.m.userType(t)
    if ti.isNil or depth > 8: return e.hole("default " & t.name, t)
    case ti.kind
    of tyEnum:
      if ti.enumMembers.len > 0: ex(ti.name & "." & ti.enumMembers[0].name, t, fChain)
      else: e.hole("default " & t.name, t)
    of tyInterface: e.hole("default " & t.name, t)
    of tySum:
      for v in ti.variants:
        if v.fields.len == 0: return ex(ti.name & "." & v.name, t, fChain)
      e.hole("default " & t.name, t)
    of tyObject:
      if ti.name in e.building:
        # an object that holds its own type (a linked node's `next`): a
        # reference in the source, which no Tuck value can hold, so it has no
        # default; built once, never unfolded (4 such fields to depth 8 are
        # 65536 constructions)
        return e.hole("default of " & ti.src & ", which holds itself", t)
      e.building.incl ti.name
      var parts: seq[string]
      for f in ti.fields:
        let d = e.asPayload(e.defaultValue(f.typ, depth + 1))
        parts.add f.name & ": " & d.code
      e.building.excl ti.name
      ex("{" & parts.join(", ") & "} " & ti.built, t, fCall)

proc callMethod(e: Emitter, recv: Ex, f0: FnInfo, args: seq[XLangNode],
                expected: TType = nil): Ex
proc sumVariantOf(e: Emitter, callee: XLangNode, expected: TType): (TypeInfo, int)
proc sumFor(e: Emitter, ti: TypeInfo, expected: TType): TypeInfo
proc variantValue(e: Emitter, ti: TypeInfo, vi: int, args: seq[XLangNode]): Ex

proc coerce(e: Emitter, x: Ex, target: TType): Ex =
  ## The implicit numeric widenings C-family sources rely on.
  if target.isNil or x.typ.isNil: return x
  if target.kind == tkFloat and x.typ.kind == tkInt:
    if x.form == fAtom and x.code.len > 0 and x.code.allCharsInSet({'0'..'9', '-'}):
      return ex(x.code & ".0", tFloat)
    if x.typ.name == "uint64": return e.libCall("u64Float", @[x], tFloat)
    let r = if x.form in {fAtom, fChain}: x else: e.hoist(x)
    return ex(r.code & " ~f64", tFloat, fUnary)
  if target.kind == tkNamed and x.typ.kind == tkNamed and target.name != x.typ.name:
    let ti = e.m.userType(target)
    if ti != nil and ti.kind == tyInterface:
      # a concrete value becomes an interface value through a typed binding
      let t = e.temp(valueName(ti.name))
      e.pre.add "let " & t & ": " & ti.name & " = " & x.code
      return ex(t, target)
  if target.kind == tkSeq and x.form == fEmptyList:
    result = x
    result.typ = target
    return
  if target.kind == tkStr and x.typ.kind == tkNamed and e.m.sourceLang == "go":
    # a Go value of a type with `Error() string` where an `error` is wanted:
    # an error is its message here
    let ti = e.m.userType(x.typ)
    if ti != nil:
      let f = pickOverload(ti.findMethods("Error"), 0)
      if f != nil: return e.callMethod(x, f, @[])
  x

# =============================================================================
# The source language's library, by convention
# =============================================================================
# A call into the source language's library is a call into its compat module
# (compat_libs/tuck/<lang>compat.tuck), found there by name:
#
#   a method `x.m(args)`             `<Kind>_m`, the receiver first, as `recv`
#                                    (a payload's `self` is the enclosing
#                                    method's own in Tuck); Kind is the
#                                    receiver's type as the source
#                                    language spells it (`str`, `list`, `dict`
#                                    in Python; `String`, `List`, `Map` in
#                                    Kotlin)
#   a qualified call `Owner.f(args)` `<Owner>_f` (`dict_fromkeys`)
#   a free call `f(args)`            `<home>_f`, home being where the language
#                                    keeps its free fns (Python's `builtins`,
#                                    Kotlin's `kotlin` package)
#
# Tuck has no overloading, so a name has variants, `<name>_<Tag>`: the first
# in the module's order whose parameters take the arguments' types is called
# (`builtins_max_Ints({xs: Seq[int]})` before `builtins_max_Floats`). No
# source library spells a method with `_` and a capital, so a variant cannot
# be taken for another method. What the module declares is what is covered;
# nothing here lists it.

proc argOf(n: XLangNode): XLangNode =
  ## The value of a call argument, named (`xnkArgument`) or not.
  if n.kind == xnkArgument: n.argValue else: n

proc compatModulesOf(lang: string): seq[string] =
  ## The compat modules a source language's library calls may resolve to.
  case lang
  of "python": @["pycompat"]
  of "kotlin": @["ktcompat", "javacompat"]
  of "java", "scala": @["javacompat"]
  of "go": @["gocompat"]
  of "csharp": @["cscompat"]
  of "rust": @["rscompat"]
  of "php": @["phpcompat"]
  of "typescript": @["tscompat"]
  of "d": @["dcompat"]
  of "haxe": @["haxecompat"]
  else: @[]

proc kindNames(lang: string, t: TType): seq[string] =
  ## A receiver's type as the source language names it, most specific first.
  if t.isNil: return
  case lang
  of "python":
    case t.kind
    of tkStr: @["str"]
    of tkSeq: (if t.name == "set": @["set", "list"] else: @["list"])
    of tkMap: @["dict"]
    of tkInt: @["int"]
    of tkFloat: @["float"]
    of tkBool: @["bool"]
    else: @[]
  of "csharp":
    case t.kind
    of tkStr: (if t.name == "char": @["char"] else: @["string", "StringBuilder"])
    of tkSeq: (if t.name in ["set", "sortedset"]: @["HashSet", "List"] else: @["List"])
    of tkMap: @["Dictionary"]
    of tkInt: @["int"]
    of tkFloat: @["double"]
    of tkBool: @["bool"]
    else: @[]
  of "go":
    # a string has no methods: a str receiver is a strings.Builder
    if t.kind == tkStr and t.name != "error": @["Builder"] else: @[]
  of "rust":
    case t.kind
    of tkStr: (if t.name == "char": @["char", "str"] else: @["String", "str"])
    of tkSeq:
      case t.name
      of "set": @["HashSet", "Vec", "slice"]
      of "sortedset": @["BTreeSet", "HashSet", "Vec", "slice"]
      else: @["Vec", "slice"]
    of tkMap: @["HashMap"]
    of tkInt: @["i64"]
    of tkFloat: @["f64"]
    of tkBool: @["bool"]
    else: @[]
  of "java", "scala":
    case t.kind
    of tkStr: (if t.name == "char": @["Character"] else: @["String", "StringBuilder"])
    of tkSeq:
      case t.name
      of "set": @["Set", "Collection"]
      of "sortedset": @["SortedSet", "Set", "Collection"]
      of "stack": @["Stack", "List", "Collection"]
      else: @["List", "Collection"]
    of tkMap: @["Map"]
    of tkInt: @["Integer"]
    of tkFloat: @["Double"]
    of tkBool: @["Boolean"]
    else: @[]
  of "kotlin":
    # Kotlin's own (ktcompat) first; `List`, `Set`, `Collection`, `Map` and
    # `String` reach Java's too (javacompat), which Kotlin's are on the JVM
    case t.kind
    of tkStr: (if t.name == "char": @["Char"] else: @["String", "CharSequence"])
    of tkSeq:
      case t.name
      of "set": @["MutableSet", "Set", "Collection", "Iterable"]
      of "sortedset": @["SortedSet", "MutableSet", "Set", "Collection", "Iterable"]
      else: @["MutableList", "List", "Collection", "Iterable"]
    of tkMap: @["MutableMap", "Map"]
    of tkInt: @["Int"]
    of tkFloat: @["Double"]
    of tkBool: @["Boolean"]
    else: @[]
  of "haxe":
    # haxe.io.Bytes is a Seq[u8] marked `bytes` (haxecompat's `Bytes_*`)
    if t.kind == tkSeq and t.name == "bytes": @["Bytes"]
    elif t.kind == tkSeq and t.name == "hxlist": @["HxList", "Array"]
    elif t.kind == tkSeq: @["Array"]
    elif t.kind == tkStr: @["String"]
    elif t.kind == tkMap: @["HxMap"]   # Map, StringMap, IntMap: haxecompat's `HxMap_*`
    else: @[]
  else: @[]

proc freeHome(lang: string): string =
  ## Where a language keeps the fns it calls without a qualifier.
  case lang
  of "python": "builtins"
  of "kotlin": "kotlin"
  of "php": "php"
  else: ""

proc libType(s0: string): TType =
  ## A compat signature's type text as a TType; a generic parameter is a
  ## tkNamed of its own name (`unify` binds it).
  let s = s0.strip
  if s.endsWith("?"): return optOf(libType(s[0 .. ^2]))
  if s.startsWith("Seq[") and s.endsWith("]"): return seqOf(libType(s[4 .. ^2]))
  if s.startsWith("Map[") and s.endsWith("]"):
    var depth = 0
    for i in 4 ..< s.len - 1:
      case s[i]
      of '[', '{': inc depth
      of ']', '}': dec depth
      of ',':
        if depth == 0: return mapOf(libType(s[4 ..< i]), libType(s[i + 1 .. ^2]))
      else: discard
  if s.startsWith("{") and s.endsWith("}"):
    var fields: seq[tuple[name: string, typ: TType]]
    var depth = 0
    var cur = ""
    for c in s[1 .. ^2] & ",":
      if c in {'[', '{'}: inc depth
      elif c in {']', '}'}: dec depth
      if c == ',' and depth == 0:
        let k = cur.find(':')
        if k > 0: fields.add (name: cur[0 ..< k].strip, typ: libType(cur[k + 1 .. ^1]))
        cur = ""
      else: cur.add c
    return recordOf(fields)
  case s
  of "int", "i64", "i32", "i16", "i8", "u32", "u16": tInt
  of "u8": tByte
  of "u64": TType(kind: tkInt, name: "uint64")
  of "f64", "f32": tFloat
  of "str": tStr
  of "bool": tBool
  else: named(s)

proc unify(p, a: TType, gens: seq[string], binds: var Table[string, TType]): bool =
  ## Whether a value of type `a` can be passed where a compat fn takes `p`,
  ## binding `p`'s generic parameters on the way. An unknown `a` fits.
  if p.isNil: return false
  if a.isNil or a.kind == tkUnknown: return true
  if p.kind == tkNamed and p.name in gens:
    if p.name in binds:
      let b = binds[p.name]
      if b.kind == tkUnknown:
        binds[p.name] = a
        return true
      return b.kind == a.kind and unify(b, a, @[], binds)
    binds[p.name] = a
    return true
  case p.kind
  of tkInt: a.kind == tkInt
  of tkFloat: a.kind in {tkFloat, tkInt}
  of tkStr: a.kind == tkStr
  of tkBool: a.kind == tkBool
  of tkSeq: a.kind == tkSeq and unify(p.elem, a.elem, gens, binds)
  of tkOpt: a.kind == tkOpt and unify(p.elem, a.elem, gens, binds)
  of tkMap:
    a.kind == tkMap and unify(p.key, a.key, gens, binds) and
      unify(p.elem, a.elem, gens, binds)
  of tkNamed: a.kind == tkNamed and a.name == p.name
  of tkRecord:
    if a.kind != tkRecord or a.fields.len != p.fields.len: return false
    for i in 0 ..< p.fields.len:
      if not unify(p.fields[i].typ, a.fields[i].typ, gens, binds): return false
    true
  else: false

proc subst(p: TType, gens: seq[string], binds: Table[string, TType]): TType =
  ## `p` with its generic parameters replaced by what they were bound to.
  if p.isNil: return p
  case p.kind
  of tkNamed:
    if p.name in gens: binds.getOrDefault(p.name, tUnknown) else: p
  of tkSeq: seqOf(subst(p.elem, gens, binds))
  of tkOpt: optOf(subst(p.elem, gens, binds))
  of tkMap: mapOf(subst(p.key, gens, binds), subst(p.elem, gens, binds))
  of tkRecord:
    var fs: seq[tuple[name: string, typ: TType]]
    for f in p.fields: fs.add (name: f.name, typ: subst(f.typ, gens, binds))
    recordOf(fs)
  else: p

proc iterates(e: Emitter, a, p: TType): TType =
  ## The type an argument of type `a` passes as, where a compat fn takes `p`:
  ## Python iterates a str by its characters and a dict by its keys, so
  ## either goes where a list is wanted.
  if p.kind == tkSeq and e.m.sourceLang in ["python", "kotlin"]:
    if a.kind == tkStr and e.m.sourceLang == "python": return seqOf(tStr)
    if a.kind == tkMap: return seqOf(a.key)
  a

proc variantBase(name: string): string =
  ## `php_max_Ints` → `php_max`: a variant's name without its `_Tag`.
  for j in 0 ..< name.len - 1:
    if name[j] == '_' and name[j + 1] in {'A'..'Z'} and j > 0: return name[0 ..< j]
  name

proc isVariantOf(name, base: string): bool =
  ## `name` is `base` or one of its variants, `base_Tag`.
  name == base or (name.len > base.len + 1 and name.startsWith(base & "_") and
                   name[base.len + 1] in {'A'..'Z'})

proc hasCompat(e: Emitter, bases: seq[string], arity = -1): bool =
  ## Whether the source language's compat modules declare a fn for any of
  ## `bases` (taking `arity` arguments, if given). Asked before the
  ## arguments are read: reading them can leave a stub or a note behind that
  ## a rewind does not take back (`toUpperCase(Locale.ROOT)`).
  let mods = compatModulesOf(e.m.sourceLang)
  for (name, f) in LibEntries:
    if f.isType or f.module notin mods: continue
    if arity >= 0 and f.params.len != arity: continue
    for base in bases:
      if name.isVariantOf(base): return true
  false

proc compatExpect(e: Emitter, bases: seq[string], recv: TType, nargs: int): seq[TType] =
  ## What a method's arguments are expected to be, as far as its receiver
  ## says: `m.put(k, newMap())` with `m` a `Map[K, Map[A, B]]` takes a
  ## `Map[A, B]`. Read off the first fn for `bases` that takes the receiver;
  ## nil where it does not say.
  let mods = compatModulesOf(e.m.sourceLang)
  for base in bases:
    var cands: seq[(int, int, string)]
    for (name, f) in LibEntries:
      if f.isType or f.module notin mods or f.params.len != nargs + 1: continue
      if name.isVariantOf(base): cands.add (mods.find(f.module), f.order, f.module & "." & name)
    cands.sort()
    for (_, _, key) in cands:
      let f = LibFns[key]
      var binds: Table[string, TType]
      if not unify(libType(f.params[0].typ), recv, f.generics, binds): continue
      for p in f.params[1 .. ^1]:
        let t = subst(libType(p.typ), f.generics, binds)
        result.add(if t.isKnown: t else: nil)
      return

proc compatArgs(e: Emitter, nodes: seq[XLangNode], expect: seq[TType] = @[]): seq[Ex] =
  ## The arguments of a library call, read once, each as `expect` says. A
  ## tuple literal is a list here: a library fn takes a sequence (Python's
  ## `s.startswith(("a", "b"))`).
  for i, n in nodes:
    let a = n.argOf
    let want = if i < expect.len: expect[i] else: nil
    if a.kind == xnkTupleExpr and a.elements.len > 0:
      var parts: seq[string]
      var t: TType = nil
      for x in a.elements:
        let v = e.expr(x)
        if t.isNil: t = v.typ
        parts.add e.asPayload(v).code
      result.add ex("[" & parts.join(", ") & "]", seqOf(t), fAtom)
    else:
      result.add e.expr(a, want)

proc assignTarget(e: Emitter, lhs: XLangNode): Ex
proc mapStore(e: Emitter, m, key, value: Ex)
proc mapTarget(e: Emitter, lhs: XLangNode): Option[(Ex, Ex)]

proc jvPlace(e: Emitter, n: XLangNode): XLangNode =
  ## `xs.get(i)` / `m.get(k)` read as the place `xs[i]` / `m[k]`, so a
  ## change to what it holds can be written back; any other node as it is.
  if n.kind != xnkCallExpr or n.args.len != 1 or n.callee.kind != xnkMemberAccessExpr or
     n.callee.memberName != "get":
    return n
  let saved = e.mark
  let t = e.expr(n.callee.memberExpr).typ
  e.rewind saved
  if t.kind notin {tkSeq, tkMap}: return n
  XLangNode(kind: xnkIndexExpr, indexExpr: e.jvPlace(n.callee.memberExpr),
            indexArgs: @[n.args[0].argOf])

proc storeBack(e: Emitter, recvNode: XLangNode, value: Ex, isStmt: bool): Ex =
  ## A method that changes its receiver: the receiver's place assigned
  ## `value`, its new value. As a value the call is the receiver (Java's
  ## `sb.append(a).append(b)`: the inner call has already stored into `sb`,
  ## so the place is the chain's root). A receiver read out of a collection
  ## (`m.get(k).add(x)`, `m[k].Add(x)`) is stored back into it: the source
  ## shares the inner object, Tuck copies it.
  var root = recvNode
  while root.kind == xnkCallExpr and root.callee.kind == xnkMemberAccessExpr and
        root.callee.memberName in e.chainers:
    root = root.callee.memberExpr
  let b = if e.m.sourceLang in JvmLangs: e.jvPlace(root) else: root
  let mt = e.mapTarget(b)
  if mt.isSome:
    let (m, k) = mt.get
    e.mapStore(m, k, value)
    return (if isStmt: ex("", tVoid) else: value)
  let place = e.assignTarget(b)
  e.flush()
  e.line place.code & " = " & value.code
  if isStmt: ex("", tVoid) else: place

proc compatCall(e: Emitter, bases: seq[string], args: seq[Ex],
                recvNode: XLangNode = nil, isStmt = false): Option[Ex] =
  ## A call to the first compat fn named for `bases` (`str_startswith`, then
  ## its variants) that takes `args`; none when no module declares one. The
  ## language's own module is asked before one it borrows from (Kotlin's
  ## `List_remove` before Java's). A fn marked `#: mutates` returns its
  ## receiver's new value, which is assigned to `recvNode`, the receiver's
  ## place (none without one); as a value, the call is the receiver if the fn
  ## is also marked `chains` (StringBuilder's `append`), and no match if not.
  let mods = compatModulesOf(e.m.sourceLang)
  if mods.len == 0: return none(Ex)
  for base in bases:
    var cands: seq[(int, int, string, string)]
    for (name, f) in LibEntries:
      if f.isType or f.module notin mods: continue
      if name.isVariantOf(base): cands.add (mods.find(f.module), f.order, name, f.module & "." & name)
    cands.sort()
    var sameArity = 0
    for (_, _, _, key) in cands:
      if LibFns[key].params.len == args.len: inc sameArity
    var unknown = false
    for a in args:
      if a.typ.isNil or a.typ.kind == tkUnknown: unknown = true
    if unknown and sameArity > 1: continue   # which variant is not known
    for (_, _, name, key) in cands:
      let f = LibFns[key]
      if f.params.len != args.len: continue
      if "mutates" in f.tags and (recvNode.isNil or not (isStmt or "chains" in f.tags)):
        continue
      var binds: Table[string, TType]
      var ok = true
      for i, p in f.params:
        let pt = libType(p.typ)
        if not unify(pt, e.iterates(args[i].typ, pt), f.generics, binds):
          ok = false
          break
      if not ok: continue
      var parts: seq[string]
      for i, p in f.params:
        let pt = subst(libType(p.typ), f.generics, binds)
        var x = args[i]
        if pt.kind == tkSeq and x.typ.kind != tkSeq:
          if x.typ.kind == tkStr: x = e.libCall("strChars", @[x], seqOf(tStr))
          elif x.typ.kind == tkMap:
            e.useImport "seq"
            x = ex(e.asReceiver(x).code & ".keys", seqOf(x.typ.key), fChain)
        x = e.coerce(x, pt)
        parts.add p.name & ": " & e.asPayload(x).code
      e.useLibFn f
      var ret = if f.ret.len == 0: tVoid else: subst(libType(f.ret), f.generics, binds)
      if ret.kind == tkSeq:
        for t in ["set", "sortedset", "bytes"]:
          if t in f.tags: ret.name = t
        if "chars" in f.tags: ret.elem = tChar
      if ret.kind == tkStr and "char" in f.tags: ret = tChar
      for t in f.tags:
        if t.startsWith("note:"): e.note t[5 .. ^1].strip
      let call = ex("{" & parts.join(", ") & "} " & name, ret, fCall)
      if "mutates" in f.tags:
        # the receiver is assigned what the call makes of it
        return some(e.storeBack(recvNode, call, isStmt))
      return some(call)
  none(Ex)

# =============================================================================
# Literals
# =============================================================================

proc tuckString(s: string): string =
  ## A Tuck string literal. Tuck accepts the escapes \\ \" \n \t \r \0; any
  ## other control byte has no escape, and goes into the literal as itself
  ## (the lexer takes every byte up to the closing quote).
  result = "\""
  for c in s:
    case c
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\n': result.add "\\n"
    of '\t': result.add "\\t"
    of '\r': result.add "\\r"
    of '\0': result.add "\\0"
    else: result.add c
  result.add "\""

proc ufcs(e: Emitter): bool =
  ## Method-call syntax for free fns: Nim's and D's `x.f(a)` is `f(x, a)`,
  ## and `x.f` is `f(x)`.
  e.m.sourceLang in ["nim", "d"]

proc charIsInt(e: Emitter): bool =
  ## Go's rune literal is an integer constant (`'a'` is 97); elsewhere a char
  ## literal is read as a one-character str.
  e.m.sourceLang == "go"

proc charLiteral(e: Emitter, value: string): Ex =
  ## A char literal. `value` is the decoded character, as every parser writes
  ## literal values.
  if e.charIsInt:
    let code = if value.len == 0: 0 else: int(value.runeAt(0))
    ex($code, tInt)
  else:
    ex(tuckString(value), tChar)

proc intLiteralText(raw: string): string

proc intLiteral(raw: string): string =
  ## Tuck reads `-9223372036854775808` as negating a literal past int64:
  ## int64's minimum is spelled as an expression (Java's `0x8000000000000000L`)
  result = intLiteralText(raw)
  if result == "-9223372036854775808": result = "(-9223372036854775807 - 1)"

proc intLiteralText(raw: string): string =
  var s = raw.replace("_", "")
  while s.len > 0 and s[^1] in {'l', 'L', 'u', 'U', 'n'}: s.setLen s.len - 1
  try:
    if s.len > 2 and s[0] == '0' and s[1] in {'x', 'X'}: return $fromHex[BiggestInt](s)
    if s.len > 2 and s[0] == '0' and s[1] in {'b', 'B'}: return $fromBin[BiggestInt](s)
    if s.len > 2 and s[0] == '0' and s[1] in {'o', 'O'}: return $fromOct[BiggestInt](s)
    return $parseBiggestInt(s)
  except ValueError:
    # past int64: a Go uint64 constant, held as its bit pattern
    try: return $cast[BiggestInt](parseBiggestUInt(s))
    except ValueError: return "0"

proc hexFloat(s: string): string =
  ## `0x1.8p3` (C99, Java, D): its value as a decimal Tuck reads, exact to
  ## the double; "" when `s` is not one.
  let pPos = s.find({'p', 'P'})
  if pPos < 0 or s.len < 3 or s[0] != '0' or s[1] notin {'x', 'X'}: return ""
  let mant = s[2 ..< pPos]
  var digits = ""
  var frac = 0
  var seenDot = false
  for c in mant:
    if c == '.': seenDot = true
    elif c in HexDigits:
      digits.add c
      if seenDot: inc frac
    else: return ""
  # the leading zeros carry nothing; past 16 digits a double is rounded anyway
  digits = digits.strip(leading = true, trailing = false, chars = {'0'})
  var drop = 0
  while digits.len > 16:
    digits.setLen digits.len - 1
    inc drop
  var expo: int
  try: expo = parseInt(s[pPos + 1 .. ^1])
  except ValueError: return ""
  let m = if digits.len == 0: 0'u64 else: fromHex[uint64](digits)
  let v = float64(m) * pow(2.0, float64(expo - 4 * frac + 4 * drop))
  result = $v
  if result.contains({'e', 'E'}) and '.' notin result.split({'e', 'E'})[0]:
    let parts = result.split({'e', 'E'})
    result = parts[0] & ".0e" & parts[1]
  elif '.' notin result and 'e' notin result and 'n' notin result:
    result.add ".0"

proc floatLiteral(raw: string): string =
  var s = raw.replace("_", "")
  while s.len > 0 and s[^1] in {'f', 'F', 'd', 'D', 'm', 'M', 'L'}: s.setLen s.len - 1
  let hex = hexFloat(s)
  if hex.len > 0: return hex
  if s.startsWith("."): s = "0" & s
  let ePos = s.find({'e', 'E'})
  var mant = if ePos >= 0: s[0 ..< ePos] else: s
  let expo = if ePos >= 0: s[ePos .. ^1] else: ""
  if '.' notin mant: mant.add ".0"
  if mant.endsWith("."): mant.add "0"
  mant & expo

# =============================================================================
# Forward declarations
# =============================================================================

proc assign(e: Emitter, lhs, rhs: XLangNode)
proc fnRef(e: Emitter, f: FnInfo): Ex
proc lambda(e: Emitter, n: XLangNode, expected: TType): Ex
proc comprehension(e: Emitter, n: XLangNode): Ex
proc closureCall(e: Emitter, name: string, args: seq[XLangNode]): Option[Ex]
proc goSortSlice(e: Emitter, args: seq[XLangNode]): bool
proc rootName(n: XLangNode): string

proc isBlank(n: XLangNode): bool =
  n.kind == xnkIdentifier and n.identName == "_"

proc ident(src: string): XLangNode = XLangNode(kind: xnkIdentifier, identName: src)
proc nullCoalesce(e: Emitter, a, b: XLangNode, expected: TType): Ex
proc stmt(e: Emitter, n: XLangNode)
proc emitBlock(e: Emitter, n: XLangNode)
proc emitStmts(e: Emitter, n: XLangNode)

# =============================================================================
# Names
# =============================================================================

proc selfType(e: Emitter): TType =
  if e.cls.isNil: tUnknown else: named(e.cls.name)

proc inMember(e: Emitter): bool =
  ## Inside code where `self` exists: a method body or a constructor.
  e.cls != nil and (e.inCtor or (e.fn != nil and e.fn.kind == fkMethod))

proc fieldRef(e: Emitter, ti: TypeInfo, base: Ex, src: string): Option[Ex] =
  let i = ti.findField(src)
  if i >= 0:
    return some(ex(base.code & "." & ti.fields[i].name, ti.fields[i].typ, fChain))
  # a computed property: its getter is a zero-parameter member fn
  for f in ti.findMethods(src):
    if f.params.len == 0:
      e.calls(f)
      var r = ex(base.code & "." & f.name, f.ret, fChain)
      r.ifaceRead = ti.kind == tyInterface
      return some(r)
  none(Ex)

proc staticTable(e: Emitter, ti: TypeInfo, src: string): Option[Ex] =
  ## A static field promoted to a fn (`promoteStatics`): read by calling it.
  for f in ti.findStatics(src):
    if f.isGlobal and f.params.len == 0:
      e.calls(f)
      return some(ex("{} " & f.name, f.ret, fCall))
  none(Ex)

proc identifier(e: Emitter, n: XLangNode, expected: TType): Ex =
  let src = n.identName
  let local = e.lookup(src)
  if local.isSome: return ex(local.get.name, local.get.typ)
  if e.inMember and (src in ["this", "self"] or src == e.fn.selfName):
    return ex("self", e.selfType)
  if e.inMember:
    let f = e.fieldRef(e.cls, ex("self", e.selfType), src)
    if f.isSome: return f.get
  # this class's constants and statics, then those of the classes it is
  # nested in (Java's `MAX_HASH_LENGTH` inside GeoHash.HashHeights)
  var c0 = e.cls
  while c0 != nil:
    if (c0.src & "." & src) in e.m.classConsts:
      let c = e.m.classConsts[c0.src & "." & src]
      return ex(c.name, c.typ)
    let s = e.staticTable(c0, src)
    if s.isSome: return s.get
    c0 = c0.outer
  block:
    # a class's constant read where the class is not in scope here but was in
    # the source: a parameter default evaluated at the call site, a lambda
    # lifted out of its method. Taken when one class alone has it.
    var found: seq[ConstInfo]
    for k, c in e.m.classConsts:
      if k.endsWith("." & src): found.add c
    if found.len == 1 and src notin e.m.consts: return ex(found[0].name, found[0].typ)
  if e.cls != nil and e.cls.kind == tyEnum:
    # a rich enum's own member, named bare in its methods
    for (s, tn) in e.cls.enumMembers:
      if s == src: return ex(e.cls.name & "." & tn, named(e.cls.name), fChain)
  if src in e.m.consts: return ex(e.m.consts[src].name, e.m.consts[src].typ)
  for f in e.m.fns.getOrDefault(src, @[]):
    if f.isGlobal:
      e.calls(f)
      return ex("{} " & f.name, f.ret, fCall)
  if e.m.fns.getOrDefault(src, @[]).len == 1:
    return e.fnRef(e.m.fns[src][0])   # a fn named as a value
  case src
  of "true": return ex("true", tBool)
  of "false": return ex("false", tBool)
  of "nil", "null", "None", "undefined":
    return ex("none", if expected != nil and expected.kind == tkOpt: expected else: tUnknown)
  else: discard
  if e.m.sourceLang == "php":
    # PHP's predefined constants, as on a 64-bit build
    case src
    of "PHP_INT_SIZE": return ex("8", tInt)
    of "PHP_INT_MAX": return ex("9223372036854775807", tInt)
    of "PHP_INT_MIN": return ex("(-9223372036854775807 - 1)", tInt, fBin, 1)
    of "STR_PAD_LEFT": return ex("0", tInt)   # php_str_pad_Type's pad_type
    of "STR_PAD_RIGHT": return ex("1", tInt)
    of "STR_PAD_BOTH": return ex("2", tInt)
    of "PHP_EOL": return ex("\"\\n\"", tStr)
    of "TRUE": return ex("true", tBool)
    of "FALSE": return ex("false", tBool)
    else: discard
  # a unit variant named bare (`use Dir::*`, then `North`)
  let (sti, svi) = e.sumVariantOf(n, expected)
  if sti != nil and sti.genericParams.len == 0 and sti.variants[svi].fields.len == 0:
    return ex(sti.name & "." & sti.variants[svi].name, named(sti.name), fChain)
  # an enum member named bare (Nim's `Blue`, a C enum's): of the enum the
  # place wants, else of the one enum that has a member of that name
  let want = e.m.userType(expected)
  var owner: TypeInfo = nil
  if want != nil and want.kind == tyEnum:
    for (s, _) in want.enumMembers:
      if s == src: owner = want
  if owner.isNil:
    var count = 0
    for ti in e.m.types.values:
      if ti.kind != tyEnum: continue
      for (s, _) in ti.enumMembers:
        if s == src:
          owner = ti
          inc count
    if count > 1: owner = nil
  if owner != nil:
    for (s, tn) in owner.enumMembers:
      if s == src: return ex(owner.name & "." & tn, named(owner.name), fChain)
  # a unit struct named as a value (Rust's `Celsius`): its one value
  if e.m.sourceLang == "rust" and e.m.types.hasKey(src):
    let ti = e.m.types[src]
    if ti.kind == tyObject and ti.fields.len == 0 and ti.genericParams.len == 0:
      return ex("{} " & ti.name, named(ti.name), fCall)
  # module state Tuck cannot hold, or a name from outside the file
  e.note "unresolved name `" & src & "`"
  let ret = concrete(expected)
  let name = e.stub(src, @[], ret, "the value of `" & src & "`, which this file does not define")
  e.markIo()
  ex("{} " & name, ret, fCall)

# =============================================================================
# Calls
# =============================================================================


proc isSpread(n: XLangNode): bool =
  n.kind == xnkUnaryExpr and n.unaryOp == opSpread

proc packVariadic(params: seq[ParamInfo], args: seq[XLangNode]): seq[XLangNode] =
  ## Go `f(a, b, c)` with `c ...T` and more arguments than parameters: the
  ## trailing ones as one list; `f(a, xs...)` passes `xs` itself.
  if params.len == 0 or not params[^1].variadic: return args
  let at = params.len - 1
  if args.len == params.len and args[^1].argOf.isSpread:
    result = args[0 ..< at]
    result.add args[^1].argOf.unaryOperand
    return
  result = if args.len > at: args[0 ..< at] else: args
  var rest: seq[XLangNode]
  for i in at ..< args.len: rest.add args[i].argOf
  result.add XLangNode(kind: xnkArrayLiteral, elements: rest)

proc bindArgs(params: seq[ParamInfo], args: seq[XLangNode]): seq[XLangNode] =
  ## The argument each parameter receives, nil for none. Named arguments
  ## bind by source name, the rest by position.
  let args = packVariadic(params, args)
  var vals = newSeq[XLangNode](params.len)
  var pos = 0
  for a in args:
    if a.kind == xnkArgument and a.argName.isSome:
      for i, p in params:
        if p.src == a.argName.get: vals[i] = a.argOf
    else:
      while pos < params.len and vals[pos] != nil: inc pos
      if pos < params.len:
        vals[pos] = a.argOf
        inc pos
  vals

proc payload(e: Emitter, params: seq[ParamInfo], args: seq[XLangNode],
             plain = false): string =
  ## `{p1: a1, p2: a2}` for a callee with `params`. Named arguments bind by
  ## source name, the rest by position; a missing one takes the parameter's
  ## default. `plain`: every value that is not a name or a field read is
  ## bound to a `let` first (see `callMethod`).
  let vals = bindArgs(params, args)
  var parts: seq[string]
  for i, p in params:
    var x: Ex
    if vals[i] != nil: x = e.expr(vals[i], p.typ)
    elif p.default != nil: x = e.expr(p.default, p.typ)
    else: x = e.defaultValue(p.typ)
    x = e.asPayload(e.coerce(x, p.typ))
    if plain: x = e.pushValue(x)
    parts.add p.name & ": " & x.code
  "{" & parts.join(", ") & "}"

proc singleWriteBack(f: FnInfo): bool =
  ## A void fn with one write-back param returns just that param's value.
  f.writeBack.len == 1 and f.origRet.kind == tkVoid

proc wbField(e: Emitter, f: FnInfo, i: int, fresh = false): string =
  ## The field of a write-back fn's result that carries parameter `i` back:
  ## its name, unless a module-level fn or value has it (`ret.a` would read
  ## as a call of `a`: fields and fns share the call namespace).
  let pos = f.writeBack.find(i)
  if not fresh and f.ret != nil and f.ret.kind == tkRecord and f.origRet != nil and pos >= 0:
    # settled already (a fn of another module): the result's own field
    # after the fn's own result: its fields when it is a record (Go's several
    # results), else one `v0`, else nothing
    let own = if f.origRet.kind == tkRecord: f.origRet.fields.len
              elif f.origRet.kind == tkVoid: 0 else: 1
    let at = own + pos
    if at < f.ret.fields.len: return f.ret.fields[at].name
  let n = f.params[i].name
  if n in e.m.moduleValues or n in e.m.fns: n & "Out" else: n

proc writeBack(e: Emitter, call: Ex, f: FnInfo, args: seq[XLangNode]): Ex =
  ## A call to a fn with write-back params: its result bound to a temp, each
  ## write-back argument that is a place assigned what the callee left in it,
  ## and the fn's own result read off the temp.
  if f.writeBack.len == 0: return call
  let t = e.temp("ret")
  e.pre.add "let " & t & " = " & call.code
  let vals = bindArgs(f.params, args)
  for i in f.writeBack:
    var a = vals[i]
    if a.isNil: continue
    if a.kind == xnkUnaryExpr and a.unaryOp == opAddressOf: a = a.unaryOperand
    if a.kind == xnkRefExpr: a = a.refExpr
    if rootName(a).len == 0: continue   # not a place: nobody sees the write
    let target = e.assignTarget(a)
    e.pre.add target.code & " = " & t & (if f.singleWriteBack: "" else: "." & e.wbField(f, i))
  if f.origRet.kind == tkVoid: ex("", tVoid)
  elif f.origRet.kind == tkRecord: ex(t, f.origRet)
  else: ex(t & ".v0", f.origRet, fChain)

proc fnType(e: Emitter, f: FnInfo): TType =
  var ps: seq[TType]
  for p in f.params: ps.add p.typ
  e.m.fnSig(ps, f.ret)

proc fnRef(e: Emitter, f: FnInfo): Ex =
  ## `:name`, a fn as a value.
  let t = e.fnType(f)
  e.sigRefs.mgetOrPut(t.name, @[]).add f
  ex(":" & f.name, t)

proc callThrough(e: Emitter, fnVal: Ex, args: seq[XLangNode]): Ex =
  ## A call through a fn value: its fnsig names the payload's fields.
  let t = fnVal.typ
  if e.cur != nil and t.name notin e.cur.sigCalls: e.cur.sigCalls.add t.name
  var params: seq[ParamInfo]
  for f in t.fields: params.add ParamInfo(src: f.name, name: f.name, typ: f.typ)
  let pl = if params.len == 0: "{}" else: e.payload(params, args)
  let target = if fnVal.form in {fAtom, fChain}: fnVal else: e.hoist(fnVal)
  ex(pl & " " & target.code, t.elem, fCall)

proc instanceFor(e: Emitter, f: FnInfo, args: seq[XLangNode], expected: TType): FnInfo =
  ## The instance of generic fn `f` this call uses: its type parameters
  ## bound from the arguments' types, then from the type the result goes to.
  ## The arguments are typed by translating them and dropping what that
  ## hoisted: the call site translates them again.
  if f.typeVars.len == 0: return f
  var bound = initTable[string, TType]()
  let (ps, ret) = f.srcSignature
  let saved = e.mark
  for i, a in args:
    if i < ps.len and ps[i] != nil:
      e.m.unify(ps[i], e.expr(a.argOf).typ, f.typeVars, bound)
  e.rewind saved
  if ret.isSome and expected != nil: e.m.unify(ret.get, expected, f.typeVars, bound)
  for v in f.typeVars:
    if v notin bound:
      e.note "type parameter `" & v & "` of `" & f.src & "` not inferred: read as int"
  e.m.instantiate(f, bound)

proc callFn(e: Emitter, f0: FnInfo, args: seq[XLangNode], expected: TType = nil): Ex =
  ## A call to a module-level fn (free, static or constructor).
  let f = e.instanceFor(f0, args, expected)
  e.calls(f)
  let pl = if f.params.len == 0: "{}" else: e.payload(f.params, args)
  e.writeBack(ex(pl & " " & f.name, f.ret, fCall), f, args)

proc callMethod(e: Emitter, recv: Ex, f0: FnInfo, args: seq[XLangNode],
                expected: TType = nil): Ex =
  let f = e.instanceFor(f0, args, expected)
  e.calls(f)
  var r: Ex
  if recv.form in {fCall, fIf, fBin, fUnary} and f.src in e.mutators:
    # `new BaseCode(b).decodeBytes(x)`: a method that changes its object
    # needs a `var` to change, even a temporary one
    let name = e.temp()
    e.pre.add "var " & name & " = " & recv.code
    r = ex(name, recv.typ)
  else:
    r = e.asReceiver(recv)
  if f.params.len == 0:
    if '.' in r.code and e.cls != nil and e.cls.findMethods(f.name).len > 0 and f.owner != e.cls:
      # through a field, beside the enclosing class's member of that name: the
      # bare form reaches the enclosing one (tuck#254), the payload form not
      return ex(r.code & "." & f.name & " {}", f.ret, fCall)
    result = ex(r.code & "." & f.name, f.ret, fChain)
    result.ifaceRead = f.owner != nil and f.owner.kind == tyInterface
    return
  # plain values only: a list literal (or an operator over one) in a method
  # call's payload crashes the Tuck compiler's Nim lowering (a node id held
  # twice); a free fn's payload takes them
  e.writeBack(ex(r.code & "." & f.name & " " & e.payload(f.params, args, plain = true),
                 f.ret, fCall), f, args)

proc stubCall(e: Emitter, name: string, recv: Option[Ex], args: seq[XLangNode],
              expected: TType, what: string): Ex =
  ## A call to something outside the file: a pending fn whose parameters are
  ## typed from the arguments and whose result is typed from the context.
  var params: seq[tuple[name: string, typ: TType]]
  var vals: seq[string]
  if recv.isSome:
    let r = e.asPayload(recv.get)
    params.add (name: "target", typ: concrete(r.typ))
    vals.add r.code
  for i, a in args:
    # an argument is a value, so a stub standing in for it returns one
    let x = e.asPayload(e.expr(a.argOf, tUnknown))
    var pname = if a.kind == xnkArgument and a.argName.isSome: valueName(a.argName.get)
                else: "arg" & $i
    params.add (name: pname, typ: concrete(x.typ))
    vals.add x.code
  let ret = if expected.isNil: tVoid else: concrete(expected)
  let stubName = e.stub(name, params, ret, "stands in for `" & what & "`")
  e.note "external call `" & what & "` left pending"
  e.markIo()
  var parts: seq[string]
  for i, p in params: parts.add p.name & ": " & vals[i]
  ex("{" & parts.join(", ") & "} " & stubName, ret, fCall)

proc jvSeqText(e: Emitter, x: Ex): Ex

proc isTypeName(e: Emitter, n: XLangNode): TypeInfo

proc enumFn(e: Emitter, ti: TypeInfo, what: string): string =
  ## A fn over enum `ti` by a `match`: `ordinal` (its position) or `name`
  ## (its source spelling, as Java's `name()` and `toString()` give it).
  result = what & "Of" & ti.name
  var body = "fn " & result & "({self: " & ti.name & "}) -> " &
             (if what == "ordinal": "int" else: "str") & ":\n  match self:"
  for i, (s, tn) in ti.enumMembers:
    body.add "\n    " & tn & ":\n      return " &
             (if what == "ordinal": $i else: "\"" & s & "\"")
  e.helper(result, body)

proc enumCall(e: Emitter, ti: TypeInfo, what: string, x: Ex): Ex =
  let f = e.enumFn(ti, what)
  ex("{self: " & e.asPayload(x).code & "} " & f, if what == "ordinal": tInt else: tStr, fCall)

proc namesValue(e: Emitter, n: XLangNode): bool =
  ## Whether a dotted name reads a value (a local, a field, an enum member, a
  ## class constant or static table) rather than naming a class or package:
  ## `Direction.RIGHT.equals(x)` and `BASE32.charAt(i)` are method calls.
  proc ofType(ti: TypeInfo, s: string): bool =
    if (ti.src & "." & s) in e.m.classConsts: return true
    for f in ti.statics:   # by its exact name: `Bytes` is not a static `BYTES`
      if f.src == s and f.isGlobal and f.params.len == 0: return true
    if ti.kind == tyEnum:
      for (src, _) in ti.enumMembers:
        if src == s: return true
    false
  case n.kind
  of xnkIdentifier:
    let s = n.identName
    if e.lookup(s).isSome or s in e.m.consts: return true
    if e.cls != nil:
      if e.inMember and e.cls.findField(s) >= 0: return true
      if ofType(e.cls, s): return true
    false
  of xnkMemberAccessExpr:
    let ti = e.isTypeName(n.memberExpr)
    if ti != nil: return ofType(ti, n.memberName)
    e.namesValue(n.memberExpr)
  else: false

proc toStr(e: Emitter, x: Ex): Ex =
  if x.typ.kind == tkStr and x.typ.name == "error":
    return e.libCall("errText", @[x], tStr)   # a nil error prints `<nil>`
  if x.typ.kind == tkStr: return x
  if x.typ.kind == tkInt and x.typ.name == "uint64":
    return e.libCall("u64Str", @[x], tStr)   # its unsigned value
  if x.typ.kind == tkSeq and e.m.sourceLang == "go":
    return e.libCall("fmtSeq", @[x], tStr)   # `[1 2 3]`, as fmt prints a slice
  if e.m.sourceLang == "rust" and x.typ.kind == tkFloat:
    return e.libCall("rsFloatStr", @[x], tStr)   # Display: `7`, never `1e20`
  if e.m.sourceLang == "go" and x.typ.kind == tkFloat:
    return e.libCall("goFloatStr", @[x], tStr)   # `%v`: `7`, `1e+06`, `+Inf`
  if e.m.sourceLang in JvmLangs:
    # `Double.toString`: `45.0`, `1.0E-5`; a collection as `[a, b]`
    if x.typ.kind == tkFloat: return e.libCall("jvFloatStr", @[x], tStr)
    if x.typ.kind == tkSeq: return e.jvSeqText(x)
    let ti = e.m.userType(x.typ)
    if ti != nil and ti.kind == tyEnum: return e.enumCall(ti, "name", x)   # `RIGHT`
  if e.m.sourceLang == "python" and x.typ.isKnown:
    # `print` writes `str(x)`: pycompat's `builtins_str`, where it has one
    let c = e.compatCall(@["builtins_str"], @[x])
    if c.isSome: return c.get
  if e.m.sourceLang == "php" and x.typ.kind in {tkBool, tkOpt}:
    # `echo`'s text of a bool or an absent result: phpcompat's `php_strval`
    # (`false` is "", an absent `strpos` result too)
    let c = e.compatCall(@["php_strval"], @[x])
    if c.isSome: return c.get
  if e.m.sourceLang == "d" and x.typ.kind == tkFloat:
    return e.libCall("dFloatStr", @[x], tStr)   # `%g`: `7`, `0.333333`, `1e+06`
  if e.m.sourceLang == "typescript" and x.typ.kind == tkFloat:
    return e.libCall("jsNumStr", @[x], tStr)   # `7`, `0.1`, `1e+21`
  if e.m.sourceLang == "haxe" and x.typ.kind == tkFloat:
    return e.libCall("hxFloatStr", @[x], tStr)   # Haxe's interpreter's and JS target's
  if e.m.sourceLang == "nim":
    # `$Green` is the member's name
    let ti = e.m.userType(x.typ)
    if ti != nil and ti.kind == tyEnum: return e.enumCall(ti, "name", x)
  if e.m.sourceLang == "csharp":
    # .NET's layout: `7` and `1E+20` for doubles, `True` for bools
    if x.typ.kind == tkFloat: return e.libCall("csFloatStr", @[x], tStr)
    if x.typ.kind == tkBool: return e.libCall("csBoolStr", @[x], tStr)
  e.useImport "str"
  let r = e.asReceiver(x)
  ex(r.code & ".toStr", tStr, fChain)

proc joinedText(e: Emitter, args: seq[XLangNode]): Ex =
  ## The text a print-like call writes: its arguments, stringified, joined by
  ## spaces (Python `print(a, b)`, Go `fmt.Println(a, b)`).
  if args.len == 0: return ex("\"\"", tStr)
  var texts: seq[Ex]   # each stringified as it is read, so their effects keep their order
  for a in args:
    let v = e.expr(a.argOf)
    if e.m.sourceLang == "go" and args.len == 1 and v.typ.kind == tkRecord and
       a.argOf.kind == xnkCallExpr:
      # `fmt.Println(f())` with `f` returning several results prints each
      let r = e.hoist(v)
      for f in r.typ.fields: texts.add e.toStr(ex(r.code & "." & f.name, f.typ, fChain))
    else:
      texts.add e.toStr(v)
  var acc = texts[0]
  for t in texts[1 .. ^1]:
    let r = e.asOperand(t, 1, true)
    acc = ex(e.asOperand(acc, 1, false).code & " + \" \" + " & r.code, tStr, fBin, 1)
  acc

proc printCall(e: Emitter, fnName: string, args: seq[XLangNode]): Ex =
  e.useImport "console"
  e.markIo()
  let text = e.asPayload(e.joinedText(args))
  ex("{text: " & text.code & "} " & fnName, tVoid, fCall)

proc mathCall(e: Emitter, name: string, args: seq[XLangNode], expected: TType): Option[Ex] =
  ## `Math.Sqrt`, `math.Pow`, `abs`, `min`, `max` and friends.
  let lname = name.toLowerAscii
  if e.m.sourceLang == "go" and name in ["Inf", "NaN"]:
    # Go's `math.Inf(sign)` (+Inf for sign >= 0) and `math.NaN()`
    if name == "NaN":
      return (if args.len == 0: some(e.libCall("f64Nan", @[], tFloat)) else: none(Ex))
    if args.len != 1: return none(Ex)
    let inf = e.asPayload(e.libCall("f64Inf", @[], tFloat))
    let sign = e.foldInt(args[0].argOf)
    if sign.isSome:
      return some(if sign.get >= 0: inf else: ex("0.0 - " & inf.code, tFloat, fBin, 1))
    let sg = e.asPayload(e.coerce(e.expr(args[0].argOf, tInt), tInt))
    return some(e.hoist(ex("if " & sg.code & " >= 0: " & inf.code & " else: 0.0 - " & inf.code,
                           tFloat, fIf)))
  case lname
  of "floor", "ceil", "ceiling":
    if args.len != 1: return none(Ex)
    let a = e.coerce(e.expr(args[0].argOf, tFloat), tFloat)
    let f = e.libCall(if lname == "floor": "f64Floor" else: "f64Ceil", @[a], tFloat)
    # Python's `math.floor` and `math.ceil` give an int
    if e.m.sourceLang == "python": return some(ex(e.asReceiver(f).code & " ~int", tInt, fUnary))
    return some(f)
  of "fmod", "mod":
    # C's fmod: Go's `math.Mod`, Python's `math.fmod`, D's `fmod`
    if args.len != 2 or (lname == "mod" and e.m.sourceLang != "go"): return none(Ex)
    let a = e.coerce(e.expr(args[0].argOf, tFloat), tFloat)
    let b = e.coerce(e.expr(args[1].argOf, tFloat), tFloat)
    return some(e.libCall("floatRem", @[a, b], tFloat))
  of "log2", "log10", "log1p":
    if args.len != 1: return none(Ex)
    e.useImport "math"
    let a = e.asPayload(e.coerce(e.expr(args[0].argOf, tFloat), tFloat))
    if lname == "log1p": return some(ex("{value: " & a.code & " + 1.0} ln", tFloat, fCall))
    let base = if lname == "log2": "2.0" else: "10.0"
    let l = e.hoist(ex("{value: " & a.code & "} ln", tFloat, fCall))
    let b = e.hoist(ex("{value: " & base & "} ln", tFloat, fCall))
    return some(ex(l.code & " /f " & b.code, tFloat, fBin, 2))
  of "log":
    if args.len != 2: return e.mathCall("ln", args, expected)
    # `math.log(x, base)`: ln x / ln base
    e.useImport "math"
    let a = e.asPayload(e.coerce(e.expr(args[0].argOf, tFloat), tFloat))
    let b = e.asPayload(e.coerce(e.expr(args[1].argOf, tFloat), tFloat))
    let la = e.hoist(ex("{value: " & a.code & "} ln", tFloat, fCall))
    let lb = e.hoist(ex("{value: " & b.code & "} ln", tFloat, fCall))
    return some(ex(la.code & " /f " & lb.code, tFloat, fBin, 2))
  of "trunc", "truncate", "exp", "tan", "asin", "acos", "atan", "sinh", "cosh", "tanh",
     "cbrt", "round":
    # std.math's, libm's. `round` only where it is C's (a half away from
    # zero): Java's, JavaScript's, C#'s and Python's differ, and have their own
    if args.len != 1: return none(Ex)
    if lname == "round" and e.m.sourceLang notin ["go", "rust", "d", "nim", "c", "cpp"]:
      return none(Ex)
    e.useImport "math"
    let a = e.asPayload(e.coerce(e.expr(args[0].argOf, tFloat), tFloat))
    let fname = if lname == "truncate": "trunc" else: lname
    let r = ex("{value: " & a.code & "} " & fname, tFloat, fCall)
    # Python's `math.trunc` gives an int, as its floor and ceil do
    if lname == "trunc" and e.m.sourceLang == "python": return some(ex(e.asReceiver(r).code & " ~int", tInt, fUnary))
    return some(r)
  of "atan2", "hypot":
    if args.len != 2: return none(Ex)
    e.useImport "math"
    let a = e.asPayload(e.coerce(e.expr(args[0].argOf, tFloat), tFloat))
    let b = e.asPayload(e.coerce(e.expr(args[1].argOf, tFloat), tFloat))
    let fields = if lname == "atan2": ("y", "x") else: ("x", "y")
    return some(ex("{" & fields[0] & ": " & a.code & ", " & fields[1] & ": " & b.code & "} " & lname,
                   tFloat, fCall))
  of "sqrt", "sin", "cos", "ln":
    if args.len != 1: return none(Ex)
    e.useImport "math"
    let a = e.asPayload(e.coerce(e.expr(args[0].argOf, tFloat), tFloat))
    let fname = if lname == "log": "ln" else: lname
    return some(ex("{value: " & a.code & "} " & fname, tFloat, fCall))
  of "pow":
    if args.len != 2: return none(Ex)
    e.useImport "math"
    let a = e.asPayload(e.coerce(e.expr(args[0].argOf, tFloat), tFloat))
    let b = e.asPayload(e.coerce(e.expr(args[1].argOf, tFloat), tFloat))
    return some(ex("{base: " & a.code & ", exp: " & b.code & "} pow", tFloat, fCall))
  of "abs":
    if args.len != 1: return none(Ex)
    let a = e.asPayload(e.expr(args[0].argOf))
    if a.typ.kind == tkFloat:
      e.helper("absF64", "fn absF64({x: f64}) -> f64:\n  if x < 0.0:\n    return 0.0 - x\n  return x")
      return some(ex("{x: " & a.code & "} absF64", tFloat, fCall))
    e.helper("absInt", "fn absInt({x: int}) -> int:\n  if x < 0:\n    return 0 - x\n  return x")
    return some(ex("{x: " & a.code & "} absInt", tInt, fCall))
  of "min", "max":
    if args.len != 2: return none(Ex)
    var a = e.expr(args[0].argOf)
    var b = e.expr(args[1].argOf)
    let isF = a.typ.kind == tkFloat or b.typ.kind == tkFloat
    let t = if isF: tFloat else: tInt
    a = e.asPayload(e.coerce(a, t))
    b = e.asPayload(e.coerce(b, t))
    let suffix = if isF: "F64" else: "Int"
    let tn = if isF: "f64" else: "int"
    let cmp = if lname == "min": "<" else: ">"
    let hname = lname & suffix
    e.helper(hname, "fn " & hname & "({a: " & tn & ", b: " & tn & "}) -> " & tn &
             ":\n  if a " & cmp & " b:\n    return a\n  return b")
    return some(ex("{a: " & a.code & ", b: " & b.code & "} " & hname, t, fCall))
  else:
    return none(Ex)

proc isTypeName(e: Emitter, n: XLangNode): TypeInfo =
  ## The user type `n` names, when it is a bare name no local shadows.
  if n.kind == xnkIdentifier and e.lookup(n.identName).isNone:
    return e.m.typeOfDecl(n.identName)
  if n.kind in {xnkNamedType, xnkGenericType}:
    return e.m.typeOfDecl(if n.kind == xnkNamedType: n.typeName else: n.genericTypeName)
  nil

proc pickByTypes(e: Emitter, cands: seq[FnInfo], args: seq[XLangNode]): FnInfo =
  ## The overload to call: by arity (`pickOverload`), and when several take
  ## that many arguments, the one whose parameter types the arguments fit
  ## (Java's `encodeHash(LatLong, int)` and `encodeHash(double, double)`).
  ## The arguments are typed by translating them and dropping what that
  ## hoisted: the call site translates them again.
  var same: seq[FnInfo]
  for f in cands:
    if f.params.len == args.len: same.add f
  if same.len <= 1: return pickOverload(cands, args.len)
  let saved = e.mark
  var ts: seq[TType]
  for a in args: ts.add e.expr(a.argOf).typ
  e.rewind saved
  var bestScore = -1
  for f in same:
    var score = 0
    var fits = true
    for i, p in f.params:
      let t = ts[i]
      if not t.isKnown or not p.typ.isKnown: discard
      elif sameType(p.typ, t): score += 2
      elif t.kind == tkInt and p.typ.kind == tkFloat: score += 1   # widening
      else: fits = false
    if fits and score > bestScore:
      result = f
      bestScore = score
  if result.isNil: result = same[0]

const MathNames = ["ceil", "floor", "round", "trunc", "abs", "sqrt", "min", "max", "pow",
                   "exp", "ln", "log", "log2", "log10", "sin", "cos", "tan", "hypot"]
  ## builtins a program's own fn may share a name with (pixie's `ceil(image)`)

proc argsFit(e: Emitter, f: FnInfo, args: seq[XLangNode]): bool =
  ## Whether `args` can be `f`'s: false only for a clear mismatch, a number,
  ## text or truth value where `f` takes one of the program's own types (or
  ## the reverse), so that `ceil(x)` of a float is the builtin's.
  let saved = e.mark
  var ts: seq[TType]
  for a in args: ts.add e.expr(a.argOf).typ
  e.rewind saved
  const Plain = {tkInt, tkFloat, tkStr, tkBool}
  for i, p in f.params:
    if i >= ts.len: break
    let t = ts[i]
    if t.isNil or p.typ.isNil: continue
    if (t.kind in Plain and p.typ.kind == tkNamed) or (p.typ.kind in Plain and t.kind == tkNamed):
      return false
  true

proc fieldValues(e: Emitter, ti: TypeInfo): seq[string] =
  ## `name: value` for every field of `ti`, from its initializer or its
  ## type's zero value. An initializer may read a field initialized before
  ## it (`long[] array = new long[cap]`): such a field's value is bound to a
  ## local first, in a scope of its own, so a constructor body's `cap` still
  ## means `self.cap`.
  var readLater: HashSet[string]
  for fl in ti.fields:
    if fl.init != nil:
      walkAll(fl.init, proc (k: XLangNode) =
        if k.kind == xnkIdentifier: readLater.incl k.identName)
  e.scopes.add initTable[string, Local]()
  for fl in ti.fields:
    var v = if fl.init != nil: e.coerce(e.expr(fl.init, fl.typ), fl.typ)
            else: e.defaultValue(fl.typ)
    v = e.asPayload(v)
    if fl.src in readLater and fl.init != nil:
      let nm = e.locals.fresh(fl.name & "Init")
      e.flush()
      e.line "let " & nm & " = " & v.code
      e.scopes[^1][fl.src] = Local(name: nm, typ: fl.typ)
      v = ex(nm, fl.typ)
    result.add fl.name & ": " & v.code
  e.scopes.setLen e.scopes.len - 1

proc initCallsMethods(ti: TypeInfo): bool =
  ## Whether a field initializer of `ti` calls one of its own methods
  ## (Kotlin's `private val salt = whatSalt(s)`): there is no object to call
  ## it on until every field has a value.
  var found = false
  for fl in ti.fields:
    if fl.init.isNil: continue
    walkAll(fl.init, proc (k: XLangNode) =
      if k.kind == xnkCallExpr:
        let c = k.callee
        if c.kind == xnkIdentifier and ti.findMethods(c.identName).len > 0: found = true
        elif c.kind == xnkMemberAccessExpr and c.memberExpr.kind == xnkThisExpr: found = true)
  found

proc construct(e: Emitter, ti: TypeInfo, args: seq[XLangNode], expected: TType): Ex =
  if ti.kind != tyObject:
    return e.hole("construct " & ti.src, named(ti.name))
  let f = e.pickByTypes(ti.ctors, args)
  if f != nil: return e.callFn(f, args)
  if ti.ctors.len == 0:
    # no constructor: the object's own construction, every field named
    var named = false
    for a in args:
      if a.kind == xnkArgument and a.argName.isSome: named = true
    if args.len == 0 and ti.fields.len > 0:
      return ex("{" & e.fieldValues(ti).join(", ") & "} " & ti.built, named(ti.name), fCall)
    if args.len == 0 or args.len == ti.fields.len or named:
      var params: seq[ParamInfo]
      for fl in ti.fields:
        params.add ParamInfo(src: fl.src, name: fl.name, typ: fl.typ, default: fl.init)
      return ex(e.payload(params, args) & " " & ti.built, named(ti.name), fCall)
  e.hole("new " & ti.src & " with " & $args.len & " arguments", named(ti.name))

proc seqMethod(e: Emitter, recvNode: XLangNode, recv: Ex, name: string,
               args: seq[XLangNode]): Option[Ex] =
  ## List operations on a `Seq`.
  if recv.typ.kind != tkSeq and recv.typ.kind != tkUnknown: return none(Ex)
  if name in LenNames and args.len == 0:
    e.useImport "seq"
    return some(ex(e.asReceiver(recv).code & ".len", tInt, fChain))
  if name in ["get", "Get", "ElementAt", "at"] and args.len == 1 and recv.typ.kind == tkSeq:
    let i = e.expr(args[0].argOf, tInt)
    return some(ex(e.asReceiver(recv).code & "[" & i.code & "]", recv.typ.elem, fChain))
  none(Ex)

proc strMethod(e: Emitter, recv: Ex, name: string, args: seq[XLangNode]): Option[Ex] =
  if name in ["ToString", "toString", "String", "str", "__str__"] and args.len == 0:
    return some(e.toStr(recv))
  if recv.typ.kind != tkStr: return none(Ex)
  if name in LenNames and args.len == 0:
    return some(ex(e.asReceiver(recv).code & ".len", tInt, fChain))
  if name in ["charAt", "CharAt"] and args.len == 1:
    e.useImport "str"
    let r = e.asPayload(recv)
    let i = e.asPayload(e.expr(args[0].argOf, tInt))
    return some(ex("{s: " & r.code & ", index: " & i.code & "} charAt", tChar, fCall))
  if name in ["equals", "Equals"] and args.len == 1:
    let r = e.asOperand(recv, 0, false)
    let a = e.asOperand(e.expr(args[0].argOf, tStr), 0, true)
    return some(ex(r.code & " == " & a.code, tBool, fBin, 0))
  none(Ex)

# --- Python's builtins and methods ----------------------------------------------
# `len`, `str` and the rest every language spells alike live in builtinCall;
# these are Python's own: `list(s)`, `sorted`, `set`, `"sep".join(xs)`,
# `s.startswith(("a", "b"))`. A set is a list holding each value once
# (`seqUnique`), in first-seen order: Python's own order for a set of strs
# varies from run to run, so first-seen is one of its orders.

proc asSeq(e: Emitter, x: Ex): Ex =
  ## An iterable as a list: a str's characters, a dict's keys.
  case x.typ.kind
  of tkStr: e.libCall("strChars", @[x], seqOf(tStr))
  of tkMap:
    e.useImport "seq"
    ex(e.asReceiver(x).code & ".keys", seqOf(x.typ.key), fChain)
  else: x

proc pyBuiltin(e: Emitter, name: string, args: seq[XLangNode], expected: TType): Option[Ex] =
  case name
  of "list", "tuple":
    if args.len == 0:
      let t = if expected != nil and expected.kind == tkSeq: expected else: seqOf(tUnknown)
      return some(Ex(code: "[]", typ: t, form: fEmptyList))
    if args.len == 1:
      var x = e.asSeq(e.expr(args[0].argOf))
      if x.typ.kind == tkSeq:
        x.typ = seqOf(x.typ.elem)   # a list, no longer a set
        return some(x)
  of "set", "frozenset":
    if args.len == 0:
      var t = seqOf(if expected != nil and expected.kind == tkSeq: expected.elem else: tUnknown)
      t.name = "set"
      return some(Ex(code: "[]", typ: t, form: fEmptyList))
    if args.len == 1:
      let x = e.asSeq(e.expr(args[0].argOf))
      if x.typ.kind == tkSeq:
        var t = seqOf(x.typ.elem)
        t.name = "set"
        return some(e.libCall("seqUnique", @[x], t))
  of "isinstance":
    if args.len == 2:
      # every value here has the one static type its declaration gives it
      e.note "`isinstance(...)` decided by static types: true"
      return some(ex("true", tBool))
  of "bool":
    if args.len == 1: return some(e.truthy(e.expr(args[0].argOf)))
  else: discard
  none(Ex)

proc compPush(e: Emitter, args: seq[XLangNode]): Ex =
  ## One value (a dict comprehension: one key and value) into the
  ## comprehension being built.
  let c = e.comps[^1]
  if c.isMap:
    let k = e.expr(args[0].argOf, tUnknown)
    let v = e.expr(args[1].argOf, tUnknown)
    e.comps[^1].key = k.typ
    e.comps[^1].elem = v.typ
    let m = ex(c.name, mapOf(k.typ, v.typ))
    let call = e.libCall("mapSet", @[m, k, v], m.typ)
    e.flush()
    e.line c.name & " = " & call.code
  else:
    let v = e.pushValue(e.expr(args[0].argOf, tUnknown))
    e.comps[^1].elem = v.typ
    e.useImport "seq"
    e.flush()
    e.line c.name & " = " & c.name & ".push {value: " & v.code & "}"
  ex("", tVoid)

proc widenChoice(e: Emitter, c: Comp) =
  ## The int-valued lines a choice wrote before a branch turned out a float,
  ## rewritten as floats. A literal stays: Tuck takes `0` into an f64.
  for w in c.written:
    if w.value.code.allCharsInSet({'0'..'9', '-'}): continue
    var at = w.at
    if at >= e.lines.len or e.lines[at] != w.line: at = e.lines.find(w.line)
    if at < 0: continue
    let lead = w.line[0 ..< w.line.len - w.line.strip(trailing = false).len]
    e.lines[at] = lead & c.name & " = " & e.coerce(w.value, tFloat).code

proc choiceSet(e: Emitter, args: seq[XLangNode]): Ex =
  ## A branch's value into the variable its if or switch expression yields.
  let c = e.choices[^1]
  var v = e.expr(args[0].argOf, if c.guessed: tUnknown else: c.elem)
  if c.guessed and c.elem.kind == tkInt and v.typ.kind == tkFloat:
    # Haxe's `d < 0 ? 0 : d`: the int branch came first, the value is a float
    e.choices[^1].elem = tFloat
    e.widenChoice(e.choices[^1])
  elif c.elem.isKnown: v = e.coerce(v, c.elem)
  elif v.typ.isKnown and v.typ.kind != tkVoid:
    e.choices[^1].elem = v.typ
    e.choices[^1].guessed = true
  if v.form == fEmptyList: v.form = fAtom
  e.flush()
  if v.code.len == 0:
    # a branch ending in a call with no result (already written): no value
    return ex("", tVoid)
  let line = spaces(e.ind) & c.name & " = " & v.code
  if e.choices[^1].elem.kind == tkInt:
    e.choices[^1].written.add (e.lines.len, line, v)
  e.lines.add line
  ex("", tVoid)

proc goBuiltin(e: Emitter, name: string, args: seq[XLangNode], expected: TType,
               isStmt: bool): Option[Ex]

proc wrapTo(e: Emitter, x: Ex, t: TType): Ex =
  ## `x` wrapped to the width of Go int type `t`: masked when unsigned,
  ## masked and sign-extended when signed. `x` itself when `t` is 64 bits.
  let (bits, signed) = intWidth(t)
  if bits >= 64:
    result = x
    result.typ = t
    return
  e.useImport "bits"
  let mask = (1'i64 shl bits) - 1
  if not signed:
    return ex("{a: " & e.asPayload(x).code & ", b: " & $mask & "} andInt", t, fCall)
  # signed: shift into the unsigned range, mask, shift back
  let half = 1'i64 shl (bits - 1)
  let shifted = ex(e.asOperand(x, 1, false).code & " + " & $half, tInt, fBin, 1)
  let masked = e.hoist(ex("{a: " & shifted.code & ", b: " & $mask & "} andInt", tInt, fCall))
  ex(masked.code & " - " & $half, t, fBin, 1)

proc intResult(l, r: Ex): TType =
  ## The type of Go int arithmetic over `l` and `r`: the sized one, as an
  ## untyped constant takes the other operand's type.
  if l.typ.kind == tkInt and l.typ.name.len > 0: l.typ
  elif r.typ.kind == tkInt and r.typ.name.len > 0: r.typ
  else: tInt

proc u64Op(t: TType, op: BinaryOp): string =
  ## The helper Go uint64 arithmetic `op` needs, "" for none: Tuck's own is
  ## overflow-checked and signed.
  if t.isNil or t.kind != tkInt or t.name != "uint64": return ""
  case op
  of opAdd: "wrapAdd"
  of opSub: "wrapSub"
  of opMul: "wrapMul"
  of opDiv, opIntDiv: "u64Div"
  of opMod: "u64Mod"
  else: ""

proc wraps(t: TType, op: BinaryOp): bool =
  ## Whether Go int arithmetic `op` on `t` can leave `t`'s range. `rune`
  ## add/sub are left alone: code points never come near the edge, and
  ## wrapping every `r - '0'` would bury the code.
  let (bits, signed) = intWidth(t)
  if bits >= 64: return false
  case op
  of opAdd, opSub: not (signed and t.name == "rune")
  of opMul, opShiftLeft: true
  else: false

proc listLiteral(e: Emitter, elems: seq[XLangNode], expected: TType): Ex
proc mapLiteral(e: Emitter, n: XLangNode, expected: TType): Ex

proc builtinCall(e: Emitter, name: string, args: seq[XLangNode], expected: TType,
                 isStmt: bool): Option[Ex] =
  ## Free-standing calls every source language has a spelling for.
  if e.m.sourceLang == "go":
    let g = e.goBuiltin(name, args, expected, isStmt)
    if g.isSome: return g
  case name
  of "print", "println", "echo", "puts":
    # PHP's `echo` and `print` write their text as it is, newline included
    return some(e.printCall(if e.m.sourceLang == "php" and name in ["echo", "print"]: "print"
                            else: "printLine", args))
  of "count", "strlen":
    if e.m.sourceLang == "php" and args.len == 1:
      return e.builtinCall("len", args, expected, isStmt)
  of KtListBuilders:
    if e.m.sourceLang == "kotlin":
      # Kotlin's collection builders: a list (a set: a list holding each value once)
      var elems: seq[XLangNode]
      for a in args: elems.add a.argOf
      var x = e.listLiteral(elems, expected)
      if name in ["mutableSetOf", "setOf", "hashSetOf", "linkedSetOf", "emptySet", "sortedSetOf"]:
        x.typ = seqOf(x.typ.elem)
        x.typ.name = if name == "sortedSetOf": "sortedset" else: "set"
        if elems.len > 0:
          e.note "`" & name & "(...)` read as a list: its values are taken to be distinct" &
                 (if name == "sortedSetOf": " and in order" else: "")
      return some(x)
  of KtMapBuilders:
    if e.m.sourceLang == "kotlin":
      # `mapOf(k to v, ...)`: each `k to v` is a pair (a two-element tuple)
      var entries: seq[XLangNode]
      for a in args:
        let p = a.argOf
        if p.kind != xnkTupleExpr or p.elements.len != 2: return none(Ex)
        entries.add XLangNode(kind: xnkDictEntry, key: p.elements[0], value: p.elements[1])
      return some(e.mapLiteral(XLangNode(kind: xnkMapLiteral, entries: entries), expected))
  of "toHexString", "toOctalString", "toBinaryString":
    if e.m.sourceLang in JvmLangs and args.len == 1:
      # `Long.toHexString(n)`, of a non-negative n
      let base = case name
                 of "toHexString": "16"
                 of "toOctalString": "8"
                 else: "2"
      return some(e.libCall("intRadix", @[e.expr(args[0].argOf, tInt), ex(base, tInt),
                                         ex("false", tBool)], tStr))
  of "len":
    if args.len == 1:
      var x = e.expr(args[0].argOf)
      # `"hello".len` reads std seq's `len`: a literal is bound first
      if x.typ.kind == tkStr and x.code.startsWith("\""): x = e.hoist(x)
      if x.typ.kind == tkMap:
        e.useImport "seq"
        return some(ex(e.asReceiver(x).code & ".keys.len", tInt, fChain))
      if x.typ.kind == tkSeq: e.useImport "seq"
      return some(ex(e.asReceiver(x).code & ".len", tInt, fChain))
  of "str", "String":
    if args.len == 1: return some(e.toStr(e.expr(args[0].argOf)))
  of "int", "Int":
    if args.len == 1:
      let x = e.expr(args[0].argOf)
      if x.typ.kind == tkFloat:
        return some(ex(e.asReceiver(x).code & " ~int", tInt, fUnary))
      if x.typ.kind == tkInt: return some(x)
  of "float", "float64", "double", "Float":
    if args.len == 1: return some(e.coerce(e.expr(args[0].argOf), tFloat))
  of "append":
    # Go: `xs = append(xs, v)`
    if args.len == 2:
      e.useImport "seq"
      let xs = e.expr(args[0].argOf)
      let elemT = if xs.typ.kind == tkSeq: xs.typ.elem else: nil
      let v = e.pushValue(e.coerce(e.expr(args[1].argOf, elemT), elemT))
      return some(ex(e.asReceiver(xs).code & ".push {value: " & v.code & "}", xs.typ, fCall))
  of "panic":
    e.useImport "console"
    e.useImport "sys"
    e.markIo()
    let text = e.asPayload(e.joinedText(args))
    e.pre.add "{text: " & text.code & "} printError"
    return some(ex("{code: 1} exit", tVoid, fCall))
  else: discard
  let m = e.mathCall(name, args, expected)
  if m.isSome: return m
  none(Ex)

# --- Go's standard library -----------------------------------------------------
# What a Go library calls most, mapped onto Tuck's std and the helpers in
# tuck_lib. An `error` is its message here (nil is ""), and a
# `strings.Builder` its text so far.

proc concat(e: Emitter, parts: seq[Ex]): Ex =
  ## `a + b + c` over strs; `""` for none.
  if parts.len == 0: return ex("\"\"", tStr)
  result = parts[0]
  for p in parts[1 .. ^1]:
    let r = e.asOperand(p, 1, true)
    result = ex(e.asOperand(result, 1, false).code & " + " & r.code, tStr, fBin, 1)

proc runeText(e: Emitter, x: Ex): Ex =
  ## Go `string(r)`: the UTF-8 text of code point `r`.
  e.libCall("strFromRune", @[x], tStr)

# --- Rust's format strings ------------------------------------------------------
# `format!`, `println!` and the rest take a literal format: `{}` (Display),
# `{:?}` (Debug), positional `{0}`, named `{x}` (a captured local or a
# `name = value` argument), and the spec `[[fill]align][+][#][0][width][.prec]
# [type]`. Each piece becomes a str, the whole a concatenation.

type RsSpec = object
  fill: string
  align: string     ## "", "<", ">", "^"
  plus, alt, zero: bool
  width: int        ## -1: none
  prec: int         ## -1: none
  kind: string      ## "", "?", "x", "X", "b", "o", "e"

proc parseRsSpec(spec: string): RsSpec =
  result = RsSpec(fill: " ", width: -1, prec: -1)
  var i = 0
  if spec.len >= 2 and spec[1] in {'<', '>', '^'}:
    result.fill = $spec[0]
    result.align = $spec[1]
    i = 2
  elif spec.len >= 1 and spec[0] in {'<', '>', '^'}:
    result.align = $spec[0]
    i = 1
  if i < spec.len and spec[i] == '+':
    result.plus = true
    inc i
  if i < spec.len and spec[i] == '#':
    result.alt = true
    inc i
  if i < spec.len and spec[i] == '0':
    result.zero = true
    inc i
  var w = ""
  while i < spec.len and spec[i] in Digits:
    w.add spec[i]
    inc i
  if w.len > 0: result.width = parseInt(w)
  if i < spec.len and spec[i] == '.':
    inc i
    var p = ""
    while i < spec.len and spec[i] in Digits:
      p.add spec[i]
      inc i
    if p.len > 0: result.prec = parseInt(p)
  result.kind = spec[i .. ^1]

proc debugFn(e: Emitter, t: TType): string

proc rsDebug(e: Emitter, x: Ex): Ex =
  ## `{:?}`: strs quoted, floats as `7.0` / `1e16`, lists bracketed; a user
  ## type as `#[derive(Debug)]` writes it, through a helper fn of its own.
  if x.typ.kind == tkNamed or (x.typ.kind == tkSeq and x.typ.elem.kind notin
                               {tkStr, tkFloat, tkInt, tkBool}):
    let f = e.debugFn(x.typ)
    if f.len > 0: return ex("{v: " & e.asPayload(x).code & "} " & f, tStr, fCall)
  case x.typ.kind
  of tkStr: e.libCall("rsDebugStr", @[x], tStr)
  of tkFloat: e.libCall("rsFloatDebug", @[x], tStr)
  of tkInt, tkBool: e.toStr(x)
  of tkSeq:
    case x.typ.elem.kind
    of tkStr: e.libCall("rsDebugStrs", @[x], tStr)
    of tkFloat: e.libCall("rsDebugFloats", @[x], tStr)
    of tkInt, tkBool: e.libCall("rsDebugInts", @[x], tStr)
    else: e.hole("{:?} of " & $x.typ, tStr)
  of tkOpt:
    # `Some(<Debug of the value>)`, or `None`
    let o = e.named(x)
    let d = e.temp("debug")
    let (inner, v) = e.nested(proc (): Ex =
      e.asPayload(e.concat(@[ex("\"Some(\"", tStr),
                             e.rsDebug(ex(o.code & ".value", x.typ.elem, fChain)),
                             ex("\")\"", tStr)])))
    e.pre.add "var " & d & " = \"None\""
    e.preBlock("if " & o.code & ".ok:", inner & @[d & " = " & v.code])
    ex(d, tStr)
  else: e.hole("{:?} of " & $x.typ, tStr)

proc debugField(e: Emitter, f: FieldInfo, read: string): Ex =
  ## One field's `{:?}`: a char is single-quoted.
  let x = ex(read, f.typ, fChain)
  if f.isChar and f.typ.kind == tkStr: e.libCall("rsDebugCharText", @[x], tStr)
  else: e.rsDebug(x)

proc debugParts(e: Emitter, label: string, fields: seq[FieldInfo], isTup: bool,
                self: string): Ex =
  ## `Circle(1.0)`, `Rect { w: 1.0, h: 2.0 }` or `Unit`: what Rust's derived
  ## Debug writes for one variant or struct.
  if fields.len == 0: return ex(tuckString(label), tStr)
  var parts: seq[Ex]
  var text = label & (if isTup: "(" else: " { ")
  for i, f in fields:
    if i > 0: text.add ", "
    if not isTup: text.add f.src & ": "
    parts.add ex(tuckString(text), tStr)
    text = ""
    parts.add e.debugField(f, self & "." & f.name)
  parts.add ex(tuckString(if isTup: ")" else: " }"), tStr)
  e.concat(parts)

proc debugFn(e: Emitter, t: TType): string =
  ## The name of the helper fn writing `t`'s `{:?}` (declared once per type,
  ## before its body, so a recursive type calls itself); "" for a type
  ## without one.
  let key = $t
  if key in e.debugFns: return e.debugFns[key]
  let ti = e.m.userType(t)
  if t.kind == tkNamed and (ti.isNil or ti.kind notin {tySum, tyObject}): return ""
  if t.kind == tkSeq and not t.elem.isKnown: return ""
  let base = if t.kind == tkSeq: "debugSeq" & typeName(($t.elem).replace("[", "").replace("]", "").replace(", ", "").replace("?", "Opt"))
             else: "debug" & ti.name
  let name = e.m.taken.fresh(base)
  e.debugFns[key] = name
  # the body, emitted apart from the fn being written
  let (savedLocals, savedCur, savedScopes) = (e.locals, e.cur, e.scopes)
  e.locals = NameSet()
  discard e.locals.fresh("v")
  e.cur = nil
  e.scopes = @[initTable[string, Local]()]
  var body: seq[string]
  if t.kind == tkSeq:
    let (pre, d) = e.nested(proc (): Ex = e.asPayload(e.rsDebug(ex("x", t.elem))))
    body = @["var parts: Seq[str] = []", "for x in v:"]
    for l in pre: body.add "  " & l
    body.add "  parts = parts.push {value: " & d.code & "}"
    body.add "return \"[\" + ({parts: parts, sep: \", \"} joinStr) + \"]\""
    e.useImport "str"
    e.useImport "seq"
  elif ti.kind == tySum:
    body.add "match v:"
    for i in 0 ..< ti.variants.len:
      let vi = ti.variants[i]
      let (pre, d) = e.nested(proc (): Ex = e.debugParts(vi.src, vi.fields, vi.isTuple, "v"))
      body.add "  " & vi.name & ":"
      for l in pre: body.add "    " & l
      body.add "    return " & d.code
  else:
    var isTup = ti.fields.len > 0
    for f in ti.fields:
      if not f.src.allCharsInSet(Digits): isTup = false
    let (pre, d) = e.nested(proc (): Ex = e.debugParts(ti.src, ti.fields, isTup, "v"))
    body = pre & @["return " & d.code]
  (e.locals, e.cur, e.scopes) = (savedLocals, savedCur, savedScopes)
  var lines = @["fn " & name & "({v: " & $concrete(t) & "}) -> str:"]
  for l in body: lines.add "  " & l
  e.helper(name, lines.join("\n"))
  name

proc rsDebugChar(c: string): string =
  ## `{:?}` of a char literal: single-quoted, `'` and `\` escaped, `"` not
  case c
  of "'": "'\\''"
  of "\\": "'\\\\'"
  of "\n": "'\\n'"
  of "\t": "'\\t'"
  of "\r": "'\\r'"
  of "\0": "'\\0'"
  else: "'" & c & "'"

proc rsFormatValue(e: Emitter, x: Ex, sp: RsSpec, charLit = none(string)): Ex =
  ## `charLit`: the argument is this char literal (a char is a `str` once
  ## mapped, so only a literal can still be told apart)
  var s: Ex
  case sp.kind
  of "?":
    # a str's and a char's Debug write their quoted text and ignore width and
    # precision; a list's pass both down to each element
    if charLit.isSome: return ex(tuckString(rsDebugChar(charLit.get)), tStr)
    if x.typ.kind == tkStr: return e.rsDebug(x)
    if x.typ.kind == tkSeq and (sp.width >= 0 or sp.prec >= 0):
      return e.hole("{:" & $sp.width & "?} of a list (Rust pads each element)", tStr)
    s = if x.typ.kind == tkFloat and sp.prec >= 0:
          e.libCall("rsFloatFixed", @[x, ex($sp.prec, tInt)], tStr)
        else: e.rsDebug(x)
  of "x", "X", "b", "o":
    let base = case sp.kind
      of "x", "X": "16"
      of "b": "2"
      else: "8"
    s = e.libCall("intRadix", @[e.coerce(x, tInt), ex(base, tInt),
                               ex(if sp.kind == "X": "true" else: "false", tBool)], tStr)
    if sp.alt:
      let prefix = case sp.kind
        of "x", "X": "0x"
        of "b": "0b"
        else: "0o"
      s = e.concat(@[ex(tuckString(prefix), tStr), s])
    e.note "{:" & sp.kind & "} formats a non-negative value (a negative one prints its magnitude)"
  of "":
    if x.typ.kind == tkFloat and sp.prec >= 0:
      s = e.libCall("rsFloatFixed", @[x, ex($sp.prec, tInt)], tStr)
    elif x.typ.kind == tkStr and sp.prec >= 0:
      # a str's precision is its most chars
      s = e.libCall("rsTruncate", @[x, ex($sp.prec, tInt)], tStr)
    else:
      s = e.toStr(x)
  else:
    return e.hole("format {:" & sp.kind & "}", tStr)
  if sp.plus and x.typ.kind in {tkInt, tkFloat}:
    let v = e.hoist(s)
    s = ex("if " & v.code & ".len > 0 and ({t: " & v.code & ", index: 0} charAt) == \"-\": " &
           v.code & " else: \"+\" + " & v.code, tStr, fIf)
    s = e.hoist(s)
  if sp.width >= 0:
    if sp.zero and x.typ.kind in {tkInt, tkFloat}:
      s = e.libCall("rsZeroPad", @[s, ex($sp.width, tInt)], tStr)
    else:
      let align = if sp.align.len > 0: sp.align
                  elif x.typ.kind in {tkInt, tkFloat}: ">"
                  else: "<"
      s = e.libCall("rsPad", @[s, ex($sp.width, tInt), ex(tuckString(sp.fill), tStr),
                               ex(tuckString(align), tStr)], tStr)
  s

proc rsFormat(e: Emitter, args: seq[XLangNode]): Ex =
  ## The text `format!(args)` builds.
  if args.len == 0: return ex("\"\"", tStr)
  if args[0].argOf.kind != xnkStringLit:
    return e.hole("format string that is not a literal", tStr)
  let f = args[0].argOf.literalValue
  var positional: seq[XLangNode]
  var named: Table[string, XLangNode]
  for a in args[1 .. ^1]:
    let v = a.argOf
    if v.kind == xnkAsgn and v.asgnLeft.kind == xnkIdentifier:
      named[v.asgnLeft.identName] = v.asgnRight
    else:
      positional.add v
  var parts: seq[Ex]
  var lit = ""
  var next = 0
  var i = 0
  while i < f.len:
    let c = f[i]
    if c == '{' and i + 1 < f.len and f[i + 1] == '{':
      lit.add '{'
      i += 2
    elif c == '}' and i + 1 < f.len and f[i + 1] == '}':
      lit.add '}'
      i += 2
    elif c == '{':
      let close = f.find('}', i)
      if close < 0: return e.hole("format string " & f, tStr)
      let inner = f[i + 1 ..< close]
      let colon = inner.find(':')
      let argPart = if colon >= 0: inner[0 ..< colon] else: inner
      let spec = parseRsSpec(if colon >= 0: inner[colon + 1 .. ^1] else: "")
      var node: XLangNode = nil
      if argPart.len == 0:
        if next < positional.len: node = positional[next]
        inc next
      elif argPart[0] in Digits:
        let k = parseInt(argPart)
        if k < positional.len: node = positional[k]
      elif argPart in named:
        node = named[argPart]
      else:
        node = XLangNode(kind: xnkIdentifier, identName: argPart)
      if lit.len > 0:
        parts.add ex(tuckString(lit), tStr)
        lit = ""
      if node.isNil:
        parts.add e.hole("format argument {" & inner & "}", tStr)
      else:
        let ch = if node.kind == xnkCharLit: some(node.literalValue) else: none(string)
        parts.add e.rsFormatValue(e.expr(node), spec, ch)
      i = close + 1
    else:
      lit.add c
      inc i
  if lit.len > 0: parts.add ex(tuckString(lit), tStr)
  e.concat(parts)

proc rsPanic(e: Emitter, text: Ex) =
  ## A Rust panic: the message on stderr, exit status 101.
  e.useImport "console"
  e.useImport "sys"
  e.markIo()
  let t = e.asPayload(text)
  e.flush()
  e.line "{text: " & t.code & "} printError"
  e.line "{code: 101} exit"

proc rsMacro(e: Emitter, name: string, args: seq[XLangNode], expected: TType): Option[Ex] =
  ## `println!` and the other macros the Rust parser passes on as calls.
  case name
  of "println!", "print!", "eprintln!", "eprint!":
    e.useImport "console"
    e.markIo()
    let text = e.asPayload(e.rsFormat(args))
    let fn = case name
      of "println!": "printLine"
      of "print!": "print"
      else: "printError"
    if name == "eprint!": e.note "eprint! writes a newline after its text"
    return some(ex("{text: " & text.code & "} " & fn, tVoid, fCall))
  of "format!":
    return some(e.rsFormat(args))
  of "panic!", "unreachable!", "todo!", "unimplemented!":
    let msg = if args.len > 0: e.rsFormat(args)
              else: ex(tuckString(name[0 .. ^2]), tStr)
    e.rsPanic(msg)
    return some(ex("", tVoid))
  of "assert!", "assert_eq!", "assert_ne!", "debug_assert!", "debug_assert_eq!",
     "debug_assert_ne!":
    let two = name.endsWith("_eq!") or name.endsWith("_ne!")
    let need = if two: 2 else: 1
    if args.len < need: return none(Ex)
    var cond: Ex
    if two:
      let a = e.expr(args[0].argOf)
      let b = e.coerce(e.expr(args[1].argOf, a.typ), a.typ)
      let op = if name.endsWith("_eq!"): " == " else: " != "
      cond = ex(e.asOperand(a, 0, false).code & op & e.asOperand(b, 0, true).code, tBool, fBin, 0)
    else:
      cond = e.expr(args[0].argOf, tBool)
    let c = e.asCondition(cond)
    e.flush()
    e.line "if not (" & c.code & "):"
    e.ind += 2
    let msg = if args.len > need: e.rsFormat(args[need .. ^1])
              else: ex(tuckString("assertion failed"), tStr)
    e.rsPanic(msg)
    e.ind -= 2
    return some(ex("", tVoid))
  else:
    discard
  none(Ex)

proc goFormat(e: Emitter, args: seq[XLangNode]): Ex =
  ## `fmt.Sprintf(format, args...)` with a literal format, as concatenation.
  ## Widths and precisions are dropped (reported); `%v`, `%d`, `%s`, `%t`,
  ## `%g` and `%f` print as `toStr` does.
  if args.len == 0 or args[0].argOf.kind != xnkStringLit:
    e.note "a format that is not a literal printed as its arguments, space-separated"
    return e.joinedText(args)
  let f = args[0].argOf.literalValue
  var parts: seq[Ex]
  var lit = ""
  var next = 1
  var i = 0
  proc flushLit() =
    if lit.len > 0:
      parts.add ex(tuckString(lit), tStr)
      lit = ""
  while i < f.len:
    if f[i] != '%' or i + 1 >= f.len:
      lit.add f[i]
      inc i
      continue
    inc i
    var flags = ""
    while i < f.len and f[i] in {'0'..'9', '.', '-', '+', '#', ' '}:
      flags.add f[i]
      inc i
    if i >= f.len: break
    let verb = f[i]
    inc i
    if verb == '%':
      lit.add '%'
      continue
    flushLit()
    if next >= args.len:
      parts.add ex(tuckString("%!" & $verb & "(MISSING)"), tStr)
      continue
    let x = e.expr(args[next].argOf)
    inc next
    if flags.len > 0:
      e.note "format width/precision `%" & flags & $verb & "` dropped"
    case verb
    of 'c': parts.add e.runeText(x)
    of 'q': parts.add e.concat(@[ex("\"\\\"\"", tStr), e.toStr(x), ex("\"\\\"\"", tStr)])
    of 'x', 'X':
      if x.typ.kind == tkInt: parts.add e.libCall("fmtHex", @[x], tStr)
      else:
        e.note "`%x` of a non-integer printed as text"
        parts.add e.toStr(x)
    of 'f', 'e', 'g':
      if verb != 'g': e.note "`%" & $verb & "` printed as Tuck prints a float"
      parts.add e.toStr(e.coerce(x, tFloat))
    else: parts.add e.toStr(x)
  flushLit()
  if next < args.len: e.note "extra arguments to a format dropped"
  e.concat(parts)

proc goSprint(e: Emitter, args: seq[XLangNode]): Ex =
  ## `fmt.Sprint(a, b, ...)`: a space between two operands only when
  ## neither is a string.
  var ps: seq[Ex]
  var prevStr = true
  for i, a in args:
    let x = e.expr(a.argOf)
    let isStr = x.typ.kind == tkStr and x.typ.name != "error"
    if i > 0 and not isStr and not prevStr: ps.add ex("\" \"", tStr)
    ps.add e.toStr(x)
    prevStr = isStr
  e.concat(ps)

proc goFnValue(e: Emitter, pkg, name: string): Option[Ex] =
  ## A Go library fn named as a value (`strings.ToUpper` passed along): its
  ## gocompat fn, where that takes no generic parameter.
  let fname = pkg & "_" & name
  if fname notin LibFns: return
  let f = LibFns[fname]
  if f.isType or f.module != "gocompat" or f.generics.len > 0: return
  e.useLib fname
  var ps: seq[TType]
  for p in f.params: ps.add libType(p.typ)
  let ret = if f.ret.len == 0: tVoid else: libType(f.ret)
  some(ex(":" & fname, e.m.fnSig(ps, ret)))

proc goQualifiedCall(e: Emitter, pkg, name: string, args: seq[XLangNode],
                     expected: TType): Option[Ex] =
  ## What of Go's library a gocompat fn cannot be: `fmt`'s formats, read off
  ## the literal here, and the sorts, which change their argument in place.
  case pkg
  of "fmt":
    case name
    of "Sprintf", "Errorf": return some(e.goFormat(args))
    of "Printf":
      e.useImport "console"
      e.markIo()
      let text = e.asPayload(e.goFormat(args))
      return some(ex("{text: " & text.code & "} print", tVoid, fCall))
    of "Sprintln": return some(e.concat(@[e.joinedText(args), ex("\"\\n\"", tStr)]))
    of "Sprint": return some(e.goSprint(args))
    of "Print":
      e.useImport "console"
      e.markIo()
      let text = e.asPayload(e.goSprint(args))
      return some(ex("{text: " & text.code & "} print", tVoid, fCall))
    else: discard
  of "sort":
    if name in ["Slice", "SliceStable"] and args.len == 2 and e.goSortSlice(args):
      return some(ex("", tVoid))
  else: discard
  none(Ex)

proc goBuiltin(e: Emitter, name: string, args: seq[XLangNode], expected: TType,
               isStmt: bool): Option[Ex] =
  ## Go's conversions and `make`, where they differ from other sources'.
  case name
  of "string":
    if args.len == 1:
      let x = e.expr(args[0].argOf)
      if x.typ.kind == tkInt: return some(e.runeText(x))
      if x.typ.kind == tkStr: return some(x)
      if x.typ.kind == tkSeq and x.typ.elem.kind == tkInt:
        # `string(bs)` decodes bytes; `string(rs)` encodes code points
        let helper = if x.typ.elem.name == "byte": "strFromBytes" else: "strFromRunes"
        return some(e.libCall(helper, @[x], tStr))
  of "copy":
    # `copy(dst, src)`: dst is assigned its updated copy; the value is the
    # count copied
    if args.len == 2:
      let dst = e.assignTarget(args[0].argOf)
      if dst.typ.kind == tkSeq:
        var src = e.expr(args[1].argOf, dst.typ)
        if src.typ.kind == tkStr: src = e.libCall("strBytes", @[src], seqOf(tByte))
        let srcB = if src.form in {fAtom, fChain}: src else: e.hoist(src)
        var count = ex("", tVoid)
        if not isStmt:
          count = e.hoist(e.libCall("intMin", @[
            ex(e.asReceiver(dst).code & ".len", tInt, fChain),
            ex(e.asReceiver(srcB).code & ".len", tInt, fChain)], tInt))
        let c = e.libCall("seqCopy", @[dst, srcB], dst.typ)
        e.flush()
        e.line dst.code & " = " & c.code
        return some(count)
  of "append":
    # `append(xs, a, b)`, `append(xs, ys...)`, `append(bs, s...)`
    if args.len >= 2:
      e.useImport "seq"
      var xs = e.expr(args[0].argOf)
      let elemT = if xs.typ.kind == tkSeq: xs.typ.elem else: nil
      if args.len == 2 and args[1].argOf.isSpread:
        var ys = e.expr(args[1].argOf.unaryOperand, xs.typ)
        if ys.typ.kind == tkStr: ys = e.libCall("strBytes", @[ys], seqOf(tByte))
        return some(e.libCall("seqConcat", @[xs, ys], xs.typ))
      for a in args[1 .. ^1]:
        let v = e.pushValue(e.coerce(e.expr(a.argOf, elemT), elemT))
        let r = if xs.form in {fAtom, fChain}: xs else: e.hoist(xs)
        xs = ex(e.asReceiver(r).code & ".push {value: " & v.code & "}", r.typ, fCall)
      return some(xs)
  of "int", "int8", "int16", "int32", "int64", "uint", "uint8", "uint16", "uint32",
     "uint64", "uintptr", "rune", "byte":
    # a conversion wraps to the type's width, as Go's does
    if args.len == 1:
      let resT = goIntType(name)
      let k = e.foldInt(args[0].argOf)
      if k.isSome:
        let w = wrapInt(k.get, name).get
        return some(if w < 0: ex("-" & $(-w), resT) else: ex($w, resT))
      var x = e.expr(args[0].argOf, tInt)
      if x.typ.kind == tkFloat:
        let r = if x.form in {fAtom, fChain}: x else: e.hoist(x)
        x = ex(r.code & " ~int", tInt, fUnary)
      if x.typ.kind != tkInt: return none(Ex)
      let (bits, signed) = intWidth(resT)
      let (fromBits, fromSigned) = intWidth(x.typ)
      if bits == 64 or (fromBits < bits and (signed or not fromSigned)) or
         (fromBits == bits and signed == fromSigned):
        # every value of the source type fits
        result = some(x)
        result.get.typ = resT
        return
      return some(e.wrapTo(x, resT))
  of "delete":
    if args.len == 2:
      let m = e.assignTarget(args[0].argOf)
      if m.typ.kind == tkMap:
        let k = e.coerce(e.expr(args[1].argOf, m.typ.key), m.typ.key)
        let c = e.libCall("mapDelete", @[m, k], m.typ)
        e.flush()
        e.line m.code & " = " & c.code
        return some(ex("", tVoid))
  of "make":
    if args.len >= 1 and args[0].argOf.kind == xnkMapType:
      return some(e.defaultValue(e.m.mapType(args[0].argOf)))
    if args.len >= 1 and args[0].argOf.kind == xnkArrayType:
      let t = e.m.mapType(args[0].argOf)
      let n = if args.len >= 2: args[1].argOf else: nil
      if n.isNil or (n.kind == xnkIntLit and intLiteral(n.literalValue) == "0"):
        return some(Ex(code: "[]", typ: t, form: fEmptyList))
      let zero = e.defaultValue(t.elem)
      return some(e.libCall("seqFilled", @[zero, e.expr(n, tInt)], t))
  else: discard
  none(Ex)

# --- C# -----------------------------------------------------------------------
# C#'s base library is cscompat.tuck: string, StringBuilder (a str, its text
# so far), List<T> and Dictionary<K, V>, the methods that change their
# receiver marked `#: mutates`.

# --- Java's std (also what Kotlin and Scala reach through the JVM) -------------
# String and StringBuilder (a str), List (a Seq), Set (a Seq marked "set" or
# "sortedset": `add` skips a value already there, a TreeSet keeps its order),
# Map (a Map, in insertion order where a HashMap's is its hashes'). A method
# that changes its receiver assigns it its new value, as C#'s do.

proc mapRead(e: Emitter, m: Ex, key: XLangNode, fn: string, ret: TType): Ex

const JvMutators = ["set", "pop", "poll", "pollFirst", "pollLast", "removeFirst",
                    "removeLast"]   # jvMethod's own; javacompat marks the rest

proc isSetType(t: TType): bool = t.kind == tkSeq and t.name in ["set", "sortedset"]

proc hxListEnd(e: Emitter, base: XLangNode, recv: Ex, name: string): Ex =
  ## A haxe.ds.List's `first`, `last` or `pop` (which also takes the first
  ## out): the element, the zero of its type when the list is empty (Haxe's
  ## is null, GAPS.md 3).
  let el = recv.typ.elem
  let r = e.hoist(recv)
  let v = e.temp("item")
  let at = if name == "last": r.code & ".len - 1" else: "0"
  e.pre.add "var " & v & ": " & $concrete(el) & " = " & e.asPayload(e.defaultValue(el)).code
  e.preBlock("if " & r.code & ".len > 0:", @[v & " = " & r.code & "[" & at & "]"])
  if name == "pop":
    let rest = e.libCall("seqSlice", @[r, ex("1", tInt), ex(r.code & ".len", tInt, fChain)], recv.typ)
    e.flush()
    e.line "if " & r.code & ".len > 0:"
    e.ind += 2
    discard e.storeBack(base, rest, true)
    e.ind -= 2
  ex(v, el)

proc jvMethod(e: Emitter, base: XLangNode, recv: Ex, name: string,
              args: seq[XLangNode], isStmt: bool): Option[Ex] =
  ## What of a Java receiver's methods is language rather than library (the
  ## library is javacompat's): an enum's, `getClass`, `equals` as `==`, an
  ## element read or store (`xs.get(i)` is the place `xs[i]`), a conversion
  ## that is the value itself, and what javacompat's fns do not take.
  proc arg(i: int, t: TType = nil): Ex =
    let x = e.expr(args[i].argOf, t)
    if t.isNil: x else: e.coerce(x, t)
  proc same(a, b: Ex): Ex =
    ex(e.asOperand(a, 0, false).code & " == " & e.asOperand(b, 0, true).code, tBool, fBin, 0)
  if name == "getClass" and args.len == 0:
    # the class as its name: exact while no subclass is involved (`getClass()
    # != o.getClass()` in an `equals` whose `o` is already the class)
    let ti = e.m.userType(recv.typ)
    if ti != nil: return some(ex("\"" & ti.src & "\"", tStr))
  let eti = e.m.userType(recv.typ)
  if eti != nil and eti.kind == tyEnum:
    case name
    of "equals":
      if args.len == 1: return some(same(recv, arg(0, recv.typ)))
    of "ordinal", "hashCode":
      if args.len == 0: return some(e.enumCall(eti, "ordinal", recv))
    of "name", "toString":
      if args.len == 0: return some(e.enumCall(eti, "name", recv))
    of "compareTo":
      if args.len == 1:
        let a = e.enumCall(eti, "ordinal", recv)
        let b = e.enumCall(eti, "ordinal", arg(0, recv.typ))
        return some(ex(e.asOperand(a, 1, false).code & " - " & e.asOperand(b, 1, true).code,
                       tInt, fBin, 1))
    else: discard
  case recv.typ.kind
  of tkStr:
    case name
    of "append":
      # what StringBuilder_append's variants do not take: an object's text
      if args.len == 1:
        return some(e.storeBack(base, e.concat(@[recv, e.toStr(arg(0))]), isStmt))
    of "toString", "intern", "toCharSequence":
      if args.len == 0: return some(recv)
    of "length":
      if args.len == 0: return some(ex(e.asReceiver(recv).code & ".len", tInt, fChain))
    of "isEmpty":
      if args.len == 0: return some(same(recv, ex("\"\"", tStr)))
    of "equals", "contentEquals":
      if args.len == 1: return some(same(recv, e.toStr(arg(0))))
    of "toUpperCase", "toLowerCase":
      # `toUpperCase(Locale.ROOT)`: the locale is dropped (ASCII case mapping)
      if args.len == 1:
        return some(e.libCall(if name == "toUpperCase": "strToUpper" else: "strToLower",
                              @[recv], tStr))
    of "matches", "replaceAll", "replaceFirst":
      e.note "`" & name & "` takes a regular expression: Tuck has none, left pending"
    else: discard
  of tkSeq:
    let el = recv.typ.elem
    case name
    of "get", "elementAt":
      if args.len == 1:
        let i = e.asPayload(arg(0, tInt))
        return some(ex(e.asReceiver(recv).code & "[" & i.code & "]", el, fChain))
    of "set":
      if args.len == 2 and isStmt:
        let b = e.jvPlace(base)
        let i = e.asPayload(arg(0, tInt))
        let v = e.asPayload(arg(1, el))
        if b.kind == xnkIndexExpr:
          # a list held in a collection: changed in a copy, stored back
          let acc = e.temp("items")
          e.flush()
          e.line "var " & acc & " = " & e.asPayload(recv).code
          e.line acc & "[" & i.code & "] = " & v.code
          return some(e.storeBack(base, ex(acc, recv.typ), isStmt))
        let place = e.assignTarget(b)
        e.flush()
        e.line place.code & "[" & i.code & "] = " & v.code
        return some(ex("", tVoid))
    of "pop", "poll", "pollFirst", "pollLast", "removeFirst", "removeLast", "remove":
      # what takes an element out and is it: a Stack's end, a Deque's start
      # (`remove()` is a Queue's head). A compat fn returns its receiver's
      # new value only, so the element is read here, then the rest stored
      if args.len == 0 and not recv.typ.isSetType:
        let last = name in ["pollLast", "removeLast"] or
                   (name == "pop" and recv.typ.name == "stack")
        let r = e.hoist(recv)
        let at = if last: r.code & ".len - 1" else: "0"
        let v = e.hoist(ex(r.code & "[" & at & "]", el, fChain))
        let rest = if last: e.libCall("seqSlice", @[r, ex("0", tInt), ex(at, tInt, fBin, 1)], recv.typ)
                   else: e.libCall("seqSlice", @[r, ex("1", tInt), ex(r.code & ".len", tInt, fChain)],
                                   recv.typ)
        discard e.storeBack(base, rest, true)
        if name in ["poll", "pollFirst", "pollLast"]:
          e.note "`" & name & "` of an empty queue ends the program here: Java's gives null"
        return some(v)
    of "sort":
      # `sort(null)`: the natural order
      if args.len == 1 and args[0].argOf.kind == xnkNoneLit:
        return e.compatCall(@["List_sort"], @[recv], base, isStmt)
    of "size", "length", "count":
      if args.len == 0: return some(ex(e.asReceiver(recv).code & ".len", tInt, fChain))
    of "isEmpty":
      if args.len == 0:
        return some(ex(e.asReceiver(recv).code & ".len == 0", tBool, fBin, 0))
    of "toArray", "toList", "stream", "boxed", "asList":
      if args.len == 0: return some(recv)
    of "equals":
      if args.len == 1: return some(same(recv, arg(0, recv.typ)))
    else: discard
  of tkMap:
    if name == "get" and args.len == 1:
      return some(e.mapRead(recv, args[0].argOf, "mapGet", recv.typ.elem))
    if name == "size" and args.len == 0:
      return some(ex(e.asReceiver(recv).code & ".keys.len", tInt, fChain))
    if name == "isEmpty" and args.len == 0:
      return some(ex(e.asReceiver(recv).code & ".keys.len == 0", tBool, fBin, 0))
  else: discard
  none(Ex)

proc jvNotes(e: Emitter, name: string, args: seq[XLangNode]) =
  ## What a Java call is read as that its library call does not say:
  ## `split` takes a regular expression, javacompat a literal separator.
  if name == "split" and args.len == 1:
    let a = args[0].argOf
    if a.kind == xnkStringLit:
      for c in a.literalValue:
        if c in {'\\', '[', '(', '.', '*', '+', '?', '|', '^', '$', '{'}:
          e.note "`split` with a regular expression read as a literal separator"
          break

proc jvSeqText(e: Emitter, x: Ex): Ex =
  ## A collection's text as Java writes it: `[a, b]`, `{k=v}`.
  if x.typ.kind == tkSeq:
    var parts = x
    if x.typ.elem.kind != tkStr:
      let r = e.hoist(x)
      let it = e.temp("item")
      let acc = e.temp("texts")
      e.flush()
      e.line "var " & acc & ": Seq[str] = []"
      e.line "for " & it & " in " & r.code & ":"
      e.ind += 2
      let t = e.toStr(ex(it, x.typ.elem))
      e.flush()
      e.line acc & " = " & acc & ".push {value: " & e.asPayload(t).code & "}"
      e.ind -= 2
      parts = ex(acc, seqOf(tStr))
    return e.libCall("jvSeqStr", @[parts], tStr)
  e.hole("a Map's text", tStr)

proc jvQualifiedCall(e: Emitter, owner, name: string, args: seq[XLangNode],
                     expected: TType): Option[Ex] =
  ## `Math.floor`, `String.valueOf`, `Integer.parseInt`, `Collections.emptySet`,
  ## `Arrays.toString`, `System.arraycopy`, ...
  proc arg(i: int, t: TType = nil): Ex =
    let x = e.expr(args[i].argOf, t)
    if t.isNil: x else: e.coerce(x, t)
  let o = (let p = owner.rfind('.'); if p >= 0: owner[p + 1 .. ^1] else: owner)
  case o
  of "Math", "StrictMath":
    # what javacompat's Math_ fns do not declare: the shared numeric set
    return e.mathCall(name, args, expected)
  of "String":
    case name
    of "valueOf", "copyValueOf":
      if args.len == 1:
        let x = arg(0)
        if x.typ.kind == tkSeq and x.typ.elem.kind == tkStr:   # a char[]
          e.useImport "str"
          return some(ex("{parts: " & e.asPayload(x).code & ", sep: \"\"} joinStr", tStr, fCall))
        return some(e.toStr(x))
    of "join":
      if args.len >= 2:
        e.useImport "str"
        let sep = e.asPayload(e.toStr(arg(0, tStr)))
        var parts: Ex
        if args.len == 2:
          parts = arg(1)
          if parts.typ.kind != tkSeq:
            parts = ex("[" & e.asPayload(e.toStr(parts)).code & "]", seqOf(tStr), fAtom)
        else:
          var xs: seq[string]
          for i in 1 ..< args.len: xs.add e.asPayload(e.toStr(arg(i))).code
          parts = ex("[" & xs.join(", ") & "]", seqOf(tStr), fAtom)
        if parts.typ.elem.kind != tkStr: parts = e.libCall("seqStrs", @[parts], seqOf(tStr))
        return some(ex("{parts: " & e.asPayload(parts).code & ", sep: " & sep.code & "} joinStr",
                       tStr, fCall))
    else: discard
  of "Integer", "Long", "Short", "Byte":
    case name
    of "toString", "valueOf":
      if args.len == 1:
        let x = arg(0)
        if name == "valueOf" and x.typ.kind == tkStr:
          return e.compatCall(@["Integer_parseInt"], @[x])
        return some(if name == "toString": e.toStr(x) else: x)
    of "max", "min", "abs":
      return e.mathCall(name, args, expected)
    else: discard
  of "Double", "Float":
    case name
    of "toString", "valueOf":
      if args.len == 1:
        let x = arg(0, tFloat)
        return some(if name == "toString": e.toStr(x) else: x)
    of "max", "min", "abs":
      return e.mathCall(name, args, expected)
    else: discard
  of "Objects":
    case name
    of "equals":
      if args.len == 2:
        let a = arg(0)
        let b = e.coerce(arg(1, a.typ), a.typ)
        return some(ex(e.asOperand(a, 0, false).code & " == " & e.asOperand(b, 0, true).code,
                       tBool, fBin, 0))
    of "requireNonNull", "requireNonNullElse":
      if args.len >= 1: return some(arg(0, expected))
    else: discard
  of "Collections":
    case name
    of "emptySet", "emptyList", "emptyMap", "emptySortedSet":
      if args.len == 0 and expected != nil and expected.isKnown:
        return some(e.defaultValue(expected))
    of "unmodifiableList", "unmodifiableSet", "unmodifiableMap", "unmodifiableCollection",
       "unmodifiableSortedSet", "synchronizedList", "synchronizedMap":
      if args.len == 1: return some(arg(0, expected))
    of "singletonList", "singleton":
      if args.len == 1:
        let x = arg(0)
        return some(ex("[" & e.asPayload(x).code & "]", seqOf(x.typ), fAtom))
    else: discard
  of "Arrays":
    case name
    of "toString":
      if args.len == 1: return some(e.jvSeqText(arg(0)))
    of "asList":
      if args.len == 1:
        let x = arg(0)
        if x.typ.kind == tkSeq: return some(x)
      var xs: seq[string]
      var el = tUnknown
      for i in 0 ..< args.len:
        let x = arg(i, el)
        if not el.isKnown: el = x.typ
        xs.add e.asPayload(x).code
      return some(ex("[" & xs.join(", ") & "]", seqOf(el), fAtom))
    of "copyOf":
      if args.len == 2:
        let a = e.hoist(arg(0))
        let n = arg(1, tInt)
        return some(e.libCall("seqSlice", @[a, ex("0", tInt), n], a.typ))
    of "copyOfRange":
      if args.len == 3:
        return some(e.libCall("seqSlice", @[arg(0), arg(1, tInt), arg(2, tInt)], arg(0).typ))
    of "equals":
      if args.len == 2:
        let a = arg(0)
        return some(ex(e.asOperand(a, 0, false).code & " == " &
                       e.asOperand(arg(1, a.typ), 0, true).code, tBool, fBin, 0))
    else: discard
  of "Character":
    if name in ["toString", "valueOf"] and args.len == 1: return some(e.toStr(arg(0)))
  of "System":
    if name == "arraycopy" and args.len == 5:
      let dstNode = args[2].argOf
      let dst = e.assignTarget(dstNode)
      let c = e.libCall("seqCopyInto", @[dst, arg(3, tInt), arg(0, dst.typ), arg(1, tInt),
                                          arg(4, tInt)], dst.typ)
      e.flush()
      e.line dst.code & " = " & c.code
      return some(ex("", tVoid))
  else: discard
  none(Ex)

# --- Rust's std ------------------------------------------------------------------
# String and &str (a str), Vec<T> (a Seq), HashMap<K, V> (a Map). An iterator
# chain over a collection (`.iter()`, `.collect()`, `.cloned()`) is the
# collection itself; a method that changes its receiver assigns it its new
# value, as C#'s do (csMethod). `Option<T>` is a Tuck `T?` (rsOptMethod).

const RsMutators = ["remove", "pop"]   # rsMethod's own; rscompat marks the rest

proc rsEntry(n: XLangNode): (XLangNode, XLangNode, XLangNode) =
  ## `m.entry(k).or_insert(v)` (under a `*`): its map, key and default, or nils.
  var l = n
  if l.kind == xnkUnaryExpr and l.unaryOp == opDereference: l = l.unaryOperand
  if l.kind == xnkCallExpr and l.callee.kind == xnkMemberAccessExpr and
     l.callee.memberName == "or_insert" and l.args.len == 1:
    let en = l.callee.memberExpr
    if en.kind == xnkCallExpr and en.callee.kind == xnkMemberAccessExpr and
       en.callee.memberName == "entry" and en.args.len == 1:
      return (en.callee.memberExpr, en.args[0].argOf, l.args[0].argOf)
  (nil, nil, nil)

proc optPanic(e: Emitter, msg: Ex): seq[string] =
  ## The lines of a Rust panic, to go in a hoisted block.
  e.useImport "console"
  e.useImport "sys"
  e.markIo()
  @["{text: " & e.asPayload(msg).code & "} printError", "{code: 101} exit"]

# --- Kotlin ----------------------------------------------------------------------
# Kotlin's library is ktcompat.tuck. What stays here is what a library fn
# cannot do in Tuck: the collection operations that take a lambda (`map`,
# `any`, `filter`, ...; Tuck has no closures), written as comprehensions in
# place; `also`/`apply`, whose block runs in place; an iterator's `next`,
# which consumes its receiver; and a regex that is one character class,
# read off the pattern's text.

proc blockValue(n: XLangNode): XLangNode

const KtMutators = ["next"]   ## an iterator's `next` consumes it (ktMethod)

proc lambdaParts(n: XLangNode): (XLangNode, XLangNode) =
  ## A one-parameter lambda's parameter (an identifier) and its body's value.
  if n.isNil or n.kind != xnkLambdaExpr or n.lambdaParams.len != 1: return (nil, nil)
  let v = blockValue(n.lambdaBody)
  if v.isNil: return (nil, nil)
  (ident(n.lambdaParams[0].paramName), v)

proc ktComp(iter, v, value, test: XLangNode): XLangNode =
  ## `[value for v in iter if test]`
  XLangNode(kind: xnkExternal_Comprehension, extCompExpr: value,
            extCompFors: @[XLangNode(kind: xnkCompFor, vars: @[v], iter: iter)],
            extCompIf: if test.isNil: @[] else: @[test])

proc ktMethod(e: Emitter, base: XLangNode, name: string, args: seq[XLangNode],
              isStmt: bool): Option[Ex] =
  ## Kotlin's own methods; none when `name` on this receiver is not one.
  let n = args.len
  let lam = if n == 1 and args[0].argOf.kind == xnkLambdaExpr: args[0].argOf else: nil
  let (lv, lbody) = lambdaParts(lam)
  case name
  of "map", "filter", "any", "all", "none", "count", "sumOf":
    if lv.isNil: return none(Ex)
    let xs = e.asSeq(e.expr(base))
    if xs.typ.kind != tkSeq: return none(Ex)
    let it = e.hoist(xs)
    e.scopes[^1][" " & it.code] = Local(name: it.code, typ: it.typ)
    let src = ident(" " & it.code)
    case name
    of "map": return some(e.comprehension(ktComp(src, lv, lbody, nil)))
    of "sumOf":
      let c = e.comprehension(ktComp(src, lv, lbody, nil))
      return some(e.libCall(if c.typ.elem.kind == tkFloat: "seqSumF64" else: "seqSumInt",
                            @[c], c.typ.elem))
    of "filter": return some(e.comprehension(ktComp(src, lv, lv, lbody)))
    else:
      # how many pass (fail, for `all`): every element is tested, as the
      # predicate is read as pure
      let test = if name == "all":
                   XLangNode(kind: xnkUnaryExpr, unaryOp: opNot, unaryOperand: lbody)
                 else: lbody
      let c = e.comprehension(ktComp(src, lv, lv, test))
      e.useImport "seq"
      let len = c.code & ".len"
      case name
      of "count": return some(ex(len, tInt, fChain))
      of "any": return some(ex(len & " > 0", tBool, fBin, 0))
      else: return some(ex(len & " == 0", tBool, fBin, 0))   # all, none
  of "forEach":
    if lv.isNil or not isStmt: return none(Ex)
    e.stmt(XLangNode(kind: xnkForeachStmt, foreachVar: lv, foreachIter: base,
                     foreachBody: lam.lambdaBody))
    return some(ex("", tVoid))
  of "also", "apply":
    # `x.also { ... }`: the block runs with `it` (`this`) bound to x, and the
    # value is x (`a[i] = a[j].also { a[j] = a[i] }` swaps)
    if lam.isNil or lam.lambdaParams.len > 1: return none(Ex)
    let x = e.hoist(e.expr(base))
    e.flush()
    e.pushScope()
    if lam.lambdaParams.len == 1:
      e.scopes[^1][lam.lambdaParams[0].paramName] = Local(name: x.code, typ: x.typ)
    e.emitStmts(lam.lambdaBody)
    e.popScope()
    return some(x)
  else: discard
  if name notin ["next", "toRegex", "Regex", "replace"]: return none(Ex)
  let recv = e.expr(base)
  let t = recv.typ
  case name
  of "next":
    if n == 0 and t.kind == tkSeq:
      # the iterator's first element; the iterator is what is left after it
      let v = e.hoist(ex(e.asReceiver(recv).code & "[0]", t.elem, fChain))
      let rest = e.libCall("seqSlice", @[recv, ex("1", tInt),
                                         ex(e.asReceiver(recv).code & ".len", tInt, fChain)], t)
      let place = e.assignTarget(base)
      e.flush()
      e.line place.code & " = " & rest.code
      return some(v)
  of "toRegex", "Regex":
    if n == 0 and t.kind == tkStr:
      # a pattern that is one character class, `"[$chars]"`: those characters
      let b = base
      if b.kind == xnkBinaryExpr and b.binaryOp in {opAdd, opConcat} and
         b.binaryLeft.kind == xnkBinaryExpr and b.binaryLeft.binaryOp in {opAdd, opConcat} and
         b.binaryLeft.binaryLeft.kind == xnkStringLit and
         b.binaryLeft.binaryLeft.literalValue == "[" and
         b.binaryRight.kind == xnkStringLit and b.binaryRight.literalValue == "]":
        var chars = e.expr(b.binaryLeft.binaryRight, tStr)
        chars.typ = TType(kind: tkStr, name: "charclass")
        return some(chars)
  of "replace":
    if n == 2 and t.kind == tkStr:
      let pat = e.expr(args[0].argOf)
      if pat.typ.kind == tkStr and pat.typ.name == "charclass":
        return some(e.libCall("strReplaceAnyOf", @[recv, pat, e.expr(args[1].argOf, tStr)], tStr))
  else: discard
  none(Ex)

proc rsOptMethod(e: Emitter, recv: Ex, name: string, args: seq[XLangNode]): Option[Ex] =
  ## Rust's `Option<T>` methods on a Tuck `T?`.
  let el = recv.typ.elem
  case name
  of "is_some", "is_none":
    if args.len != 0: return none(Ex)
    let o = e.asReceiver(recv)
    return some(if name == "is_some": ex(o.code & ".ok", tBool, fChain)
                else: ex("not " & o.code & ".ok", tBool, fUnary))
  of "unwrap", "expect", "unwrap_or", "unwrap_or_default":
    if args.len != (if name in ["expect", "unwrap_or"]: 1 else: 0): return none(Ex)
    # the value where it is present; otherwise a panic, or the default
    let o = e.named(recv)
    let fallback = if name == "unwrap_or": e.coerce(e.expr(args[0].argOf, el), el)
                   else: e.defaultValue(el)
    let msg = if name == "expect": e.expr(args[0].argOf, tStr)
              else: ex(tuckString("called `Option::unwrap()` on a `None` value"), tStr)
    let u = e.temp("value")
    e.pre.add "var " & u & ": " & $concrete(el) & " = " & e.asPayload(fallback).code
    e.preBlock("if " & o.code & ".ok:", @[u & " = " & o.code & ".value"])
    if name in ["unwrap", "expect"]:
      e.preBlock("else:", e.optPanic(msg))
    return some(ex(u, el))
  else: discard
  none(Ex)

proc scOptMethod(e: Emitter, recv: Ex, name: string, args: seq[XLangNode]): Option[Ex] =
  ## Scala's `Option[T]` methods on a Tuck `T?`: the same operations as
  ## Rust's, and `get` on a `None` throws `NoSuchElementException: None.get`
  ## (an exception: it ends the program, GAPS.md 4).
  case name
  of "isEmpty": e.rsOptMethod(recv, "is_none", args)
  of "isDefined", "nonEmpty": e.rsOptMethod(recv, "is_some", args)
  of "getOrElse": e.rsOptMethod(recv, "unwrap_or", args)
  of "get":
    if args.len != 0: return none(Ex)
    let el = recv.typ.elem
    let o = e.named(recv)
    let u = e.temp("value")
    e.pre.add "var " & u & ": " & $concrete(el) & " = " & e.asPayload(e.defaultValue(el)).code
    e.preBlock("if " & o.code & ".ok:", @[u & " = " & o.code & ".value"])
    e.useImport "console"
    e.useImport "sys"
    e.markIo()
    e.preBlock("else:", @["{text: \"java.util.NoSuchElementException: None.get\"} printError",
                          "{code: 1} exit"])
    some(ex(u, el))
  else: none(Ex)

proc rsResult(e: Emitter, t: TType): TypeInfo =
  ## The `Result` instance `t` names, or nil.
  let ti = e.m.userType(t)
  if ti != nil and ti.generic != nil and ti.generic.src == "Result" and
     ti.findVariant("Ok") >= 0 and ti.findVariant("Err") >= 0: ti
  else: nil

proc payload(ti: TypeInfo, variant: string): Option[FieldInfo] =
  ## The one field of a one-field variant (`Ok(T)`); none for `Ok(())`.
  let v = ti.variants[ti.findVariant(variant)]
  if v.fields.len == 1: some(v.fields[0]) else: none(FieldInfo)

proc preMatch(e: Emitter, subj: string, arms: seq[(string, seq[string])]) =
  ## A hoisted `match` whose arms are labels with their lines.
  e.pre.add "match " & subj & ":"
  for (lbl, body) in arms:
    e.pre.add "  " & lbl & ":"
    for l in (if body.len == 0: @["discard"] else: body): e.pre.add "    " & l

proc rsResultMethod(e: Emitter, recv: Ex, ti: TypeInfo, name: string,
                    args: seq[XLangNode]): Option[Ex] =
  ## Rust's `Result<T, E>` methods on its instance sum: each a `match`.
  let okV = ti.variants[ti.findVariant("Ok")]
  let errV = ti.variants[ti.findVariant("Err")]
  let (want, other) = if name in ["unwrap_err", "expect_err", "err", "is_err"]: (errV, okV)
                      else: (okV, errV)
  let field = payload(ti, want.src)
  case name
  of "is_ok", "is_err":
    if args.len != 0: return none(Ex)
    let o = e.named(recv)
    let b = e.temp("matches")
    e.pre.add "var " & b & " = false"
    e.preMatch(o.code, @[(want.name, @[b & " = true"]), (other.name, @[])])
    return some(ex(b, tBool))
  of "ok", "err":
    # the payload as an Option
    if args.len != 0 or field.isNone: return none(Ex)
    let o = e.named(recv)
    let f = field.get
    let v = e.temp("value")
    e.pre.add "var " & v & ": " & $concrete(optOf(f.typ)) & " = none"
    e.preMatch(o.code, @[(want.name, @[v & " = " & o.code & "." & f.name]), (other.name, @[])])
    return some(ex(v, optOf(f.typ)))
  of "unwrap", "expect", "unwrap_err", "expect_err", "unwrap_or", "unwrap_or_default":
    let need = if name in ["expect", "expect_err", "unwrap_or"]: 1 else: 0
    if args.len != need: return none(Ex)
    let o = e.named(recv)
    let panics = name notin ["unwrap_or", "unwrap_or_default"]
    var lines: seq[string]
    if panics:
      # Rust's message, then the other payload's Debug
      let what = if want.src == "Ok": "an `Err` value" else: "an `Ok` value"
      let head = if name.startsWith("expect"): e.expr(args[0].argOf, tStr)
                 else: ex(tuckString("called `Result::" & name & "()` on " & what), tStr)
      let otherF = payload(ti, other.src)
      let (inner, msg) = e.nested(proc (): Ex =
        if otherF.isNone: head
        else: e.concat(@[head, ex("\": \"", tStr),
                         e.rsDebug(ex(o.code & "." & otherF.get.name, otherF.get.typ, fChain))]))
      lines = inner & e.optPanic(msg)
    if field.isNone:
      e.preMatch(o.code, @[(want.name, @[]), (other.name, lines)])
      return some(ex("", tVoid))
    let f = field.get
    let fallback = if name == "unwrap_or": e.coerce(e.expr(args[0].argOf, f.typ), f.typ)
                   else: e.defaultValue(f.typ)
    let v = e.temp("value")
    e.pre.add "var " & v & ": " & $concrete(f.typ) & " = " & e.asPayload(fallback).code
    e.preMatch(o.code, @[(want.name, @[v & " = " & o.code & "." & f.name]), (other.name, lines)])
    return some(ex(v, f.typ))
  else: discard
  none(Ex)

proc rsMethod(e: Emitter, base: XLangNode, name: string,
              args: seq[XLangNode], expected: TType, isStmt: bool): Option[Ex] =
  if name == "or_insert" and args.len == 1:
    # `m.entry(k).or_insert(v)`: k set to v when absent; its value m[k]
    let (mn, kn, dn) = rsEntry(XLangNode(kind: xnkCallExpr, args: args,
      callee: XLangNode(kind: xnkMemberAccessExpr, memberExpr: base, memberName: name)))
    if mn != nil:
      let saved = e.mark
      let m = e.assignTarget(mn)
      if m.typ.kind == tkMap:
        let k = e.hoist(e.coerce(e.expr(kn, m.typ.key), m.typ.key))
        let v = e.hoist(e.libCall("mapGet", @[m, k, e.coerce(e.expr(dn, m.typ.elem), m.typ.elem)],
                                  m.typ.elem))
        e.mapStore(m, k, v)
        return some(v)
      e.rewind saved
  let recv = e.expr(base)
  let res = e.rsResult(recv.typ)
  if res != nil:
    let r = e.rsResultMethod(recv, res, name, args)
    if r.isSome: return r
  proc arg(i: int, t: TType = nil): Ex =
    let x = e.expr(args[i].argOf, t)
    if t.isNil: x else: e.coerce(x, t)
  proc store(value: Ex): Option[Ex] =
    let place = e.assignTarget(base)
    e.flush()
    e.line place.code & " = " & value.code
    some(ex("", tVoid))
  # iterator adapters and conversions that leave a value as it is
  if args.len == 0 and name in ["iter", "into_iter", "iter_mut", "collect", "cloned",
                                "copied", "to_vec", "to_owned", "clone", "as_str",
                                "as_slice", "into", "to_string", "unwrap", "as_ref",
                                "by_ref", "enumerate"]:
    if name == "to_string" and recv.typ.kind != tkStr: return some(e.toStr(recv))
    if name == "enumerate":
      e.note "`.enumerate()` read as its collection: right in `for (i, x) in ...`, where the index comes first"
    if recv.typ.kind in {tkStr, tkSeq, tkMap, tkOpt} and name != "unwrap" or
       name in ["clone", "to_owned", "into"] or (name == "unwrap" and recv.typ.kind != tkOpt):
      return some(recv)
  case recv.typ.kind
  of tkOpt:
    let r = e.rsOptMethod(recv, name, args)
    if r.isSome: return r
  of tkStr:
    # what is not rscompat's: Tuck's own `.len`, and what Tuck's std holds
    case name
    of "len":
      if args.len == 0: return some(ex(e.asReceiver(recv).code & ".len", tInt, fChain))
    of "is_empty":
      if args.len == 0:
        return some(ex(e.asReceiver(recv).code & ".len == 0", tBool, fBin, 0))
    of "bytes":
      if args.len == 0: return some(e.libCall("strBytes", @[recv], seqOf(tByte)))
    else: discard
  of tkSeq:
    let el = recv.typ.elem
    case name
    of "len", "count":
      if args.len == 0:
        e.useImport "seq"
        return some(ex(e.asReceiver(recv).code & ".len", tInt, fChain))
    of "is_empty":
      if args.len == 0:
        e.useImport "seq"
        return some(ex(e.asReceiver(recv).code & ".len == 0", tBool, fBin, 0))
    of "remove":
      if args.len == 1 and not recv.typ.isSetType:
        # `v.remove(i)` is the element it took out
        let i = if isStmt: arg(0, tInt) else: e.hoist(arg(0, tInt))
        let taken = if isStmt: ex("", tVoid)
                    else: e.hoist(ex(e.asReceiver(recv).code & "[" & i.code & "]", el, fChain))
        let done = store(e.libCall("seqRemoveAt", @[recv, i], recv.typ))
        return if isStmt: done else: some(taken)
    of "pop":
      if args.len == 0:
        let r = e.asReceiver(recv).code
        var last: Ex
        if not isStmt:
          # the last element, or none when the list is empty
          last = e.hoist(ex("if " & r & ".len > 0: " & r & "[" & r & ".len - 1] else: none",
                            optOf(el), fIf))
        let n = ex(r & ".len - 1", tInt, fBin, 1)
        let hi = e.libCall("intMax", @[n, ex("0", tInt)], tInt)
        let done = store(e.libCall("seqSlice", @[recv, ex("0", tInt), hi], recv.typ))
        return if isStmt: done else: some(last)
    else: discard
  of tkMap:
    case name
    of "len":
      if args.len == 0:
        e.useImport "seq"
        return some(ex(e.asReceiver(recv).code & ".keys.len", tInt, fChain))
    of "is_empty":
      if args.len == 0:
        e.useImport "seq"
        return some(ex(e.asReceiver(recv).code & ".keys.len == 0", tBool, fBin, 0))
    of "keys": return some(ex(e.asReceiver(recv).code & ".keys", seqOf(recv.typ.key), fChain))
    of "values": return some(ex(e.asReceiver(recv).code & ".values", seqOf(recv.typ.elem), fChain))
    else: discard
  of tkFloat:
    case name
    of "sqrt", "sin", "cos", "ln", "abs", "floor", "ceil", "round", "trunc", "exp", "tan",
       "asin", "acos", "atan", "sinh", "cosh", "tanh", "cbrt", "log2", "log10":
      if args.len == 0:
        let m = e.mathCall(if name == "ln": "log" else: name,
                           @[XLangNode(kind: xnkArgument, argValue: base)], tFloat)
        if m.isSome: return m
    of "atan2", "hypot":
      # Rust's `y.atan2(x)`, `x.hypot(y)`
      if args.len == 1:
        return e.mathCall(name, @[XLangNode(kind: xnkArgument, argValue: base), args[0]], tFloat)
    of "powi", "powf":
      if args.len == 1:
        return e.mathCall("pow", @[XLangNode(kind: xnkArgument, argValue: base), args[0]], tFloat)
    of "max", "min":
      if args.len == 1:
        return e.mathCall(name, @[XLangNode(kind: xnkArgument, argValue: base), args[0]], tFloat)
    else: discard
  of tkInt:
    case name
    of "abs":
      if args.len == 0:
        return e.mathCall("abs", @[XLangNode(kind: xnkArgument, argValue: base)], tInt)
    of "max", "min":
      if args.len == 1:
        return e.mathCall(name, @[XLangNode(kind: xnkArgument, argValue: base), args[0]], tInt)
    else: discard
  else: discard
  none(Ex)

proc rsQualifiedCall(e: Emitter, owner, name: string, args: seq[XLangNode],
                     expected: TType): Option[Ex] =
  ## `String::from`, `Vec::new`, `HashMap::new`, `vec::from_elem`, `std::cmp::max`.
  let o = owner.split('.')[^1]
  case o & "::" & name
  of "Box::new", "Rc::new", "Arc::new", "RefCell::new", "Cell::new":
    # the parser reads these wrappers as the type they hold
    if args.len == 1: return some(e.expr(args[0].argOf, expected))
  of "String::from", "String::from_str":
    if args.len == 1: return some(e.toStr(e.expr(args[0].argOf, tStr)))
  of "String::new", "String::with_capacity":
    return some(ex("\"\"", tStr))
  of "Vec::new", "Vec::with_capacity", "HashMap::new", "HashMap::with_capacity",
     "BTreeMap::new", "HashSet::new", "HashSet::with_capacity", "BTreeSet::new":
    var t = expected
    if t.isNil or t.kind notin {tkSeq, tkMap}:
      t = if o in ["Vec", "HashSet", "BTreeSet"]: seqOf(tUnknown) else: mapOf(tUnknown, tUnknown)
    if t.kind == tkSeq and o in ["HashSet", "BTreeSet"]:
      # each value once (a BTreeSet in order): rscompat's HashSet_/BTreeSet_
      t = seqOf(t.elem)
      t.name = if o == "HashSet": "set" else: "sortedset"
    return some(e.defaultValue(t))
  of "vec::from_elem":
    if args.len == 2:
      let el = if expected != nil and expected.kind == tkSeq: expected.elem else: nil
      let v = e.expr(args[0].argOf, el)
      return some(e.libCall("seqFilled", @[v, e.expr(args[1].argOf, tInt)], seqOf(v.typ)))
  of "cmp::max", "cmp::min":
    return e.mathCall(name, args, expected)
  else: discard
  none(Ex)

proc qualifiedCall(e: Emitter, owner, name: string, args: seq[XLangNode],
                   expected: TType, isStmt = false): Option[Ex] =
  ## `Console.WriteLine`, `fmt.Println`, `System.out.println`, `Math.Sqrt`,
  ## `console.log`: library calls reached through a class or package name.
  var home = owner.split('.')[^1]
  if e.m.sourceLang == "csharp":
    # `String` is `string`, `Int32` is `int`: one type, two spellings
    case home
    of "String": home = "string"
    of "Char": home = "char"
    of "Int32", "Int64": home = "int"
    of "Double": home = "double"
    of "Boolean": home = "bool"
    else: discard
  if e.m.sourceLang in JvmLangs and home == "StrictMath": home = "Math"
  if e.hasCompat(@[home & "_" & name], args.len):
    # `Owner.f(...)` is `Owner_f` in the language's compat module
    let saved = e.mark
    let c = e.compatCall(@[home & "_" & name], e.compatArgs(args),
                         (if args.len > 0: args[0].argOf else: nil), isStmt)
    if c.isSome: return c
    e.rewind saved
  if e.m.sourceLang == "go":
    let g = e.goQualifiedCall(owner, name, args, expected)
    if g.isSome: return g
  if e.m.sourceLang == "rust":
    let r = e.rsQualifiedCall(owner, name, args, expected)
    if r.isSome: return r
  if e.m.sourceLang in JvmLangs:
    let j = e.jvQualifiedCall(owner, name, args, expected)
    if j.isSome: return j
  let o = owner.toLowerAscii
  if o in ["console", "fmt", "system.out", "out"]:
    if name in PrintLineNames: return some(e.printCall("printLine", args))
    if name in PrintNames: return some(e.printCall("print", args))
    if name == "error": return some(e.printCall("printError", args))
  if o in ["math", "mathf", "system.math"]:
    return e.mathCall(name, args, expected)
  if o in ["strconv"] and name == "Itoa" and args.len == 1:
    return some(e.toStr(e.expr(args[0].argOf)))
  none(Ex)

proc dottedName(n: XLangNode): string =
  case n.kind
  of xnkIdentifier: n.identName
  of xnkMemberAccessExpr:
    let b = dottedName(n.memberExpr)
    if b.len == 0: "" else: b & "." & n.memberName
  of xnkNamedType:
    # a type as a receiver: C#'s `string.Join`, `int.Parse`
    if '<' in n.typeName: "" else: n.typeName
  else: ""

proc ctorName(callee: XLangNode): string =
  ## the type a `new` names, for a stub
  result = dottedName(callee)
  if result.len == 0: result = baseNameOf(callee)

proc scalaBuilder(e: Emitter, callee: XLangNode): string =
  ## `List`, `mutable.ArrayBuffer`, `Map`: a Scala collection built from its
  ## elements (`List(1, 2)`) or empty (`List.empty`, `ArrayBuffer()`). "" when
  ## `callee` names a value or a type of this file instead.
  if e.m.sourceLang != "scala": return ""
  let dn = dottedName(callee)
  if dn.len == 0: return ""
  let parts = dn.split('.')
  let last = parts[^1]
  if last notin ScalaSeqBuilders and last notin ScalaSetBuilders and
     last notin ScalaSortedSetBuilders and last notin ScalaMapBuilders: return ""
  if e.lookup(parts[0]).isSome or last in e.m.types: return ""
  if parts.len > 1 and parts[0] notin ["mutable", "immutable", "collection", "scala"]: return ""
  last

proc scalaCollection(e: Emitter, kind: string, args: seq[XLangNode], expected: TType): Ex =
  ## A Scala collection from its elements: a list; a set holds each value
  ## once (a sorted one in order); a map from `k -> v` pairs.
  if kind in ScalaMapBuilders:
    var entries: seq[XLangNode]
    for a in args:
      let p = a.argOf
      if p.kind != xnkTupleExpr or p.elements.len != 2:
        return e.hole("`" & kind & "(...)` of something other than `k -> v` pairs", expected)
      entries.add XLangNode(kind: xnkDictEntry, key: p.elements[0], value: p.elements[1])
    return e.mapLiteral(XLangNode(kind: xnkMapLiteral, entries: entries), expected)
  var elems: seq[XLangNode]
  for a in args: elems.add a.argOf
  var x = e.listLiteral(elems, expected)
  if kind in ScalaSetBuilders or kind in ScalaSortedSetBuilders:
    x.typ = seqOf(x.typ.elem)
    x.typ.name = if kind in ScalaSortedSetBuilders: "sortedset" else: "set"
    if elems.len > 1:
      x = e.libCall(if kind in ScalaSortedSetBuilders: "seqSorted" else: "seqUnique", @[x], x.typ)
      if kind in ScalaSortedSetBuilders:
        x = e.libCall("seqUnique", @[x], x.typ)
  x

proc call(e: Emitter, n: XLangNode, expected: TType, isStmt = false): Ex =
  # what a pending fn standing in for this call returns: nothing for a
  # statement, a value (typed from use, else guessed) for anything else
  let stubRet = if expected.isNil and not isStmt: tUnknown else: expected
  let callee = n.callee
  let args = n.args
  if e.m.sourceLang == "scala":
    let b = e.scalaBuilder(callee)
    if b.len > 0: return e.scalaCollection(b, args, expected)
    if args.len == 0 and callee.kind == xnkMemberAccessExpr and callee.memberName == "empty" and
       e.scalaBuilder(callee.memberExpr).len > 0:
      # `List.empty`, `Map.empty`: what the place wants, empty
      let b = e.scalaBuilder(callee.memberExpr)
      var t = expected
      if t.isNil or t.kind notin {tkSeq, tkMap}:
        t = if b in ScalaMapBuilders: mapOf(tUnknown, tUnknown) else: seqOf(tUnknown)
      return e.defaultValue(t)
  if e.m.sourceLang == "java" and args.len == 0 and callee.kind == xnkMemberAccessExpr and
     callee.memberName == "next" and callee.memberExpr.kind == xnkCallExpr and
     callee.memberExpr.args.len == 0 and
     callee.memberExpr.callee.kind == xnkMemberAccessExpr and
     callee.memberExpr.callee.memberName == "iterator":
    # `xs.iterator().next()`: a fresh iterator's first step is the first element
    let xs = e.expr(callee.memberExpr.callee.memberExpr)
    if xs.typ.kind == tkSeq:
      return ex(e.asReceiver(xs).code & "[0]", xs.typ.elem, fChain)
  # a sum's variant: `Shape::Circle(r)`, `Shape::Rect { w, h }`
  let (sumTi, vi) = e.sumVariantOf(callee, expected)
  if sumTi != nil:
    if sumTi.genericParams.len > 0:
      return e.hole("`" & sumTi.variants[vi].src & "(...)` where nothing says which " &
                    sumTi.src & " it builds", expected)
    return e.variantValue(sumTi, vi, args)
  if e.m.sourceLang in ["rust", "scala"] and args.len == 1 and callee.kind == xnkIdentifier and
     callee.identName == "Some":
    # Rust's and Scala's `Some(x)`: a plain value is a present `T?` wherever
    # one is wanted
    let inner = if expected != nil and expected.kind == tkOpt: expected.elem else: nil
    var x = e.expr(args[0].argOf, inner)
    if inner != nil and inner.isKnown: x = e.coerce(x, inner)
    x.typ = optOf(x.typ)
    return x
  # `new T[n][m]` (Java, C#): n lists of m zero values; a dimension left
  # out (`new T[n][]`) is an empty list
  if n.isConstructor and callee.kind == xnkArrayType and args.len >= 1:
    let t = e.m.mapType(callee)
    var levels: seq[TType]   # the list type at each dimension, outermost first
    var cur = t
    for _ in args:
      if cur.isNil or cur.kind != tkSeq: break
      levels.add cur
      cur = cur.elem
    if levels.len == args.len:
      var v = e.defaultValue(levels[^1].elem)
      for i in countdown(args.high, 0):
        let d = e.coerce(e.expr(args[i].argOf, tInt), tInt)
        v = e.libCall("seqFilled", @[v, d], levels[i])
      return v
  # constructors
  if n.isConstructor or e.isTypeName(callee) != nil:
    let ti = e.isTypeName(callee)
    if ti != nil: return e.construct(ti, args, expected)
    if callee.kind == xnkMemberAccessExpr:
      let t2 = e.m.typeOfDecl(callee.memberName)
      if t2 != nil: return e.construct(t2, args, expected)
    var built = e.m.mapType(callee)
    if built.kind in {tkSeq, tkMap} and expected != nil and expected.kind == built.kind and
       not built.isKnown:
      built = expected   # `new HashMap<>()`: the diamond's types are its target's
    if built.kind in {tkStr, tkSeq, tkMap}:
      # a library collection or a StringBuilder: empty, a copy of its one
      # collection argument, or (an int argument) empty with a capacity
      if args.len == 1:
        let x = e.expr(args[0].argOf)
        if built.kind == tkStr and x.typ.kind == tkStr: return x
        if built.kind == tkStr and x.typ.kind == tkSeq and x.typ.elem.kind == tkStr:
          e.useImport "str"   # `new String(char[])`
          return ex("{parts: " & e.asPayload(x).code & ", sep: \"\"} joinStr", tStr, fCall)
        if built.kind != tkStr and x.typ.kind == built.kind: return x
        if x.typ.kind != tkInt: return e.stubCall("new" & typeName(ctorName(callee)),
                                                  none(Ex), args, stubRet,
                                                  "new " & ctorName(callee))
        if built.kind == tkSeq and e.m.sourceLang in ["haxe", "typescript"] and
           ctorName(callee).endsWith("Array") and ctorName(callee) != "Array":
          # `new Uint8Array(n)`: a typed array is n zeros
          return e.libCall("seqFilled", @[e.defaultValue(built.elem), x], built)
        discard x   # a capacity: Tuck sizes its lists itself
      elif args.len == 3 and built.kind == tkStr:
        let x = e.expr(args[0].argOf)
        if x.typ.kind == tkSeq and x.typ.elem.kind == tkStr:
          # `new String(char[], offset, count)`
          let off = e.hoist(e.coerce(e.expr(args[1].argOf, tInt), tInt))
          let cnt = e.coerce(e.expr(args[2].argOf, tInt), tInt)
          let hi = ex(off.code & " + " & e.asOperand(cnt, 1, true).code, tInt, fBin, 1)
          let part = e.libCall("seqSlice", @[x, off, hi], x.typ)
          e.useImport "str"
          return ex("{parts: " & e.asPayload(part).code & ", sep: \"\"} joinStr", tStr, fCall)
        return e.stubCall("new" & typeName(ctorName(callee)), none(Ex), args,
                          stubRet, "new " & ctorName(callee))
      elif args.len > 1:
        return e.stubCall("new" & typeName(ctorName(callee)), none(Ex), args,
                          stubRet, "new " & ctorName(callee))
      return e.defaultValue(built)
    return e.stubCall("new" & typeName(ctorName(callee)), none(Ex), args,
                      stubRet, "new " & ctorName(callee))
  if e.m.sourceLang == "go" and callee.kind == xnkArrayType and args.len == 1:
    let t = e.m.mapType(callee)
    let x = e.expr(args[0].argOf, t)
    if x.typ.kind == tkStr and t.kind == tkSeq and t.elem.kind == tkInt:
      # `[]byte(s)` is its bytes, `[]rune(s)` its code points
      let helper = if t.elem.name == "byte": "strBytes" else: "strRuneCodes"
      return e.libCall(helper, @[x], t)
    if x.typ.kind == tkSeq: return x
  case callee.kind
  of xnkIdentifier:
    let name = callee.identName
    if name == CompPush and e.comps.len > 0: return e.compPush(args)
    if name == ChoiceSet and e.choices.len > 0: return e.choiceSet(args)
    if name == "$" and args.len == 1: return e.toStr(e.expr(args[0].argOf))
    if e.m.sourceLang == "rust" and name.endsWith("!"):
      let r = e.rsMacro(name, args, expected)
      if r.isSome: return r.get
      return e.stubCall(name[0 .. ^2] & "Macro", none(Ex), args, stubRet, name & "(...)")
    let cl = e.closureCall(name, args)
    if cl.isSome: return cl.get
    let local = e.lookup(name)
    if local.isSome and local.get.typ.kind == tkFn:
      return e.callThrough(ex(local.get.name, local.get.typ), args)
    if e.lookup(name).isNone:
      if e.m.sourceLang == "java" and name == "getClass" and args.len == 0 and
         e.cls != nil and e.cls.findMethods(name).len == 0:
        return ex("\"" & e.cls.src & "\"", tStr)   # as `x.getClass()` (jvMethod)
      # an implicit-`this` method or a static of the enclosing class
      if e.cls != nil:
        if e.inMember:
          let f = e.pickByTypes(e.cls.findMethods(name), args)
          if f != nil: return e.callMethod(ex("self", e.selfType), f, args, expected)
        var c0 = e.cls   # its statics, then the enclosing classes'
        while c0 != nil:
          let s = e.pickByTypes(c0.findStatics(name), args)
          if s != nil: return e.callFn(s, args, expected)
          c0 = c0.outer
      if name in e.m.fns:
        let f = e.pickByTypes(e.m.fns[name], args)
        if f != nil and (name.toLowerAscii notin MathNames or e.argsFit(f, args)):
          return e.callFn(f, args, expected)
      # a probe that turns the call down leaves nothing behind: its
      # arguments are read again below
      let saved = e.mark
      let home = freeHome(e.m.sourceLang)
      if home.len > 0 and e.hasCompat(@[home & "_" & name], args.len):
        let c = e.compatCall(@[home & "_" & name], e.compatArgs(args),
                             (if args.len > 0: args[0].argOf else: nil), isStmt)
        if c.isSome: return c.get
        e.rewind saved
      if e.m.sourceLang == "python":
        let p = e.pyBuiltin(name, args, expected)
        if p.isSome: return p.get
        e.rewind saved
      let b = e.builtinCall(name, args, expected, isStmt)
      if b.isSome: return b.get
      e.rewind saved
    return e.stubCall(name, none(Ex), args, stubRet, name & "(...)")
  of xnkMemberAccessExpr:
    let base = callee.memberExpr
    let name = callee.memberName
    # base(...).m / super.m: the base class's member, flattened into ours
    if base.kind == xnkBaseExpr and e.inMember:
      # the base's body: kept as `super.m` where this class overrides it, the
      # inherited copy otherwise
      var f = e.pickByTypes(e.cls.findMethods("super." & name), args)
      if f.isNil: f = e.pickByTypes(e.cls.findMethods(name), args)
      if f != nil:
        return e.callMethod(ex("self", e.selfType), f, args, expected)
    # a static, or a library call through a class or package name
    let ti = e.isTypeName(base)
    if ti != nil:
      let s = e.pickByTypes(ti.findStatics(name), args)
      if s != nil: return e.callFn(s, args, expected)
      if ti.kind == tyEnum and name == "values" and args.len == 0:
        var vs: seq[string]
        for (_, tn) in ti.enumMembers: vs.add ti.name & "." & tn
        # hoisted when read through: `[..].len` crashes tuck's nim lowering
        return e.hoist(ex("[" & vs.join(", ") & "]", seqOf(named(ti.name))))
    let dn = dottedName(base)
    if dn.len > 0 and (dn.find('.') >= 0 or e.lookup(dn).isNone) and ti.isNil and
       not e.namesValue(base):
      let saved = e.mark
      let q = e.qualifiedCall(dn, name, args, expected, isStmt)
      if q.isSome: return q.get
      e.rewind saved
      if e.lookup(dn.split('.')[0]).isNone and not (e.inMember and
         e.cls.findField(dn.split('.')[0]) >= 0) and dn notin ["this", "self"]:
        return e.stubCall(valueName(dn.replace(".", "_")) & typeName(name), none(Ex),
                          args, stubRet, dn & "." & name & "(...)")
    if e.m.sourceLang == "rust":
      let saved = e.mark
      let r = e.rsMethod(base, name, args, expected, isStmt)
      if r.isSome: return r.get
      e.rewind saved   # not one of std's: the receiver is read again below
    if e.m.sourceLang == "kotlin":
      let saved = e.mark
      let k = e.ktMethod(base, name, args, isStmt)
      if k.isSome: return k.get
      e.rewind saved
    if e.m.sourceLang == "scala":
      let saved = e.mark
      let recv = e.expr(base)
      if recv.typ.kind == tkOpt:
        let r = e.scOptMethod(recv, name, args)
        if r.isSome: return r.get
      e.rewind saved
    # a method of a known receiver
    let recv = e.expr(base)
    let rti = e.m.userType(recv.typ)
    if rti != nil:
      let f = e.pickByTypes(rti.findMethods(name), args)
      if f != nil: return e.callMethod(recv, f, args, expected)
      let fi = rti.findField(name)
      if fi >= 0 and rti.fields[fi].typ.kind == tkFn:
        # a fn stored in a field: `{..} obj.field`
        let r = e.asReceiver(recv)
        return e.callThrough(ex(r.code & "." & rti.fields[fi].name, rti.fields[fi].typ, fChain),
                             args)
    if e.m.sourceLang == "crystal" and name == "to_s" and args.len == 0:
      return e.toStr(recv)   # Crystal's text of a value
    if e.ufcs and name in e.m.fns:
      # Nim's method-call syntax: `x.f(a)` is `f(x, a)`
      let f = e.pickByTypes(e.m.fns[name], @[base] & args)
      if f != nil: return e.callFn(f, @[base] & args, expected)
    # the source library's method of a str, list, map...: its compat module's
    var bases: seq[string]
    for k in kindNames(e.m.sourceLang, recv.typ): bases.add k & "_" & name
    if e.m.sourceLang in JvmLangs: e.jvNotes(name, args)
    if e.hasCompat(bases, args.len + 1):
      let saved = e.mark
      let want = e.compatExpect(bases, recv.typ, args.len)
      let c = e.compatCall(bases, @[recv] & e.compatArgs(args, want), base, isStmt)
      if c.isSome: return c.get
      e.rewind saved
    if e.m.sourceLang == "go" and recv.typ.kind == tkStr and args.len == 0:
      # an error's text, a strings.Builder's text and length: the str itself
      if name in ["Error", "String"]: return recv
      if name == "Len": return ex(e.asReceiver(recv).code & ".len", tInt, fChain)
    if e.m.sourceLang in JvmLangs:
      let j = e.jvMethod(base, recv, name, args, isStmt)
      if j.isSome: return j.get
    if e.m.sourceLang == "haxe" and recv.typ.kind == tkMap and name == "get" and args.len == 1:
      # a key's value, the zero of its type when absent (Haxe's is null)
      return e.mapRead(recv, args[0].argOf, "mapGet", recv.typ.elem)
    if e.m.sourceLang == "haxe" and recv.typ.kind == tkSeq and recv.typ.name == "hxlist" and
       args.len == 0 and name in ["first", "last", "pop"]:
      return e.hxListEnd(base, recv, name)
    let s = e.strMethod(recv, name, args)
    if s.isSome: return s.get
    let q = e.seqMethod(base, recv, name, args)
    if q.isSome: return q.get
    return e.stubCall(name, some(recv), args, stubRet, "." & name & "(...)")
  else:
    return e.stubCall("call", none(Ex), args, stubRet, $callee.kind & " call")

# =============================================================================
# Expressions
# =============================================================================

proc numConst(e: Emitter, ty, name: string): Option[Ex] =
  ## A numeric type's constant: Rust `f64::NAN`, `i32::MAX`; C# `double.NaN`,
  ## `int.MaxValue`; Java `Integer.MAX_VALUE`; Go `math.MaxInt64`. The
  ## languages disagree on what a float's MIN and EPSILON mean, so the table
  ## is per language. A constant past Tuck's 64-bit `int` (`u64::MAX`) is
  ## not one of them, and stays a hole.
  let lang = e.m.sourceLang
  let t = ty.toLowerAscii
  proc i(v: string): Option[Ex] = some(ex(v, tInt))
  proc f(v: string): Option[Ex] = some(ex(v, tFloat))
  let nan = proc (): Option[Ex] = some(e.libCall("f64Nan", @[], tFloat))
  let inf = proc (): Option[Ex] = some(e.libCall("f64Inf", @[], tFloat))
  let ninf = proc (): Option[Ex] =
    some(ex("(0.0 - " & e.libCall("f64Inf", @[], tFloat).code & ")", tFloat))
  const
    I64Min = "(-9223372036854775807 - 1)"
    F64Max = "1.7976931348623157e308"
    F32Max = "3.4028234663852886e38"
  if lang == "go":
    if t != "math": return none(Ex)
    case name
    of "MaxInt", "MaxInt64": return i("9223372036854775807")
    of "MinInt", "MinInt64": return i(I64Min)
    of "MaxInt32": return i("2147483647")
    of "MinInt32": return i("-2147483648")
    of "MaxInt16": return i("32767")
    of "MinInt16": return i("-32768")
    of "MaxInt8": return i("127")
    of "MinInt8": return i("-128")
    of "MaxUint32": return i("4294967295")
    of "MaxUint16": return i("65535")
    of "MaxUint8": return i("255")
    of "MaxFloat64": return f(F64Max)
    of "SmallestNonzeroFloat64": return f("5e-324")
    of "MaxFloat32": return f(F32Max)
    else: return none(Ex)
  # Java's byte is signed, C#'s is not
  let signedByte = t in ["i8", "sbyte"] or (t == "byte" and lang == "java")
  let intRange = if signedByte: ("-128", "127") else:
    case t
    of "i16", "short": ("-32768", "32767")
    of "i32", "int", "integer", "int32": ("-2147483648", "2147483647")
    of "i64", "isize", "long", "int64": (I64Min, "9223372036854775807")
    of "u8", "byte": ("0", "255")
    of "u16", "ushort", "uint16": ("0", "65535")
    of "u32", "uint", "uint32": ("0", "4294967295")
    else: ("", "")
  if intRange[0].len > 0:
    case name
    of "MAX", "MaxValue", "MAX_VALUE": return i(intRange[1])
    of "MIN", "MinValue", "MIN_VALUE": return i(intRange[0])
    else: return none(Ex)
  let isF64 = t in ["f64", "double"]
  if not (isF64 or t in ["f32", "float", "single"]): return none(Ex)
  let max = if isF64: F64Max else: F32Max
  case name
  of "NAN", "NaN": return nan()
  of "INFINITY", "PositiveInfinity", "POSITIVE_INFINITY": return inf()
  of "NEG_INFINITY", "NegativeInfinity", "NEGATIVE_INFINITY": return ninf()
  of "MAX", "MaxValue", "MAX_VALUE": return f(max)
  # Rust's and C#'s MIN is the most negative value; Java's MIN_VALUE the
  # smallest positive one
  of "MIN", "MinValue": return f("(0.0 - " & max & ")")
  of "MIN_VALUE":
    return f(if isF64: "5e-324" else: "1.401298464324817e-45")
  of "MIN_POSITIVE": return f(if isF64: "2.2250738585072014e-308" else: "1.1754943508222875e-38")
  of "EPSILON":   # Rust: the gap above 1.0
    return f(if isF64: "2.220446049250313e-16" else: "1.1920928955078125e-07")
  of "Epsilon":   # C#: the smallest positive subnormal
    return f(if isF64: "5e-324" else: "1.401298464324817e-45")
  else: return none(Ex)

proc memberAccess(e: Emitter, n: XLangNode, expected: TType): Ex =
  let base = n.memberExpr
  let name = n.memberName
  if base.kind in {xnkThisExpr, xnkBaseExpr} and e.inMember:
    let f = e.fieldRef(e.cls, ex("self", e.selfType), name)
    if f.isSome: return f.get
  let ti = e.isTypeName(base)
  if ti != nil:
    case ti.kind
    of tyEnum, tyObject:
      if ti.kind == tyEnum:
        for (s, tn) in ti.enumMembers:
          if s == name: return ex(ti.name & "." & tn, named(ti.name), fChain)
      if (ti.src & "." & name) in e.m.classConsts:
        let c = e.m.classConsts[ti.src & "." & name]
        return ex(c.name, c.typ)
      let st = e.staticTable(ti, name)
      if st.isSome: return st.get
    of tySum:
      let s = e.sumFor(ti, expected)
      let i = s.findVariant(name)
      if i >= 0:
        if s.genericParams.len > 0:
          return e.hole("`" & name & "` where nothing says which " & s.src & " it is", expected)
        if s.variants[i].fields.len == 0:
          return ex(s.name & "." & s.variants[i].name, named(s.name), fChain)
        return e.hole("variant " & name & " as a fn value", expected)
    else: discard
  if e.m.sourceLang == "kotlin" and name in ["indices", "lastIndex"]:
    let saved = e.mark
    let x = e.expr(base)
    if x.typ.kind in {tkSeq, tkStr}:
      e.useImport "seq"
      let l = ex(e.asReceiver(x).code & ".len", tInt, fChain)
      if name == "lastIndex": return ex(l.code & " - 1", tInt, fBin, 1)
      return e.libCall("seqIota", @[l], seqOf(tInt))
    e.rewind saved
  let dn = dottedName(base)
  if dn.len > 0 and e.lookup(dn.split('.')[0]).isNone and ti.isNil and
     not (e.inMember and e.cls.findField(dn.split('.')[0]) >= 0):
    if e.m.sourceLang == "go":
      let v = e.goFnValue(dn, name)
      if v.isSome: return v.get
    if '.' notin dn:
      let c = e.numConst(dn, name)
      if c.isSome: return c.get
    case (dn & "." & name).toLowerAscii
    of "math.pi": return ex("3.141592653589793", tFloat)
    of "math.e": return ex("2.718281828459045", tFloat)
    else: discard
  let beforeRecv = e.mark
  let recv = e.expr(base)
  if recv.typ.kind == tkRecord:
    for f in recv.typ.fields:
      # a tuple's element by its index (Rust's `.0`, Scala's `._1`), as Tuck names it
      if f.name == name or (name.len > 0 and name.allCharsInSet(Digits) and f.name == "v" & name):
        return ex(e.asReceiver(recv).code & "." & f.name, f.typ, fChain)
  let rti = e.m.userType(recv.typ)
  if rti != nil:
    let f = e.fieldRef(rti, e.asReceiver(recv), name)
    if f.isSome: return f.get
  if e.ufcs and name in e.m.fns:
    # Nim's method-call syntax: `r.area` is `area(r)`
    e.rewind beforeRecv
    return e.call(XLangNode(kind: xnkCallExpr, callee: n, args: @[]), expected)
  if e.m.sourceLang in ["scala", "crystal", "d"] and n.memberName.len > 0 and
     n.memberName[0] notin {'0'..'9'}:
    # Scala's and Crystal's uniform access: what is not a field is a method
    # called with no arguments (`s.area`, `xs.length`, `c.n`)
    e.rewind beforeRecv
    return e.call(XLangNode(kind: xnkCallExpr, callee: n, args: @[]), expected)
  if name in LenNames and recv.typ.kind in {tkSeq, tkStr}:
    if recv.typ.kind == tkSeq: e.useImport "seq"
    return ex(e.asReceiver(recv).code & ".len", tInt, fChain)
  if recv.typ.kind == tkMap:
    # a C#/Java map's properties
    case name
    of "Count", "Length", "size":
      e.useImport "seq"
      return ex(e.asReceiver(recv).code & ".keys.len", tInt, fChain)
    of "Keys", "keys": return ex(e.asReceiver(recv).code & ".keys", seqOf(recv.typ.key), fChain)
    of "Values", "values": return ex(e.asReceiver(recv).code & ".values", seqOf(recv.typ.elem), fChain)
    else: discard
  if rti.isNil and recv.typ.kind == tkUnknown:
    # a field read is a value: its stub returns one even with no context
    return e.stubCall(name, some(recv), @[], (if expected.isNil: tUnknown else: expected),
                      "." & name)
  e.hole("member " & name & " of " & $recv.typ, expected)

proc isCharEx(x: Ex): bool = x.typ.kind == tkStr and x.typ.name == "char"

proc charPromotes(e: Emitter): bool =
  ## A char in arithmetic is promoted to its code (Java, C#, Scala; not
  ## Kotlin, whose `Char + Int` is a Char).
  e.m.sourceLang in ["java", "csharp", "scala"]

proc charCode(e: Emitter, x: Ex): Ex =
  ## The code point of a one-char `str`.
  let d = e.hoist(e.libCall("strDecodeRune", @[x, ex("0", tInt)],
                            recordOf(@[(name: "runeCode", typ: tInt), (name: "runeLen", typ: tInt)])))
  ex(d.code & ".runeCode", tInt, fChain)

proc operands(e: Emitter, n: XLangNode, expected: TType): (Ex, Ex) =
  ## Both sides of an arithmetic operator. In Go a float constant beside an
  ## int is an int constant (`q*1e9`), so it is read with the other side's
  ## type; a literal has no effects, so reading it second changes nothing.
  ## A text result says nothing of a side's type: `x.low + s` adds an int's
  ## text, so each side is read as what it is.
  let expected = if expected != nil and expected.kind == tkStr: nil else: expected
  if e.m.sourceLang == "go" and n.binaryLeft.kind == xnkFloatLit and
     n.binaryRight.kind != xnkFloatLit:
    let r = e.expr(n.binaryRight, expected)
    let l = e.expr(n.binaryLeft, if r.typ.kind == tkInt: r.typ else: expected)
    return (l, r)
  let l = e.expr(n.binaryLeft, expected)
  let rWant = if e.m.sourceLang == "go" and l.typ.kind == tkInt and
                 n.binaryRight.kind == xnkFloatLit: l.typ
              else: expected
  (l, e.expr(n.binaryRight, rWant))

proc binary(e: Emitter, n: XLangNode, expected: TType): Ex =
  let op = n.binaryOp
  case op
  of opLogicalAnd, opLogicalOr:
    let l = e.asOperand(e.condOf(n.binaryLeft), -1, false)
    let saved = e.pre
    e.pre = @[]
    let r = e.asOperand(e.condOf(n.binaryRight), -1, true)
    let rPre = e.pre
    e.pre = saved
    let word = if op == opLogicalAnd: "and" else: "or"
    if rPre.len == 0:
      return ex(l.code & " " & word & " " & r.code, tBool, fBin, -1)
    # the right side has statements of its own: run them only when the
    # source would have evaluated it
    let t = e.temp("cond")
    e.pre.add "var " & t & " = " & l.code
    e.pre.add (if op == opLogicalAnd: "if " & t & ":" else: "if not " & t & ":")
    for p in rPre: e.pre.add "  " & p
    e.pre.add "  " & t & " = " & r.code
    return ex(t, tBool)
  of opNullCoalesce:
    return e.nullCoalesce(n.binaryLeft, n.binaryRight, expected)
  of opEqual, opNotEqual, opIdentical, opNotIdentical:
    let isEq = op in {opEqual, opIdentical}
    if e.m.sourceLang == "php" and op in {opIdentical, opNotIdentical}:
      # `strpos(..) === false`: a result that is false when there is none is
      # a `T?` (phpcompat), and `=== false` asks whether it is absent
      let lf = n.binaryLeft.kind == xnkBoolLit and not n.binaryLeft.boolValue
      let rf = n.binaryRight.kind == xnkBoolLit and not n.binaryRight.boolValue
      if lf or rf:
        let saved = e.mark
        let x = e.expr(if rf: n.binaryLeft else: n.binaryRight)
        if x.typ.kind == tkOpt:
          let r = e.asReceiver(x)
          return (if isEq: ex("not " & r.code & ".ok", tBool, fUnary)
                  else: ex(r.code & ".ok", tBool, fChain))
        e.rewind saved
    # comparisons with null: only an optional can be absent
    if n.binaryRight.kind in {xnkNilLit, xnkNoneLit} or n.binaryLeft.kind in {xnkNilLit, xnkNoneLit}:
      let other = if n.binaryRight.kind in {xnkNilLit, xnkNoneLit}: n.binaryLeft else: n.binaryRight
      let x = e.expr(other)
      if x.typ.kind == tkOpt:
        let r = e.asReceiver(x)
        return (if isEq: ex("not " & r.code & ".ok", tBool, fUnary)
                else: ex(r.code & ".ok", tBool, fChain))
      if x.typ.kind in {tkInt, tkFloat, tkStr, tkBool}:
        # `null` is this type's zero value (see xnkNilLit), so test for that
        e.note "`null` read as the zero value of its type: Tuck values are never absent"
        let l = e.asOperand(x, 0, false)
        return ex(l.code & (if isEq: " == " else: " != ") & e.defaultValue(x.typ).code,
                  tBool, fBin, 0)
      if x.typ.kind in {tkSeq, tkMap} and e.m.sourceLang in ["go", "python"]:
        # a nil slice or map is an empty one here
        e.note "a null (nil, None) list or map read as an empty one"
        let r = e.asReceiver(x)
        let len = r.code & (if x.typ.kind == tkMap: ".keys.len" else: ".len")
        return ex(len & (if isEq: " == 0" else: " != 0"), tBool, fBin, 0)
      e.note "null comparison on a value that cannot be absent in Tuck: folded to " &
             (if isEq: "false" else: "true")
      return ex(if isEq: "false" else: "true", tBool)
    var l = e.expr(n.binaryLeft)
    var r = e.expr(n.binaryRight, l.typ)
    if l.typ.kind == tkFloat: r = e.coerce(r, tFloat)
    if r.typ.kind == tkFloat: l = e.coerce(l, tFloat)
    let ls = e.asOperand(l, 0, false)
    let rs = e.asOperand(r, 0, true)
    ex(ls.code & (if isEq: " == " else: " != ") & rs.code, tBool, fBin, 0)
  of opLess, opLessEqual, opGreater, opGreaterEqual:
    var l = e.expr(n.binaryLeft)
    var r = e.expr(n.binaryRight, l.typ)
    if e.m.sourceLang == "go" and intResult(l, r).name == "uint64":
      # unsigned order: `a > b` is `b < a`, `a <= b` is `not (b < a)`
      let swap = op in {opGreater, opLessEqual}
      let c = e.libCall("u64Less", if swap: @[r, l] else: @[l, r], tBool)
      if op in {opLess, opGreater}: return c
      return ex("not " & e.hoist(c).code, tBool, fUnary)
    if l.typ.kind == tkFloat: r = e.coerce(r, tFloat)
    if r.typ.kind == tkFloat: l = e.coerce(l, tFloat)
    let sym = case op
              of opLess: " < "
              of opLessEqual: " <= "
              of opGreater: " > "
              else: " >= "
    ex(e.asOperand(l, 0, false).code & sym & e.asOperand(r, 0, true).code, tBool, fBin, 0)
  of opAdd, opSub, opMul, opDiv, opMod, opIntDiv, opConcat:
    var (l, r) = e.operands(n, expected)
    if op == opMul and (l.typ.kind == tkStr and r.typ.kind == tkInt or
                        l.typ.kind == tkInt and r.typ.kind == tkStr):
      # Python's `s * n`: `s` repeated, none for n <= 0
      let (s, k) = if l.typ.kind == tkStr: (l, r) else: (r, l)
      return e.libCall("strRepeat", @[s, k], tStr)
    if op == opConcat and l.typ.kind == tkSeq:
      # D's `~` on an array: another array appended, or one element
      e.useImport "seq"
      if r.typ.kind == tkSeq or r.form == fEmptyList:
        return e.libCall("seqConcat", @[l, e.coerce(r, l.typ)], l.typ)
      let v = e.pushValue(e.coerce(r, l.typ.elem))
      let recv = if l.form in {fAtom, fChain}: l else: e.hoist(l)
      return ex(e.asReceiver(recv).code & ".push {value: " & v.code & "}", recv.typ, fCall)
    if e.charPromotes and op != opConcat and (l.isCharEx or r.isCharEx):
      # Java's, C#'s and Scala's char in arithmetic is its code: `'a' + 1`
      # is 98, `c - '0'` a digit's value. Beside a string it stays text.
      let numeric = proc (x: Ex): bool = x.typ.kind in {tkInt, tkFloat} or x.isCharEx
      if numeric(l) and numeric(r):
        if l.isCharEx: l = e.charCode(l)
        if r.isCharEx: r = e.charCode(r)
    if op in {opAdd, opConcat} and (l.typ.kind == tkStr or r.typ.kind == tkStr or op == opConcat):
      l = e.toStr(l)
      r = e.toStr(r)
      # `"" + x`, a value's text (Haxe's `Std.string`, Java's idiom): the text alone
      if l.code == "\"\"": return r
      if r.code == "\"\"": return l
      return ex(e.asOperand(l, 1, false).code & " + " & e.asOperand(r, 1, true).code,
                tStr, fBin, 1)
    let trueDiv = op == opDiv and e.m.sourceLang in ["python", "javascript",
                                                      "typescript", "js", "ts", "nim", "crystal", "haxe"]
    let isF = trueDiv or l.typ.kind == tkFloat or r.typ.kind == tkFloat or
              (expected != nil and expected.kind == tkFloat and op == opDiv and
               (l.typ.kind == tkUnknown or r.typ.kind == tkUnknown))
    let t = if isF: tFloat elif l.typ.kind == tkInt or r.typ.kind == tkInt: tInt
            else: l.typ
    if isF:
      l = e.coerce(l, tFloat)
      r = e.coerce(r, tFloat)
    let (sym, prec) = case op
      of opAdd: (" + ", 1)
      of opSub: (" - ", 1)
      of opMul: (" * ", 2)
      of opMod: (" % ", 2)
      of opIntDiv: (" /i ", 2)
      else: ((if isF: " /f " else: " /i "), 2)
    if op == opIntDiv and isF:
      # Python's `//` on floats, floored
      return e.libCall("floatFloorDiv", @[l, r], tFloat)
    if op == opMod and isF:
      # Tuck's `%` takes integers: C's fmod, or Python's floored one
      let floored = e.m.sourceLang in ["python", "crystal", "ruby"]
      return e.libCall(if floored: "floatFloorMod" else: "floatRem", @[l, r], tFloat)
    if t.kind == tkInt and op in {opIntDiv, opMod} and e.m.sourceLang in ["python", "crystal", "ruby"]:
      # floored, toward negative infinity: `-7 // 2` is -4, `-7 % 3` is 2
      return e.libCall(if op == opIntDiv: "intFloorDiv" else: "intFloorMod", @[l, r], tInt)
    if t.kind == tkInt and e.m.sourceLang == "go":
      let it = intResult(l, r)
      let helper = it.u64Op(op)
      if helper.len > 0: return e.libCall(helper, @[l, r], it)
      if op == opMul and it.intWidth.bits == 32:
        # two 32-bit values can multiply past 2^63: the low bits, then wrapped
        return e.wrapTo(e.libCall("wrapMul", @[l, r], it), it)
      let res = ex(e.asOperand(l, prec, false).code & sym & e.asOperand(r, prec, true).code,
                   it, fBin, prec)
      return (if it.wraps(op): e.wrapTo(res, it) else: res)
    ex(e.asOperand(l, prec, false).code & sym & e.asOperand(r, prec, true).code, t, fBin, prec)
  of opPow:
    # int ** int is an int in Python and PHP (a non-negative exponent); in
    # TypeScript a double, integral while the exponent is a non-negative
    # literal (`2 ** 10`), as the TypeScript front end infers it
    let saved = e.mark
    let lt = e.expr(n.binaryLeft).typ
    let rt = e.expr(n.binaryRight).typ
    e.rewind saved
    if lt.kind == tkInt and rt.kind == tkInt and (e.m.sourceLang in ["python", "php"] or
       (e.m.sourceLang == "typescript" and n.binaryRight.kind == xnkIntLit)):
      let a = e.m.foldGoInt(n.binaryLeft)
      let b = e.m.foldGoInt(n.binaryRight)
      if a.isSome and b.isSome and abs(a.get) >= 2 and
         float(b.get) * ln(float(abs(a.get))) >= 63.0 * ln(2.0):
        # `2**128`: past 64 bits, where Python's ints keep going (PHP's turn
        # float); the nearest float is what `math.log(2**128)` reads anyway
        e.note "integer power past 64 bits computed as a float"
        return e.mathCall("pow", @[n.binaryLeft, n.binaryRight], expected).get
      return e.libCall("intPow", @[e.expr(n.binaryLeft, tInt), e.expr(n.binaryRight, tInt)], tInt)
    return e.mathCall("pow", @[n.binaryLeft, n.binaryRight], expected).get
  of opIn, opNotIn:
    # `x in xs`: a key of a map, a value of a list, a substring of a str
    let c = e.expr(n.binaryRight)
    var test: Ex
    case c.typ.kind
    of tkMap:
      let k = e.coerce(e.expr(n.binaryLeft, c.typ.key), c.typ.key)
      let i = e.libCall("mapIndex", @[c, k], tInt)
      test = ex(e.asOperand(i, 0, false).code & " >= 0", tBool, fBin, 0)
    of tkSeq:
      let v = e.coerce(e.expr(n.binaryLeft, c.typ.elem), c.typ.elem)
      test = e.libCall("seqContains", @[c, v], tBool)
    of tkStr:
      test = e.libCall("strContains", @[c, e.expr(n.binaryLeft, tStr)], tBool)
    else:
      return e.hole("operator " & $op & " on " & $c.typ, tBool)
    if op == opIn: return test
    let o = if test.form == fCall: e.hoist(test) else: ex("(" & test.code & ")", tBool)
    return ex("not " & o.code, tBool, fUnary)
  of opBitAnd, opBitOr, opBitXor, opShiftLeft, opShiftRight, opShiftRightUnsigned:
    e.useImport "bits"
    let l = e.asPayload(e.expr(n.binaryLeft, tInt))
    let r = e.asPayload(e.expr(n.binaryRight, tInt))
    # a shift's type is its left operand's; the others' the sized operand's
    let it = if op in {opShiftLeft, opShiftRight, opShiftRightUnsigned}:
               (if l.typ.kind == tkInt: l.typ else: tInt)
             else: intResult(l, r)
    let logical = op == opShiftRightUnsigned or
                  (op == opShiftRight and it.intWidth == (64, false))
    let (fname, second) = case op
      of opBitAnd: ("andInt", "b")
      of opBitOr: ("orInt", "b")
      of opBitXor: ("xorInt", "b")
      of opShiftLeft: ("shiftLeftInt", "by")
      else: ((if logical: "shiftRightLogicalInt" else: "shiftRightInt"), "by")
    let res = ex("{a: " & l.code & ", " & second & ": " & r.code & "} " & fname, it, fCall)
    if e.m.sourceLang == "go" and it.wraps(op): return e.wrapTo(res, it)
    res
  of opBitAndNot:
    # Go `a &^ b`: a with b's bits cleared
    e.useImport "bits"
    let l = e.asPayload(e.expr(n.binaryLeft, tInt))
    let r = e.asPayload(e.expr(n.binaryRight, tInt))
    let nr = e.hoist(ex("{a: " & r.code & "} notInt", tInt, fCall))
    ex("{a: " & l.code & ", b: " & nr.code & "} andInt", intResult(l, r), fCall)
  of opRange:
    let l = e.asOperand(e.expr(n.binaryLeft, tInt), 1, false)
    let r = e.asOperand(e.expr(n.binaryRight, tInt), 1, true)
    ex(l.code & " .. " & r.code, seqOf(tInt), fBin, -2)
  else:
    e.hole("operator " & $op, expected)

proc unary(e: Emitter, n: XLangNode, expected: TType): Ex =
  case n.unaryOp
  of opNot:
    let x = e.condOf(n.unaryOperand)
    let o = if x.form in {fAtom, fChain}: x
            elif x.form in {fCall, fIf}: e.hoist(x)
            else: ex("(" & x.code & ")", x.typ)
    ex("not " & o.code, tBool, fUnary)
  of opNegate:
    if n.unaryOperand.kind in {xnkIntLit, xnkFloatLit}:
      let x = e.expr(n.unaryOperand, expected)
      if e.m.sourceLang == "go" and x.typ.kind == tkFloat and
         x.code.allCharsInSet({'0', '.'}):
        return x   # Go's `-0.0` is a constant, and constants are exact: zero
      return ex("-" & x.code, x.typ)
    let x = e.expr(n.unaryOperand, expected)
    let o = if x.form in {fAtom, fChain}: x
            elif x.form in {fCall, fIf}: e.hoist(x)
            else: ex("(" & x.code & ")", x.typ)
    if e.m.sourceLang == "go" and x.typ.kind == tkInt and x.typ.name == "uint64":
      return e.libCall("wrapNeg", @[x], x.typ)
    let neg = ex("-" & o.code, x.typ, fUnary)
    if e.m.sourceLang == "go" and x.typ.kind == tkInt and x.typ.intWidth.bits < 64 and
       not x.typ.intWidth.signed:
      return e.wrapTo(neg, x.typ)   # Go `-x` on an unsigned wraps
    neg
  of opUnaryPlus, opAddressOf, opDereference, opAwait:
    e.expr(n.unaryOperand, expected)
  of opBitNot:
    e.useImport "bits"
    let x = e.asPayload(e.expr(n.unaryOperand, tInt))
    let res = ex("{a: " & x.code & "} notInt", x.typ, fCall)
    if e.m.sourceLang == "go" and x.typ.kind == tkInt and x.typ.intWidth.bits < 64 and
       not x.typ.intWidth.signed:
      return e.wrapTo(res, x.typ)   # Go `^x` on a uint8 is 255 - x
    res
  of opPreIncrement, opPreDecrement, opPostIncrement, opPostDecrement:
    # in expression position: the update becomes a statement of its own
    let x = e.expr(n.unaryOperand)
    let delta = if n.unaryOp in {opPreIncrement, opPostIncrement}: " += 1" else: " -= 1"
    if x.form == fCall:
      # no place to update (a stub for a mutable static): its value, the
      # write said and left out, as a statement's write is
      let what = dottedName(n.unaryOperand)
      e.note "a write to `" & (if what.len > 0: what else: "a value") & "`, which is no place in Tuck, left out"
      return x
    if n.unaryOp in {opPostIncrement, opPostDecrement}:
      let t = e.temp("old")
      e.pre.add "let " & t & " = " & x.code
      e.pre.add x.code & delta
      return ex(t, x.typ)
    e.pre.add x.code & delta
    ex(x.code, x.typ, x.form)
  else:
    e.hole("operator " & $n.unaryOp, expected)

proc blockValue(n: XLangNode): XLangNode =
  ## The single expression an if-expression branch holds (ternary_to_if
  ## and null_coalesce wrap each branch in a one-statement block).
  if n.isNil: return nil
  if n.kind == xnkBlockStmt:
    if n.blockBody.len == 1: return blockValue(n.blockBody[0])
    return nil
  if n.kind == xnkExpressionStmt: return n.exprStmtExpr
  n

proc tailSet(n: XLangNode): XLangNode =
  ## `n` with each value it ends in (every branch's last expression) made a
  ## ChoiceSet call; a branch that ends in a throw or return is left as is.
  if n.isNil: return n
  case n.kind
  of xnkBlockStmt:
    if n.blockBody.len == 0: return n
    var b = n.blockBody
    b[^1] = tailSet(b[^1])
    XLangNode(kind: xnkBlockStmt, blockBody: b)
  of xnkIfStmt:
    var elifs = n.elifBranches
    for i in 0 ..< elifs.len: elifs[i].body = tailSet(elifs[i].body)
    XLangNode(kind: xnkIfStmt, ifCondition: n.ifCondition, ifBody: tailSet(n.ifBody),
              elifBranches: elifs,
              elseBody: if n.elseBody.isSome: some(tailSet(n.elseBody.get)) else: none(XLangNode))
  of xnkSwitchStmt:
    var cases: seq[XLangNode]
    for c in n.switchCases:
      case c.kind
      of xnkCaseClause:
        cases.add XLangNode(kind: xnkCaseClause, caseValues: c.caseValues,
                            caseBody: tailSet(c.caseBody), caseFallthrough: c.caseFallthrough)
      of xnkDefaultClause:
        cases.add XLangNode(kind: xnkDefaultClause, defaultBody: tailSet(c.defaultBody))
      else: cases.add c
    XLangNode(kind: xnkSwitchStmt, switchExpr: n.switchExpr, switchCases: cases)
  of xnkExpressionStmt: tailSet(n.exprStmtExpr)
  of xnkReturnStmt, xnkThrowStmt, xnkExternal_ThrowExpr, xnkBreakStmt, xnkContinueStmt,
     xnkWhileStmt, xnkForeachStmt, xnkDoWhileStmt, xnkExternal_ForStmt, xnkVarDecl,
     xnkLetDecl, xnkConstDecl, xnkAsgn, xnkTryStmt:
    n
  else:
    XLangNode(kind: xnkCallExpr, callee: ident(ChoiceSet), args: @[n])

proc valueStmt(e: Emitter, n: XLangNode, expected: TType): Ex =
  ## An if, switch or block used as a value (Kotlin's `when`, a Rust block):
  ## written as statements whose branches each set one variable. Its type
  ## is what the branches yield, so the declaration is filled in after.
  let name = e.temp("choice")
  e.flush()
  let at = e.lines.len
  e.line ""
  # an int context is a guess, not a rule: `Std.int(f < 0 ? 0. : f) * 255)`
  # hands its int down to a value that is a float
  let soft = expected != nil and expected.kind == tkInt
  e.choices.add Comp(name: name, elem: if expected.isNil: tUnknown else: expected,
                     guessed: soft)
  e.stmt(tailSet(n))
  let c = e.choices.pop()
  let t = if c.elem.isKnown: c.elem else: tInt
  let saved = e.pre
  e.pre = @[]
  let d = e.asPayload(e.defaultValue(t))
  let extra = e.pre
  e.pre = saved
  var decl = spaces(e.ind) & "var " & name & ": " & $concrete(t) & " = " &
             (if d.form == fEmptyList: "[]" else: d.code)
  e.lines[at] = decl
  for i in countdown(extra.high, 0): e.lines.insert(spaces(e.ind) & extra[i], at)
  ex(name, t)

proc ifExpr(e: Emitter, n: XLangNode, expected: TType): Ex =
  ## `c ? a : b`, lowered to an if node, as Tuck's value `if`.
  let a = blockValue(n.ifBody)
  let b = if n.elseBody.isSome: blockValue(n.elseBody.get) else: nil
  if a.isNil or b.isNil or n.elifBranches.len > 0 or
     a.kind in {xnkSwitchStmt, xnkThrowStmt, xnkExternal_ThrowExpr, xnkReturnStmt} or
     b.kind in {xnkSwitchStmt, xnkThrowStmt, xnkExternal_ThrowExpr, xnkReturnStmt}:
    return e.valueStmt(n, expected)
  let c = e.condOf(n.ifCondition)
  let saved = e.pre
  e.pre = @[]
  var x = e.expr(a, expected)
  let aPre = e.pre
  e.pre = @[]
  var y = e.expr(b, if expected.isNil or expected.kind == tkUnknown: x.typ else: expected)
  let bPre = e.pre
  e.pre = saved
  if x.typ.kind == tkFloat: y = e.coerce(y, tFloat)
  if y.typ.kind == tkFloat: x = e.coerce(x, tFloat)
  let t = if x.typ.isKnown: x.typ else: y.typ
  if aPre.len == 0 and bPre.len == 0 and x.form != fIf and y.form != fIf:
    return ex("if " & c.code & ": " & x.code & " else: " & y.code, t, fIf)
  # a branch needs statements: a variable assigned in each branch
  let v = e.temp("choice")
  let d = e.defaultValue(t)
  e.pre.add "var " & v & (if d.form == fEmptyList: ": " & $concrete(t) else: "") &
            " = " & e.asPayload(d).code
  e.pre.add "if " & c.code & ":"
  for p in aPre: e.pre.add "  " & p
  e.pre.add "  " & v & " = " & x.code
  e.pre.add "else:"
  for p in bPre: e.pre.add "  " & p
  e.pre.add "  " & v & " = " & y.code
  ex(v, t)

proc denseElements(e: Emitter, elems: seq[XLangNode], expected: TType): seq[XLangNode] =
  ## Go `[N]T{a, 5: b}`: the elements at their indices, each gap and the
  ## tail up to N the zero value (nil here; `listLiteral` fills it). The
  ## elements as they are when a key or N is not a constant.
  var keyed = false
  for el in elems:
    if el != nil and el.kind == xnkAsgn: keyed = true
  let size = if expected != nil and expected.size != nil: e.foldInt(expected.size)
             else: none(BiggestInt)
  if not keyed and (size.isNone or size.get <= elems.len): return elems
  var at = 0
  for el in elems:
    var v = el
    if el != nil and el.kind == xnkAsgn:
      let k = e.foldInt(el.asgnLeft)
      if k.isNone or k.get < 0 or k.get > 1_000_000:
        e.note "an array element keyed by a non-constant index not translated"
        return elems
      at = int(k.get)
      v = el.asgnRight
    while result.len <= at: result.add nil
    result[at] = v
    inc at
  if size.isSome:
    while result.len < int(size.get): result.add nil

proc commonInterface(e: Emitter, elems: seq[XLangNode]): TType =
  ## Elements of different classes (Scala's `List(Rect(..), Circle(..))`):
  ## the interface every one of them satisfies, which the list holds; nil
  ## when they are one class, or not all objects, or share none.
  var objs: seq[TypeInfo]
  let saved = e.mark
  for el in elems:
    if el.isNil: return nil
    let ti = e.m.userType(e.expr(el).typ)
    if ti.isNil or ti.kind != tyObject:
      e.rewind saved
      return nil
    if ti notin objs: objs.add ti
  e.rewind saved
  if objs.len < 2: return nil
  for iface in objs[0].ifaces:
    var all = true
    for o in objs[1 .. ^1]:
      if iface notin o.ifaces: all = false
    if all: return named(iface.name)
  nil

proc listLiteral(e: Emitter, elems: seq[XLangNode], expected: TType): Ex =
  var spreads = false
  for el in elems:
    if el != nil and el.isSpread: spreads = true
  if spreads:
    # `[a, ..xs, b]` (C#), `[*xs, b]` (Python): the runs of plain elements
    # and the spread lists, joined in order
    var acc: Ex
    var run: seq[XLangNode]
    var have = false
    proc join(e: Emitter, x: Ex) =
      if not have:
        acc = x
        have = true
      else:
        acc = e.libCall("seqConcat", @[acc, x], if acc.typ.kind == tkSeq: acc.typ else: x.typ)
    for el in elems:
      if el != nil and el.isSpread:
        if run.len > 0:
          e.join(e.listLiteral(run, if have: acc.typ else: expected))
          run = @[]
        let xs = e.expr(el.unaryOperand, if have: acc.typ else: expected)
        e.join(if xs.typ.kind == tkStr: e.asSeq(xs) else: xs)
      else:
        run.add el
    if run.len > 0: e.join(e.listLiteral(run, if have: acc.typ else: expected))
    return acc
  let elems = e.denseElements(elems, expected)
  if elems.len == 0:
    return Ex(code: "[]", typ: if expected != nil and expected.kind == tkSeq: expected
                              else: seqOf(tUnknown), form: fEmptyList)
  var elemT = if expected != nil and expected.kind == tkSeq: expected.elem else: nil
  if elemT.isNil:
    elemT = e.commonInterface(elems)
  var parts: seq[string]
  var t: TType = elemT
  for el in elems:
    var x = if el.isNil: e.defaultValue(if elemT.isNil: tUnknown else: elemT)
            else: e.expr(el, elemT)
    if elemT != nil: x = e.coerce(x, elemT)
    if x.form == fIf: x = e.hoist(x)
    if t.isNil or not t.isKnown: t = x.typ
    parts.add x.code
  e.useImport "seq"
  ex("[" & parts.join(", ") & "]", seqOf(if t.isNil: tUnknown else: t), fAtom)

proc recordLiteral(e: Emitter, elems: seq[XLangNode], expected: TType): Ex =
  ## A tuple as an inline record, `{v0: a, v1: b}`, its fields named by the
  ## record type the place expects (a fn's several results), else `v0`, ...
  var fields: seq[tuple[name: string, typ: TType]]
  var parts: seq[string]
  let fit = expected != nil and expected.kind == tkRecord and
            expected.fields.len == elems.len
  for i, x in elems:
    let want = if fit: expected.fields[i].typ else: nil
    var v = e.expr(x, want)
    if want != nil: v = e.coerce(v, want)
    v = e.asPayload(v)
    let name = if fit: expected.fields[i].name else: "v" & $i
    fields.add (name, if want != nil and want.isKnown: want else: v.typ)
    parts.add name & ": " & v.code
  ex("{" & parts.join(", ") & "}", recordOf(fields), fCall)

# --- Go maps: the `Map` helper type --------------------------------------------

proc mapRead(e: Emitter, m: Ex, key: XLangNode, fn: string, ret: TType): Ex =
  ## `m[k]` (`mapGet`: the zero value when absent), or `v, ok := m[k]`
  ## (`mapLookup`).
  let k = e.coerce(e.expr(key, m.typ.key), m.typ.key)
  e.libCall(fn, @[m, k, e.defaultValue(m.typ.elem)], ret)

proc mapTarget(e: Emitter, lhs: XLangNode): Option[(Ex, Ex)] =
  ## For `m[k]` with `m` a map: the map, as an assignable place, and the key.
  if lhs.kind != xnkIndexExpr or lhs.indexArgs.len != 1: return
  let saved = e.mark
  let m = e.assignTarget(lhs.indexExpr)
  if m.typ.kind != tkMap:
    e.rewind saved
    return
  some((m, e.coerce(e.expr(lhs.indexArgs[0], m.typ.key), m.typ.key)))

proc mapStore(e: Emitter, m, key, value: Ex) =
  ## `m[k] = v`: a Map is a value, so the store is `m = {...} mapSet`.
  let c = e.libCall("mapSet", @[m, key, value], m.typ)
  e.flush()
  e.line m.code & " = " & c.code

proc mapLiteral(e: Emitter, n: XLangNode, expected: TType): Ex =
  var t = if n.mapLiteralType.isSome: e.m.mapType(n.mapLiteralType.get) else: expected
  if t.isNil or t.kind != tkMap: t = mapOf(tUnknown, tUnknown)
  e.useLib "Map"
  if n.entries.len == 0: return e.defaultValue(t)
  var keys, values: seq[string]
  for en in n.entries:
    if en.kind != xnkDictEntry: return e.hole("map entry " & $en.kind, t)
    let k = e.asPayload(e.coerce(e.expr(en.key, t.key), t.key))
    let v = e.asPayload(e.coerce(e.expr(en.value, t.elem), t.elem))
    if not t.key.isKnown: t.key = k.typ
    if not t.elem.isKnown: t.elem = v.typ
    keys.add k.code
    values.add v.code
  ex("{keys: [" & keys.join(", ") & "], values: [" & values.join(", ") & "]} Map", t, fCall)

proc declaredIn(n: XLangNode): HashSet[string] =
  ## Every name a lambda binds itself: parameters and locals.
  var names: HashSet[string]
  walkAll(n, proc(k: XLangNode) =
    case k.kind
    of xnkParameter: names.incl k.paramName
    of xnkVarDecl, xnkLetDecl, xnkConstDecl: names.incl k.declName
    of xnkExternal_Destructure:
      for v in k.extDestructVars: names.incl v
    of xnkForeachStmt:
      walkAll(k.foreachVar, proc(x: XLangNode) =
        if x.kind == xnkIdentifier: names.incl x.identName)
    else: discard)
  names

proc captures(e: Emitter, n: XLangNode): seq[string] =
  ## The locals of the enclosing fn that lambda `n` reads, in first-use order.
  let own = declaredIn(n)
  var captured: seq[string]
  walkAll(n.lambdaBody, proc(k: XLangNode) =
    if k.kind == xnkIdentifier and k.identName notin own and
       e.lookup(k.identName).isSome and k.identName notin captured:
      captured.add k.identName)
  captured

proc inPlaceArg(callee: XLangNode): int
proc heldIn(n: XLangNode): XLangNode =
  ## What `n` is read out of when it is `c.get(k)` (Java's collections): a
  ## change to it is stored back into `c` (`jvPlace`), so `c` is written.
  ## Syntactic, so over-approximate on a user `get`: the safe side.
  result = n
  while result.kind == xnkCallExpr and result.args.len == 1 and
        result.callee.kind == xnkMemberAccessExpr and result.callee.memberName == "get":
    result = result.callee.memberExpr
proc inPlaceTarget(call: XLangNode): XLangNode

proc writesAny(e: Emitter, n: XLangNode, names: seq[string]): bool =
  ## Whether `n` may change any of `names`: assigns to, steps, takes the
  ## address of, or calls a mutating member or an in-place library fn on it.
  var found = false
  proc hit(x: XLangNode) =
    if not x.isNil and rootName(x) in names: found = true
  walkAll(n, proc(k: XLangNode) =
    case k.kind
    of xnkAsgn: hit(k.asgnLeft)
    of xnkBinaryExpr:
      if k.binaryOp in {opAddAssign .. opShiftRightUnsignedAssign, opPowAssign,
                        opConcatAssign, opNullCoalesceAssign}:
        hit(k.binaryLeft)
    of xnkUnaryExpr:
      if k.unaryOp in {opPreIncrement, opPostIncrement, opPreDecrement,
                       opPostDecrement, opAddressOf}:
        hit(k.unaryOperand)
    of xnkRefExpr: hit(k.refExpr)
    of xnkCallExpr:
      if k.callee.kind == xnkMemberAccessExpr and k.callee.memberName in e.mutators:
        hit(k.callee.memberExpr.heldIn)
      if k.inPlaceTarget != nil: hit(k.inPlaceTarget)
    else: discard)
  found

proc lambdaRet(e: Emitter, n: XLangNode, params: seq[ParamInfo], expected: TType): TType =
  ## A lambda's result type: as declared, else as the place it goes wants,
  ## else, for an expression lambda nothing types (Scala's `(x: Int) => x * 2`),
  ## its value's, read with its parameters in scope. Void when nothing says.
  if n.lambdaReturnType.isSome: return e.m.mapType(n.lambdaReturnType.get)
  if expected != nil and expected.kind == tkFn: return expected.elem
  result = tVoid
  let body = n.lambdaBody
  if body.isNil or body.kind in {xnkBlockStmt, xnkAsgn}: return
  for p in params:
    if not p.typ.isKnown: return
  e.pushScope()
  for p in params: discard e.declare(p.src, p.typ)
  let saved = e.mark
  let t = e.expr(body).typ
  e.rewind saved
  e.popScope()
  if t.isKnown: result = t

proc liftLambda(e: Emitter, n: XLangNode, expected: TType, base: string,
                caps: seq[string]): FnInfo =
  ## Lambda `n` as a module-level fn: its own parameters, then one per
  ## captured local (`caps`), which every call passes as it stands then.
  var params = e.m.paramsOf(n.lambdaParams, false)
  if expected != nil and expected.kind == tkFn and expected.fields.len == params.len:
    for i in 0 ..< params.len:
      if not params[i].typ.isKnown: params[i].typ = expected.fields[i].typ
  var names: NameSet
  for p in params: names.incl p.name
  for c in caps:
    let local = e.lookup(c).get
    params.add ParamInfo(src: c, name: names.fresh(valueName(c)), typ: local.typ)
  let ret = e.lambdaRet(n, params, expected)
  var body = n.lambdaBody
  if body != nil and body.kind != xnkBlockStmt:
    # an expression lambda: its value is its result
    body = XLangNode(kind: xnkBlockStmt, blockBody: @[
      if ret.kind == tkVoid: body
      else: XLangNode(kind: xnkReturnStmt, returnExpr: some(body))])
  let nm = (if e.fn != nil: e.fn.name else: "lambda") & base
  result = FnInfo(src: " " & nm, name: e.m.taken.fresh(nm), kind: fkFree,
                  params: params, ret: ret, body: body, node: n)
  e.lifted.add result

proc closureCall(e: Emitter, name: string, args: seq[XLangNode]): Option[Ex] =
  ## A call to a local closure: the lifted fn, its captures passed after the
  ## call's own arguments.
  if name notin e.closures: return
  let (f, caps) = e.closures[name]
  var all = args
  for c in caps: all.add ident(c)
  some(e.callFn(f, all))

proc onlyCalled(body: XLangNode, name: string): bool =
  ## Whether every use of `name` in `body` is as the callee of a call.
  var uses, calls = 0
  walkAll(body, proc(k: XLangNode) =
    if k.kind == xnkIdentifier and k.identName == name: inc uses
    if k.kind == xnkCallExpr and k.callee.kind == xnkIdentifier and
       k.callee.identName == name: inc calls)
  uses == calls

proc localClosure(e: Emitter, n: XLangNode): bool =
  ## `f := func(...) {...}` capturing locals it only reads, and only ever
  ## called: lifted, with its captures as extra parameters (closure
  ## conversion). Each call passes their values as they stand then, which is
  ## what the closure would have read.
  if n.initializer.isNone or n.initializer.get.kind != xnkLambdaExpr: return false
  let lam = n.initializer.get
  let caps = e.captures(lam)
  if caps.len == 0 or e.fn.isNil or e.fn.body.isNil: return false
  if e.writesAny(lam.lambdaBody, caps): return false
  if not onlyCalled(e.fn.body, n.declName): return false
  let f = e.liftLambda(lam, nil, typeName(n.declName), caps)
  e.closures[n.declName] = (f, caps)
  true

proc goSortSlice(e: Emitter, args: seq[XLangNode]): bool =
  ## `sort.Slice(xs, func(i, j int) bool {...})`. The less fn is lifted with
  ## its captures as parameters; it compares elements of the slice as it was
  ## before sorting, so the sort orders a permutation of indices (insertion
  ## sort: stable, which `sort.Slice` allows) and then applies it.
  let lam = args[1].argOf
  if lam.kind != xnkLambdaExpr or lam.lambdaParams.len != 2: return false
  let caps = e.captures(lam)
  if e.writesAny(lam.lambdaBody, caps): return false
  let xs = e.assignTarget(args[0].argOf)
  if xs.typ.kind != tkSeq: return false
  let less = e.liftLambda(lam, e.m.fnSig(@[tInt, tInt], tBool), "Less", caps)
  e.calls(less)
  var capVals: seq[string]
  for i, c in caps:
    capVals.add less.params[2 + i].name & ": " & e.asPayload(e.expr(ident(c))).code
  let order = e.temp("order")
  let a = e.temp("a")
  let b = e.temp("b")
  let before = e.temp("before")
  let t = e.temp("t")
  let n = e.libCall("seqIota", @[ex(e.asReceiver(xs).code & ".len", tInt, fChain)],
                    seqOf(tInt))
  e.flush()
  e.line "var " & order & " = " & n.code
  e.line "var " & a & " = 1"
  e.line "for " & a & " < " & order & ".len:"
  e.line "  var " & b & " = " & a
  e.line "  for " & b & " > 0:"
  e.line "    let " & before & " = {" & (@[less.params[0].name & ": " & order & "[" & b & "]",
                                         less.params[1].name & ": " & order & "[" & b & " - 1]"] &
                                       capVals).join(", ") & "} " & less.name
  e.line "    if not " & before & ":"
  e.line "      break"
  e.line "    let " & t & " = " & order & "[" & b & "]"
  e.line "    " & order & "[" & b & "] = " & order & "[" & b & " - 1]"
  e.line "    " & order & "[" & b & " - 1] = " & t
  e.line "    " & b & " -= 1"
  e.line "  " & a & " += 1"
  let sorted = e.libCall("seqPermute", @[xs, ex(order, seqOf(tInt))], xs.typ)
  e.flush()
  e.line xs.code & " = " & sorted.code
  true

proc lambda(e: Emitter, n: XLangNode, expected: TType): Ex =
  ## A lambda that captures nothing is a fn of its own, lifted to module level
  ## and passed as `:name`. One that captures a local, as a value, has no Tuck
  ## spelling: Tuck has no closures (see `localClosure` and `goSortSlice` for
  ## the uses that need none).
  let captured = e.captures(n)
  if captured.len > 0:
    return e.hole("closure capturing " & captured.join(", "), expected)
  var params = e.m.paramsOf(n.lambdaParams, false)
  if expected != nil and expected.kind == tkFn and expected.fields.len == params.len:
    for i in 0 ..< params.len:
      if not params[i].typ.isKnown: params[i].typ = expected.fields[i].typ
  let ret = e.lambdaRet(n, params, expected)
  var body = n.lambdaBody
  if body != nil and body.kind != xnkBlockStmt:
    # an expression lambda: its value is its result
    body = XLangNode(kind: xnkBlockStmt, blockBody: @[
      if ret.kind == tkVoid: body
      else: XLangNode(kind: xnkReturnStmt, returnExpr: some(body))])
  let base = (if e.fn != nil: e.fn.name else: "lambda") & "Fn"
  let f = FnInfo(src: " " & base, name: e.m.taken.fresh(base), kind: fkFree,
                 params: params, ret: ret, body: body, node: n)
  e.lifted.add f
  e.fnRef(f)

proc sliceExpr(e: Emitter, n: XLangNode, expected: TType): Ex =
  ## `xs[lo:hi]`, `s[lo:hi]`: a copy (Go's slice shares the array; a Tuck
  ## Seq is a value).
  if n.sliceStep.isSome and n.sliceStep.get != nil:
    let st = n.sliceStep.get
    let whole = (n.sliceStart.isNone or n.sliceStart.get.isNil) and
                (n.sliceEnd.isNone or n.sliceEnd.get.isNil)
    if whole and st.kind == xnkUnaryExpr and st.unaryOp == opNegate and
       st.unaryOperand.kind == xnkIntLit and st.unaryOperand.literalValue == "1":
      # `xs[::-1]`: reversed
      let b = e.expr(n.sliceExpr)
      if b.typ.kind == tkStr: return e.libCall("strReverse", @[b], tStr)
      if b.typ.kind == tkSeq: return e.libCall("seqReversed", @[b], b.typ)
    return e.hole("slice with a step", expected)
  var b = e.expr(n.sliceExpr)
  if b.typ.kind notin {tkSeq, tkStr}: return e.hole("slice of " & $b.typ, expected)
  if n.sliceEnd.isNone or n.sliceEnd.get.isNil:
    b = e.asReceiver(b)
    if b.form != fAtom: b = e.hoist(b)
  let lo = if n.sliceStart.isSome and n.sliceStart.get != nil: e.expr(n.sliceStart.get, tInt)
           else: ex("0", tInt)
  let hi = if n.sliceEnd.isSome and n.sliceEnd.get != nil: e.expr(n.sliceEnd.get, tInt)
           else:
             (if b.typ.kind == tkSeq: e.useImport "seq"
              ex(b.code & ".len", tInt, fChain))
  if b.typ.kind == tkSeq:
    e.libCall("seqSlice", @[b, lo, hi], b.typ)
  else:
    e.libCall("strSlice", @[b, lo, hi], tStr)

proc isCharType(n: XLangNode): bool =
  n != nil and n.kind == xnkNamedType and n.typeName in ["char", "Char", "rune"]

proc castExpr(e: Emitter, n: XLangNode): Ex =
  let target = e.m.mapType(n.castType)
  let x = e.expr(n.castExpr, target)
  if not e.charIsInt:
    # a char that is a one-char `str`: `65 as char` is the char with that
    # code, `c as u32` the code of `c`
    if n.castType.isCharType and x.typ.kind == tkInt:
      return e.libCall("strFromRune", @[x], tStr)
    if target.kind == tkInt and x.typ.kind == tkStr:
      return e.charCode(x)
  case target.kind
  of tkInt:
    if x.typ.kind == tkFloat:
      let r = if x.form in {fAtom, fChain}: x else: e.hoist(x)
      result = ex(r.code & " ~int", tInt, fUnary)
    else:
      result = x
  of tkFloat: result = e.coerce(x, tFloat)
  of tkStr: result = e.toStr(x)
  else:
    result = x
    if target.isKnown: result.typ = target

proc assignExpr(e: Emitter, n: XLangNode): Ex =
  ## `a = b` used as a value: the assignment runs first, its target is the
  ## value.
  let target = e.expr(n.asgnLeft)
  let v = e.asPayload(e.coerce(e.expr(n.asgnRight, target.typ), target.typ))
  e.pre.add target.code & " = " & v.code
  target

proc nullCoalesce(e: Emitter, a, b: XLangNode, expected: TType): Ex =
  ## `a ?? b`. With `null` read as a type's zero value, a plain value is
  ## `if a == zero: b else: a` (`a` evaluated once); an object or other
  ## value that Tuck never leaves absent is just `a`.
  let x = e.expr(a, if expected != nil and expected.kind != tkOpt: optOf(expected) else: expected)
  if x.typ.kind == tkOpt:
    # a `T?` (TypeScript's `T | null`, Kotlin's `T?`): its value, else `b`,
    # which is read only when `a` is absent
    let o = e.named(x)
    let t = x.typ.elem
    let res = e.temp("coalesced")
    e.flush()
    e.pre.add "var " & res & " = " & e.asPayload(e.defaultValue(t)).code
    let (inner, vb) = e.nested(proc (): Ex = e.asPayload(e.coerce(e.expr(b, t), t)))
    e.preBlock("if " & o.code & ".ok:", @[res & " = " & o.code & ".value"])
    e.preBlock("else:", inner & @[res & " = " & vb.code])
    return ex(res, t)
  if x.typ.kind notin {tkInt, tkFloat, tkStr, tkBool}:
    e.note "`a ?? b` read as `a`: Tuck values are never absent"
    return x
  var left = a
  if a.kind != xnkIdentifier:
    const key = " coalesced"   # no source name has a space
    let name = e.declare(key, x.typ)
    e.pre.add "let " & name & " = " & e.asPayload(x).code
    left = XLangNode(kind: xnkIdentifier, identName: key)
  let test = XLangNode(kind: xnkBinaryExpr, binaryOp: opEqual, binaryLeft: left,
                       binaryRight: XLangNode(kind: xnkNilLit))
  e.ifExpr(XLangNode(kind: xnkIfStmt, ifCondition: test,
                     ifBody: XLangNode(kind: xnkBlockStmt, blockBody: @[b]),
                     elseBody: some(XLangNode(kind: xnkBlockStmt, blockBody: @[left]))),
           x.typ)

proc propagate(e: Emitter, n: XLangNode): Ex =
  ## Rust's `x?` on an Option, in a fn that returns one: its value, after an
  ## early `return none` when it is absent (which also narrows it).
  let x = e.expr(n.propagated)
  if e.fn != nil and e.fn.writeBack.len > 0:
    return e.hole("`?` in a fn that writes back its parameters", tUnknown)
  let res = e.rsResult(x.typ)
  if res != nil:
    # Rust's `x?` on a Result: Ok's value, or Err returned as the fn's own
    let ret = if e.fn.isNil: nil else: e.rsResult(e.fn.ret)
    let errF = payload(res, "Err")
    let retErrF = if ret.isNil: none(FieldInfo) else: payload(ret, "Err")
    if ret.isNil or errF.isSome != retErrF.isSome or
       (errF.isSome and not sameType(errF.get.typ, retErrF.get.typ)):
      return e.hole("`?` on " & res.name & (if ret.isNil: " outside a fn returning a Result"
                                            else: " converting its error to " & ret.name), tUnknown)
    let o = e.named(x)
    let retErr = ret.variants[ret.findVariant("Err")]
    let early = if errF.isSome:
                  "return {" & retErrF.get.name & ": " & o.code & "." & errF.get.name & "} " &
                    ret.name & "." & retErr.name
                else: "return " & ret.name & "." & retErr.name
    let okF = payload(res, "Ok")
    let okName = res.variants[res.findVariant("Ok")].name
    let errName = res.variants[res.findVariant("Err")].name
    if okF.isNone:
      e.preMatch(o.code, @[(okName, @[]), (errName, @[early])])
      return ex("", tVoid)
    let v = e.temp("value")
    e.pre.add "var " & v & ": " & $concrete(okF.get.typ) & " = " &
              e.asPayload(e.defaultValue(okF.get.typ)).code
    e.preMatch(o.code, @[(okName, @[v & " = " & o.code & "." & okF.get.name]), (errName, @[early])])
    return ex(v, okF.get.typ)
  if x.typ.kind != tkOpt or e.fn.isNil or e.fn.ret.isNil or e.fn.ret.kind != tkOpt:
    return e.hole("`?` on " & $x.typ & (if x.typ.kind == tkOpt: " outside a fn returning an Option"
                                         else: ""), tUnknown)
  let o = e.named(x)
  e.preBlock("if not " & o.code & ".ok:", @["return none"])
  ex(o.code & ".value", x.typ.elem, fChain)

proc expr(e: Emitter, n: XLangNode, expected: TType = nil): Ex =
  if n.isNil: return e.hole("missing expression", expected)
  case n.kind
  of xnkIntLit:
    # a hex float with no point (`0xAp-2`) can be read as an int literal
    let hf = hexFloat(n.literalValue.replace("_", ""))
    if hf.len > 0: return ex(hf, tFloat)
    let v = intLiteral(n.literalValue)
    if expected != nil and expected.kind == tkFloat: ex(v & ".0", tFloat)
    else: ex(v, tInt)
  of xnkFloatLit:
    let asInt = e.goIntConstant(n, expected)
    if asInt.isSome: asInt.get else: ex(floatLiteral(n.literalValue), tFloat)
  of xnkStringLit: ex(tuckString(n.literalValue), tStr)
  of xnkCharLit: e.charLiteral(n.literalValue)
  of xnkBoolLit: ex(if n.boolValue: "true" else: "false", tBool)
  of xnkNilLit, xnkNoneLit:
    if expected != nil and expected.kind == tkOpt: ex("none", expected)
    elif expected != nil and expected.isKnown and
         not (expected.kind == tkNamed and (let ti = e.m.userType(expected);
                                            ti.isNil or ti.kind == tyInterface)):
      e.note "`null` read as the zero value of its type: Tuck values are never absent"
      e.defaultValue(expected)
    else: e.hole("null", expected)
  of xnkExternal_NullCoalesce:
    e.nullCoalesce(n.extNullCoalesceLeft, n.extNullCoalesceRight, expected)
  of xnkIdentifier: e.identifier(n, expected)
  of xnkThisExpr, xnkBaseExpr:
    if e.inMember: ex("self", e.selfType) else: e.hole("this", expected)
  of xnkMemberAccessExpr: e.memberAccess(n, expected)
  of xnkExternal_SafeNavigation:
    e.note "`?.` read as `.`: Tuck objects are values and are never null"
    e.memberAccess(XLangNode(kind: xnkMemberAccessExpr, memberExpr: n.extSafeNavObject,
                             memberName: n.extSafeNavMember), expected)
  of xnkIndexExpr:
    let b = e.expr(n.indexExpr)
    let bti = e.m.userType(b.typ)
    if bti != nil and bti.kind == tyObject:
      # `x[i]` on an object of the program's: its `get` (Kotlin's `operator fun
      # get`, Python's `__getitem__`, C#'s indexer)
      for name in ["get", "__getitem__", "this", "get_Item"]:
        let g = e.pickByTypes(bti.findMethods(name), n.indexArgs)
        if g != nil and g.params.len == n.indexArgs.len:
          return e.callMethod(b, g, n.indexArgs, expected)
    if n.indexArgs.len != 1: return e.hole("multi-index", expected)
    if b.typ.kind == tkMap:
      return e.mapRead(b, n.indexArgs[0], "mapGet", b.typ.elem)
    let i = e.expr(n.indexArgs[0], tInt)
    if b.typ.kind == tkStr:
      e.useImport "str"
      if e.m.sourceLang == "go":
        # Go `s[i]` is the byte at offset i
        return ex("{t: " & e.asPayload(b).code & ", index: " & e.asPayload(i).code &
                  "} byteAt ^int", tByte, fUnary)
      return ex("{s: " & e.asPayload(b).code & ", index: " & e.asPayload(i).code &
                "} charAt", tChar, fCall)
    let elemT = if b.typ.kind == tkSeq: b.typ.elem else: tUnknown
    let idx = if i.form in {fCall, fIf}: e.hoist(i) else: i
    ex(e.asReceiver(b).code & "[" & idx.code & "]", elemT, fChain)
  of xnkCallExpr: e.call(n, expected)
  of xnkPropagateExpr: e.propagate(n)
  of xnkLambdaExpr: e.lambda(n, expected)
  of xnkExternal_Comprehension: e.comprehension(n)
  of xnkSliceExpr: e.sliceExpr(n, expected)
  of xnkBinaryExpr: e.binary(n, expected)
  of xnkUnaryExpr: e.unary(n, expected)
  of xnkIfStmt: e.ifExpr(n, expected)
  of xnkSwitchStmt: e.valueStmt(n, expected)
  of xnkBlockStmt:
    if n.blockBody.len == 1: e.expr(n.blockBody[0], expected) else: e.valueStmt(n, expected)
  of xnkExternal_Ternary:
    e.ifExpr(XLangNode(kind: xnkIfStmt, ifCondition: n.extTernaryCondition,
                       ifBody: n.extTernaryThen, elseBody: some(n.extTernaryElse)), expected)
  of xnkArrayLiteral, xnkSequenceLiteral:
    # a literal that writes its own type (Go `[]string{}`) says what it holds
    let t = if n.collectionType.isSome: e.m.mapType(n.collectionType.get) else: nil
    e.listLiteral(n.elements, if t != nil and t.kind == tkSeq: t else: expected)
  of xnkTupleExpr: e.recordLiteral(n.elements, expected)
  of xnkMapLiteral: e.mapLiteral(n, expected)
  of xnkListExpr: e.listLiteral(n.legacyElements, expected)
  of xnkArrayLit: e.listLiteral(n.legacyArrayElements, expected)
  of xnkImplicitArrayCreation: e.listLiteral(n.implicitArrayElements, expected)
  of xnkCastExpr: e.castExpr(n)
  of xnkTypeAssertion: e.expr(n.assertExpr, expected)
  of xnkRefExpr: e.expr(n.refExpr, expected)
  of xnkCheckedExpr: e.expr(n.checkedExpr, expected)
  of xnkAsgn: e.assignExpr(n)
  of xnkDefaultExpr:
    if n.defaultType.isSome: e.defaultValue(e.m.mapType(n.defaultType.get))
    else: e.defaultValue(expected)
  of xnkArgument: e.expr(n.argValue, expected)
  of xnkExpressionStmt: e.expr(n.exprStmtExpr, expected)
  else:
    e.hole($n.kind, expected)

# =============================================================================
# Statements
# =============================================================================

proc rootName(n: XLangNode): string =
  ## The variable at the bottom of `a.b[i].c`, or "".
  var cur = n
  while cur != nil:
    case cur.kind
    of xnkIdentifier: return cur.identName
    of xnkMemberAccessExpr: cur = cur.memberExpr
    of xnkIndexExpr: cur = cur.indexExpr
    of xnkUnaryExpr:
      if cur.unaryOp in {opDereference, opAddressOf}: cur = cur.unaryOperand
      else: return ""
    of xnkRefExpr: cur = cur.refExpr   # Go `&x`
    else: return ""
  ""

proc unwritable(e: Emitter, target: Ex, lhs: XLangNode): bool =
  ## A write to what is not a place here: a stub standing in for a value
  ## this file does not define, such as a mutable static (Tuck's only module
  ## state is an actor's). Said, and left out: assigning to a call is no Tuck.
  if target.form != fCall: return false
  let what = dottedName(lhs)
  e.note "a write to `" & (if what.len > 0: what else: "a value") & "`, which is no place in Tuck, left out"
  e.flush()
  e.line "# untranslated: write to " & (if what.len > 0: what else: "a value")
  true

proc assignTarget(e: Emitter, lhs: XLangNode): Ex =
  ## An assignable place. A computed property cannot be one; the caller has
  ## already turned `obj.P = v` into a setter call.
  e.expr(lhs)

proc setterFor(e: Emitter, lhs: XLangNode): (Option[Ex], FnInfo) =
  ## `obj.P = v` where P is a computed property with a setter.
  if lhs.kind != xnkMemberAccessExpr and not (lhs.kind == xnkIdentifier and e.inMember):
    return (none(Ex), nil)
  var recv: Ex
  var ti: TypeInfo
  var name: string
  if lhs.kind == xnkIdentifier:
    if e.lookup(lhs.identName).isSome or e.cls.findField(lhs.identName) >= 0:
      return (none(Ex), nil)
    recv = ex("self", e.selfType)
    ti = e.cls
    name = lhs.identName
  else:
    name = lhs.memberName
    if lhs.memberExpr.kind in {xnkThisExpr, xnkBaseExpr} and e.inMember:
      recv = ex("self", e.selfType)
      ti = e.cls
    else:
      if e.isTypeName(lhs.memberExpr) != nil: return (none(Ex), nil)
      let saved = e.mark
      recv = e.expr(lhs.memberExpr)
      ti = e.m.userType(recv.typ)
      if ti.isNil or ti.findField(name) >= 0:
        e.rewind saved
        return (none(Ex), nil)
  if ti.findField(name) >= 0: return (none(Ex), nil)
  let f = pickOverload(ti.findMethods("set" & name), 1)
  if f.isNil: return (none(Ex), nil)
  (some(recv), f)

proc unpack(e: Emitter, targets: seq[XLangNode], rhs: XLangNode)

proc exprStmt(e: Emitter, n: XLangNode)

proc assign(e: Emitter, lhs, rhs: XLangNode) =
  if lhs.isBlank:
    # Go `_ = x`: only a call's effects remain (`_ = p[1]` is a bounds hint)
    if rhs.kind == xnkCallExpr: e.exprStmt(rhs)
    return
  if lhs.kind == xnkTupleExpr:
    e.unpack(lhs.elements, rhs)
    return
  let mt = e.mapTarget(lhs)
  if mt.isSome:
    let (m, k) = mt.get
    let v = e.coerce(e.expr(rhs, m.typ.elem), m.typ.elem)
    e.mapStore(m, k, v)
    return
  let (recv, setter) = e.setterFor(lhs)
  if setter != nil:
    let c = e.callMethod(recv.get, setter, @[rhs])
    e.flush()
    e.line c.code
    return
  # `xs[i].f = v` on a Seq element works; `obj.f = v` on a let is made a var
  let target = e.assignTarget(lhs)
  if e.unwritable(target, lhs): return
  var v = e.coerce(e.expr(rhs, target.typ), target.typ)
  if v.form == fEmptyList: v.form = fAtom
  if lhs.kind == xnkIndexExpr and e.m.sourceLang in ["haxe", "typescript"] and
     target.typ.kind == tkInt and target.typ.name.len > 0:
    # a store into a JavaScript typed array (`Uint8Array`) wraps to its width
    v = e.wrapTo(v, target.typ)
  if lhs.kind == xnkIndexExpr and v.typ.kind == tkStr and v.form in {fAtom, fChain} and
     not v.code.startsWith("\""):
    # `xs[i] = ys[j]`, `xs[i] = t`: Tuck's Nim backend stores a str it reads
    # from elsewhere (an element of `ys`, a local) without a copy, so it is
    # dropped twice: once with its owner, once with `xs` (a Tuck compiler
    # bug). A concatenation is a fresh string.
    v = ex(v.code & " + \"\"", tStr, fBin, 1)
  e.flush()
  e.line target.code & " = " & v.code

proc bindTemp(e: Emitter, x: Ex): XLangNode =
  ## Evaluate `x` once into a temp, and return an identifier that reads it.
  ## The identifier's source name starts with a space, which no source name
  ## does, so it never shadows one.
  let name = e.temp(if x.typ.kind == tkRecord: "results" else: "tmp")
  let key = " " & name
  e.flush()
  if x.form == fEmptyList:
    e.line "let " & name & ": " & $concrete(x.typ) & " = " & x.code
  else:
    e.line "let " & name & " = " & x.code
  e.scopes[^1][key] = Local(name: name, typ: x.typ)
  ident(key)


proc compoundAssign(e: Emitter, n: XLangNode) =
  let op = n.binaryOp
  if e.m.sourceLang == "scala" and op in {opAddAssign, opSubAssign}:
    # a buffer's or set's `+=` adds an element, `-=` removes one
    let saved = e.mark
    let xs = e.assignTarget(n.binaryLeft)
    if xs.typ.kind == tkSeq:
      let v = e.coerce(e.expr(n.binaryRight, xs.typ.elem), xs.typ.elem)
      let fn = if op == opSubAssign: "seqRemove"
               elif xs.typ.name == "set": "seqAddUnique"
               elif xs.typ.name == "sortedset": "seqAddSorted"
               else: ""
      e.useImport "seq"
      let c = if fn.len > 0: e.libCall(fn, @[xs, v], xs.typ)
              else: ex(e.asReceiver(xs).code & ".push {value: " & e.pushValue(v).code & "}", xs.typ, fCall)
      e.flush()
      e.line xs.code & " = " & c.code
      return
    e.rewind saved
  if e.m.sourceLang == "rust":
    # `*m.entry(k).or_insert(v) += x`: m[k], v when absent, updated
    let (mn, kn, dn) = rsEntry(n.binaryLeft)
    if mn != nil:
      let saved = e.mark
      let m = e.assignTarget(mn)
      if m.typ.kind == tkMap:
        let k = e.hoist(e.coerce(e.expr(kn, m.typ.key), m.typ.key))
        let zero = e.coerce(e.expr(dn, m.typ.elem), m.typ.elem)
        let cur = e.libCall("mapGet", @[m, k, zero], m.typ.elem)
        let rhs = e.coerce(e.expr(n.binaryRight, m.typ.elem), m.typ.elem)
        let (sym, prec) = case op
          of opAddAssign: (" + ", 1)
          of opSubAssign: (" - ", 1)
          of opMulAssign: (" * ", 2)
          else: ("", 0)
        if sym.len > 0:
          let v = ex(e.asOperand(cur, prec, false).code & sym & e.asOperand(rhs, prec, true).code,
                     m.typ.elem, fBin, prec)
          e.mapStore(m, k, v)
          return
      e.rewind saved
  if n.binaryLeft.kind == xnkIndexExpr:
    let saved = e.mark
    let b = e.expr(n.binaryLeft.indexExpr)
    e.rewind saved
    if b.typ.kind == tkMap:
      # `m[k] += v` → `m[k] = m[k] + v`, through mapGet and mapSet, the key
      # read once
      var lhs = n.binaryLeft
      let k = lhs.indexArgs[0]
      if k.kind notin {xnkIdentifier, xnkIntLit, xnkStringLit, xnkCharLit, xnkBoolLit}:
        lhs = XLangNode(kind: xnkIndexExpr, indexExpr: lhs.indexExpr,
                        indexArgs: @[e.bindTemp(e.coerce(e.expr(k, b.typ.key), b.typ.key))])
      let baseOp = case op
        of opAddAssign, opConcatAssign: opAdd
        of opSubAssign: opSub
        of opMulAssign: opMul
        of opDivAssign: opDiv
        of opModAssign: opMod
        else: opAdd
      e.assign(lhs, XLangNode(kind: xnkBinaryExpr, binaryOp: baseOp,
                              binaryLeft: lhs, binaryRight: n.binaryRight))
      return
  let saved = e.mark
  let target = e.assignTarget(n.binaryLeft)
  if e.unwritable(target, n.binaryLeft): return
  if e.m.sourceLang == "go" and target.typ.kind == tkInt and target.typ.name.len > 0 and
     op in {opAddAssign, opSubAssign, opMulAssign, opShiftLeftAssign, opDivAssign,
            opModAssign}:
    # `h *= prime` on a uint32 wraps: `h = h * prime`, wrapped (see `binary`)
    let baseOp = case op
      of opAddAssign: opAdd
      of opSubAssign: opSub
      of opMulAssign: opMul
      of opDivAssign: opDiv
      of opModAssign: opMod
      else: opShiftLeft
    if target.typ.wraps(baseOp) or target.typ.u64Op(baseOp).len > 0 or
       (baseOp == opMul and target.typ.intWidth.bits == 32):
      e.rewind saved
      e.assign(n.binaryLeft, XLangNode(kind: xnkBinaryExpr, binaryOp: baseOp,
                                       binaryLeft: n.binaryLeft, binaryRight: n.binaryRight))
      return
  if op == opConcatAssign and target.typ.kind == tkSeq:
    # D's `xs ~= x` and `xs ~= ys`: `xs = xs ~ ...` (see `binary`)
    e.rewind saved
    e.assign(n.binaryLeft, XLangNode(kind: xnkBinaryExpr, binaryOp: opConcat,
                                     binaryLeft: n.binaryLeft, binaryRight: n.binaryRight))
    return
  var r = e.expr(n.binaryRight, target.typ)
  let isF = target.typ.kind == tkFloat
  if isF: r = e.coerce(r, tFloat)
  case op
  of opAddAssign, opSubAssign, opMulAssign:
    if op == opAddAssign and target.typ.kind == tkStr:
      # the operand first: an `if` value is bound to a temp before the line
      let rhs = e.asOperand(e.toStr(r), 1, true)
      e.flush()
      e.line target.code & " = " & target.code & " + " & rhs.code
      return
    let sym = case op
              of opAddAssign: " += "
              of opSubAssign: " -= "
              else: " *= "
    r = e.asPayload(r)
    e.flush()
    e.line target.code & sym & r.code
  of opDivAssign:
    let trueDiv = e.m.sourceLang in ["python", "javascript", "typescript", "nim", "crystal", "haxe"]
    if trueDiv and not isF:
      e.note "`/=` on an int with true-division semantics kept as integer division"
    r = e.asPayload(r)
    e.flush()
    e.line target.code & (if isF: " /f= " else: " /i= ") & r.code
  of opConcatAssign:
    r = e.toStr(r)
    e.flush()
    e.line target.code & " = " & target.code & " + " & e.asOperand(r, 1, true).code
  else:
    # `a op= b` → `a = a op b`
    let baseOp = case op
      of opModAssign: opMod
      of opBitAndAssign: opBitAnd
      of opBitOrAssign: opBitOr
      of opBitXorAssign: opBitXor
      of opShiftLeftAssign: opShiftLeft
      of opShiftRightAssign: opShiftRight
      of opShiftRightUnsignedAssign: opShiftRightUnsigned
      of opPowAssign: opPow
      else: opAdd
    let value = e.binary(XLangNode(kind: xnkBinaryExpr, binaryOp: baseOp,
                                   binaryLeft: n.binaryLeft, binaryRight: n.binaryRight),
                         target.typ)
    e.flush()
    e.line target.code & " = " & value.code

proc localDecl(e: Emitter, n: XLangNode) =
  if e.localClosure(n): return
  var declared = if n.declType.isSome: e.m.mapType(n.declType.get) else: nil
  if (declared.isNil or not declared.isKnown) and n.initializer.isNone and
     n.declName in e.declHints:
    declared = e.declHints[n.declName]
    e.declHints.del n.declName
  var v: Ex
  if n.initializer.isSome:
    v = e.expr(n.initializer.get, declared)
    if declared != nil and declared.isKnown: v = e.coerce(v, declared)
  else:
    v = e.defaultValue(if declared.isNil: tUnknown else: declared)
  var t = if declared != nil and declared.isKnown: declared else: v.typ
  if n.initializer.isSome: t = e.m.withCtorKind(t, n.initializer.get)
  if v.typ.kind == tkVoid:
    e.flush()
    e.line v.code
    v = e.hole("value of a void call", declared)
    t = v.typ
  let mutable = n.kind == xnkVarDecl and n.declName in e.mutated or
                n.kind != xnkVarDecl and n.declName in e.mutated
  let annotate = v.form == fEmptyList or t.kind == tkFn or   # `:f` alone is f's own shape
                 t.kind == tkOpt or   # its value may be a plain T, or `none`
                 (declared != nil and declared.isKnown and not sameType(declared, v.typ))
  let name = e.declare(n.declName, t)
  e.flush()
  e.line (if mutable: "var " else: "let ") & name &
         (if annotate: ": " & $concrete(t) else: "") & " = " & v.code

# --- tuples: several names bound or assigned at once ---------------------------


proc mentions(n: XLangNode, names: HashSet[string]): bool =
  ## Whether `n` reads any of `names` (by source name; over-approximate).
  if n.isNil: return false
  var found = false
  walkAll(n, proc(k: XLangNode) =
    if k.kind == xnkIdentifier and k.identName in names: found = true)
  found


proc fieldsOf(e: Emitter, rhs: XLangNode, count: int): seq[XLangNode] =
  ## The `count` values of a tuple-valued `rhs` (a call returning several
  ## results), each a read of a temp's field; empty when `rhs` is not one.
  let saved = e.mark
  var v: Ex
  if count == 2 and rhs.kind == xnkIndexExpr and rhs.indexArgs.len == 1:
    let m = e.expr(rhs.indexExpr)
    if m.typ.kind == tkMap:
      v = e.mapRead(m, rhs.indexArgs[0], "mapLookup",
                    recordOf(@[(name: "v0", typ: m.typ.elem), (name: "v1", typ: tBool)]))
    else:
      e.rewind saved
  if v.typ.isNil: v = e.expr(rhs)
  let ti = e.m.userType(v.typ)
  if e.m.sourceLang == "kotlin" and ti != nil and ti.kind == tyObject and ti.fields.len >= count:
    # Kotlin's `val (a, b) = obj`: a data class's componentN, its fields in order
    let t = e.bindTemp(v)
    for f in ti.fields[0 ..< count]:
      result.add XLangNode(kind: xnkMemberAccessExpr, memberExpr: t, memberName: f.src)
    return
  if v.typ.kind != tkRecord or v.typ.fields.len != count:
    e.rewind saved
    return
  let t = e.bindTemp(v)
  for f in v.typ.fields:
    result.add XLangNode(kind: xnkMemberAccessExpr, memberExpr: t, memberName: f.name)


proc divmodPair(e: Emitter, rhs: XLangNode): XLangNode =
  ## Python's `divmod(a, b)` as the tuple `(a // b, a % b)`, so a tuple
  ## assignment takes it apart like any other.
  if e.m.sourceLang == "python" and rhs.kind == xnkCallExpr and
     rhs.callee.kind == xnkIdentifier and rhs.callee.identName == "divmod" and
     rhs.args.len == 2:
    let a = rhs.args[0].argOf
    let b = rhs.args[1].argOf
    return XLangNode(kind: xnkTupleExpr, elements: @[
      XLangNode(kind: xnkBinaryExpr, binaryOp: opIntDiv, binaryLeft: a, binaryRight: b),
      XLangNode(kind: xnkBinaryExpr, binaryOp: opMod, binaryLeft: a, binaryRight: b)])
  rhs

proc destructure(e: Emitter, n: XLangNode) =
  ## `q, r := divmod(a, b)` and `a, b := 1, 2`: one declaration per name,
  ## `_` skipped. Every value is read before any name is bound.
  let vars = n.extDestructVars
  let src = e.divmodPair(n.extDestructSource)
  if n.extDestructKind notin ["tuple", "array", ""] or vars.len == 0:
    e.note "destructuring (" & n.extDestructKind & ") not translated"
    e.flush()
    e.line "# untranslated: destructuring"
    return
  var vals: seq[XLangNode]
  if src.kind == xnkTupleExpr and src.elements.len == vars.len:
    vals = src.elements
    if vals.len > 1 and src.mentions(toHashSet(vars)):
      for i in 0 ..< vals.len:
        if vars[i] != "_":
          vals[i] = e.bindTemp(e.expr(vals[i]))
  else:
    vals = e.fieldsOf(src, vars.len)
    if vals.len == 0:
      e.note "destructuring of a value that is not a tuple of " & $vars.len & " not translated"
      for v in vars:
        if v != "_":
          let h = e.hole("destructuring", tUnknown)
          let name = e.declare(v, h.typ)
          e.flush()
          e.line (if v in e.mutated: "var " else: "let ") & name & " = " & h.code
      return
  for i, v in vars:
    if v == "_":
      if src.kind == xnkTupleExpr and vals[i].kind != xnkIdentifier: e.exprStmt(vals[i])
      continue
    e.localDecl(XLangNode(kind: xnkVarDecl, declName: v, initializer: some(vals[i])))

proc unpack(e: Emitter, targets: seq[XLangNode], rhs: XLangNode) =
  ## `a, b = b, a` and `x, err = f()`: every value is read before any target
  ## is written, as the source evaluates them.
  let rhs = e.divmodPair(rhs)
  var vals: seq[XLangNode]
  if rhs.kind == xnkTupleExpr and rhs.elements.len == targets.len:
    vals = rhs.elements
    var written: HashSet[string]
    for t in targets:
      let r = rootName(t)
      if r.len > 0 and r != "_": written.incl r
    if vals.len > 1 and rhs.mentions(written):
      for i in 0 ..< vals.len:
        if not targets[i].isBlank:
          vals[i] = e.bindTemp(e.expr(vals[i]))
  else:
    vals = e.fieldsOf(rhs, targets.len)
    if vals.len == 0:
      e.note "tuple assignment from a value that is not a tuple of " & $targets.len &
             " not translated"
      e.flush()
      e.line "# untranslated: tuple assignment"
      return
  for i, t in targets:
    if t.isBlank:
      if rhs.kind == xnkTupleExpr and vals[i].kind != xnkIdentifier: e.exprStmt(vals[i])
    elif t.kind == xnkIdentifier and e.lookup(t.identName).isNone and
         not (e.inMember and e.cls.findField(t.identName) >= 0) and
         t.identName notin e.m.consts and e.m.sourceLang in ["scala", "kotlin", "nim"]:
      # a destructuring declaration (`val (a, b) = f()`): each name a new local
      e.localDecl(XLangNode(kind: xnkVarDecl, declName: t.identName, initializer: some(vals[i])))
    else:
      e.assign(t, vals[i])

proc exprStmt(e: Emitter, n: XLangNode) =
  ## An expression evaluated for its effect.
  case n.kind
  of xnkUnaryExpr:
    if n.unaryOp in {opPreIncrement, opPostIncrement, opPreDecrement, opPostDecrement}:
      if n.unaryOperand.kind == xnkIndexExpr:
        let saved = e.mark
        let b = e.expr(n.unaryOperand.indexExpr)
        e.rewind saved
        if b.typ.kind == tkMap:
          e.compoundAssign(XLangNode(kind: xnkBinaryExpr,
            binaryOp: if n.unaryOp in {opPreIncrement, opPostIncrement}: opAddAssign
                      else: opSubAssign,
            binaryLeft: n.unaryOperand,
            binaryRight: XLangNode(kind: xnkIntLit, literalValue: "1")))
          return
      let saved = e.mark
      let x = e.assignTarget(n.unaryOperand)
      if e.unwritable(x, n.unaryOperand): return
      if e.m.sourceLang == "go" and x.typ.kind == tkInt and
         (x.typ.wraps(opAdd) or x.typ.u64Op(opAdd).len > 0):
        # `b++` on a byte wraps at 256
        e.rewind saved
        e.compoundAssign(XLangNode(kind: xnkBinaryExpr,
          binaryOp: if n.unaryOp in {opPreIncrement, opPostIncrement}: opAddAssign
                    else: opSubAssign,
          binaryLeft: n.unaryOperand,
          binaryRight: XLangNode(kind: xnkIntLit, literalValue: "1")))
        return
      e.flush()
      e.line x.code & (if n.unaryOp in {opPreIncrement, opPostIncrement}: " += 1" else: " -= 1")
      return
  of xnkBinaryExpr:
    if n.binaryOp in {opAddAssign .. opShiftRightUnsignedAssign, opPowAssign,
                      opConcatAssign, opNullCoalesceAssign}:
      e.compoundAssign(n)
      return
    if n.binaryOp == opShiftLeft and e.m.sourceLang == "crystal":
      # an array's `xs << v` appends to it
      let saved = e.mark
      let xs = e.assignTarget(n.binaryLeft)
      if xs.typ.kind == tkSeq and not e.unwritable(xs, n.binaryLeft):
        let v = e.pushValue(e.coerce(e.expr(n.binaryRight, xs.typ.elem), xs.typ.elem))
        e.useImport "seq"
        e.flush()
        e.line xs.code & " = " & xs.code & ".push {value: " & v.code & "}"
        return
      e.rewind saved
  of xnkCallExpr:
    let c = n.callee
    if c.kind == xnkIdentifier and c.identName == "discard" and n.args.len == 0:
      return   # a lowered `pass`
    # list append: `xs.add(v)` → `xs = xs.push {v}`
    # (not a Java Deque's `push`, which adds at the start, nor a receiver
    # read out of a collection, which is stored back: compat's, storeBack)
    if c.kind == xnkMemberAccessExpr and c.memberName in SeqAppendNames and n.args.len == 1 and
       not (e.m.sourceLang == "java" and c.memberName == "push") and
       c.memberExpr.kind != xnkCallExpr:
      let saved = e.mark
      let recv = e.expr(c.memberExpr)
      if recv.typ.kind != tkSeq or recv.typ.name in ["set", "sortedset"] or
         (recv.typ.name == "hxlist" and c.memberName == "push"):
        # not a list (a haxe.ds.List's `push` adds at the start): the call
        # below reads the receiver again
        e.rewind saved
      else:
        e.useImport "seq"
        let v = e.pushValue(e.coerce(e.expr(n.args[0].argOf, recv.typ.elem), recv.typ.elem))
        e.flush()
        e.line recv.code & " = " & recv.code & ".push {value: " & v.code & "}"
        return
    let x = e.call(n, nil, isStmt = true)
    e.flush()
    if x.code.len == 0: return   # already written as statements
    if x.typ.kind in {tkVoid}:
      e.line x.code
    elif x.form in {fCall, fChain}:
      e.line x.code & " discard"
    else:
      e.line "let " & e.temp("unused") & " = " & x.code
    return
  of xnkAsgn:
    e.assign(n.asgnLeft, n.asgnRight)
    return
  else: discard
  let x = e.expr(n)
  e.flush()
  if x.form in {fCall}: e.line x.code & (if x.typ.kind == tkVoid: "" else: " discard")
  elif x.form != fAtom or x.code.len > 0:
    e.line "let " & e.temp("unused") & " = " & x.code

proc ifStmt(e: Emitter, n: XLangNode) =
  let c = e.condOf(n.ifCondition)
  e.flush()
  e.line "if " & c.code & ":"
  e.emitBlock(n.ifBody)
  var open = 0   # extra indentation from an `elif` that needed statements
  for (cond, body) in n.elifBranches:
    let saved = e.pre
    e.pre = @[]
    let cc = e.condOf(cond)
    let cPre = e.pre
    e.pre = saved
    if cPre.len == 0:
      e.line "elif " & cc.code & ":"
    else:
      # the condition's statements run only when the earlier ones failed
      e.line "else:"
      e.ind += 2
      inc open
      for p in cPre: e.line p
      e.line "if " & cc.code & ":"
    e.emitBlock(body)
  if n.elseBody.isSome:
    e.line "else:"
    e.emitBlock(n.elseBody.get)
  e.ind -= 2 * open

proc whileStmt(e: Emitter, n: XLangNode) =
  let saved = e.pre
  e.pre = @[]
  let c = e.condOf(n.whileCondition)
  let cPre = e.pre
  e.pre = saved
  e.flush()
  inc e.loopDepth
  if cPre.len == 0:
    if c.code == "true":
      e.line "loop:"
    else:
      e.line "for " & c.code & ":"
    e.emitBlock(n.whileBody)
  else:
    # the condition needs statements: they run on every iteration
    e.line "loop:"
    e.ind += 2
    for p in cPre: e.line p
    e.line "if not (" & c.code & "):"
    e.line "  break"
    e.ind -= 2
    e.emitBlock(n.whileBody)
  dec e.loopDepth

proc rangeString(e: Emitter, n: XLangNode, src: Ex) =
  ## Go's `for i, r := range s`: `i` the byte offset, `r` the code point.
  ## The scope is pushed by the caller.
  let it = e.libCall("strRunes", @[src], seqOf(tUnknown))
  e.flush()
  var names: seq[(string, string)]   # (source name, field)
  let v = n.foreachVar
  if v.kind == xnkTupleExpr:
    if v.elements.len >= 1 and not v.elements[0].isBlank:
      names.add (v.elements[0].identName, "runeAt")
    if v.elements.len >= 2 and not v.elements[1].isBlank:
      names.add (v.elements[1].identName, "runeCode")
  elif v.kind == xnkIdentifier and not v.isBlank:
    names.add (v.identName, "runeAt")
  let item = e.temp("rune")
  e.line "for " & item & " in " & it.code & ":"
  e.ind += 2
  for (srcName, field) in names:
    let name = e.declare(srcName, tInt)
    e.line (if srcName in e.mutated: "var " else: "let ") & name & " = " & item & "." & field
  e.ind -= 2
  inc e.loopDepth
  e.emitBlock(n.foreachBody)
  dec e.loopDepth
  e.popScope()

proc rangeMap(e: Emitter, n: XLangNode, src: Ex) =
  ## `for k, v := range m`: over the keys, in insertion order, reading each
  ## value by position. The scope is pushed by the caller.
  e.useImport "seq"
  let m = if src.form == fAtom: src else: e.hoist(src)
  e.flush()
  let v = n.foreachVar
  var kName, vName = ""
  var vParts: seq[XLangNode]   # `$k => [$a, $b]` (PHP): the value taken apart
  if v.kind == xnkTupleExpr:
    if v.elements.len >= 1 and v.elements[0].kind == xnkIdentifier and
       not v.elements[0].isBlank: kName = v.elements[0].identName
    if v.elements.len >= 2:
      let w = v.elements[1]
      if w.kind == xnkIdentifier and not w.isBlank: vName = w.identName
      elif w.kind == xnkTupleExpr:
        vName = " value"
        vParts = w.elements
  elif v.kind == xnkIdentifier and not v.isBlank:
    kName = v.identName
  let pos = e.temp("pos")
  let key = if kName.len > 0: e.declare(kName, m.typ.key) else: "_"
  e.line "for " & pos & ", " & key & " in " & m.code & ".keys:"
  if vName.len > 0:
    e.ind += 2
    let name = if vParts.len > 0: e.temp("value") else: e.declare(vName, m.typ.elem)
    e.line (if vName in e.mutated: "var " else: "let ") & name & " = " & m.code &
           ".values[" & pos & "]"
    let el = m.typ.elem
    for i, part in vParts:
      if part.kind != xnkIdentifier or part.isBlank: continue
      if el != nil and el.kind == tkRecord and i < el.fields.len:
        let local = e.declare(part.identName, el.fields[i].typ)
        e.line "let " & local & " = " & name & "." & el.fields[i].name
      else:
        let local = e.declare(part.identName, if el != nil and el.kind == tkSeq: el.elem else: tUnknown)
        e.line "let " & local & " = " & name & "[" & $i & "]"
    e.ind -= 2
  inc e.loopDepth
  e.emitBlock(n.foreachBody)
  dec e.loopDepth
  e.popScope()

proc foreachStmt(e: Emitter, n: XLangNode) =
  var iter = n.foreachIter
  # Python `range(...)` and similar
  if iter.kind == xnkCallExpr and iter.callee.kind == xnkIdentifier and
     iter.callee.identName == "range" and iter.args.len in 1..2:
    let lo = if iter.args.len == 2: iter.args[0].argOf
             else: XLangNode(kind: xnkIntLit, literalValue: "0")
    let hi = iter.args[^1].argOf
    iter = XLangNode(kind: xnkBinaryExpr, binaryOp: opRange, binaryLeft: lo,
                     binaryRight: XLangNode(kind: xnkBinaryExpr, binaryOp: opSub,
                       binaryLeft: hi, binaryRight: XLangNode(kind: xnkIntLit, literalValue: "1")))
  let pairVars = n.foreachVar.kind == xnkTupleExpr and n.foreachVar.elements.len == 2
  if e.m.sourceLang == "python" and iter.kind == xnkCallExpr:
    let c = iter.callee
    if pairVars and c.kind == xnkIdentifier and c.identName == "enumerate" and
       iter.args.len == 1:
      # `for i, x in enumerate(xs)`: Tuck's `for i, x in xs`
      iter = iter.args[0].argOf
    elif pairVars and c.kind == xnkMemberAccessExpr and c.memberName == "items" and
         iter.args.len == 0:
      iter = c.memberExpr   # `for k, v in d.items()`: a dict's pairs
    elif c.kind == xnkMemberAccessExpr and c.memberName == "keys" and iter.args.len == 0:
      iter = c.memberExpr   # a dict iterates its keys
  # a call the file cannot see (a stub) is iterated: it returns a list
  var it = e.expr(iter, if iter.kind == xnkCallExpr: seqOf(tUnknown) else: nil)
  if e.m.sourceLang == "python":
    if it.typ.kind == tkStr: it = e.asSeq(it)   # a str iterates its characters
    if it.typ.kind == tkMap and not pairVars: it = e.asSeq(it)
  let src = e.asCondition(it)
  e.flush()
  e.pushScope()
  var elemT = if it.typ.kind == tkSeq: it.typ.elem else: tUnknown
  if it.typ.kind == tkStr: elemT = tStr
  if it.typ.kind == tkStr and e.m.sourceLang == "go":
    e.rangeString(n, src)
    return
  if it.typ.kind == tkMap:
    e.rangeMap(n, src)
    return
  var head: string
  case n.foreachVar.kind
  of xnkIdentifier:
    head = e.declare(n.foreachVar.identName, elemT)
  of xnkVarDecl, xnkLetDecl:
    head = e.declare(n.foreachVar.declName, elemT)
  of xnkTupleExpr:
    let vs = n.foreachVar.elements
    let destructure = (e.m.sourceLang != "go" and elemT.kind == tkRecord and
                       elemT.fields.len == vs.len and (vs.len != 2 or it.typ.kind != tkMap)) or
                      vs.len > 2   # a Tuck `for` names one or two, never three
    if destructure:
      # `for (a, b, c) in xs` (Rust, Python, TypeScript...): each element taken
      # apart, its fields in order
      let item = e.temp("item")
      e.useImport "seq"
      e.line "for " & item & " in " & src.code & ":"
      inc e.loopDepth
      e.ind += 2
      for i, v in vs:
        if v.isBlank: continue
        let vn = if v.kind == xnkIdentifier: v.identName else: "item" & $i
        # a tuple's fields are v0, v1...; an element whose type is not known
        # is read as one
        let (fname, ftyp) = if elemT.kind == tkRecord and i < elemT.fields.len:
                              (elemT.fields[i].name, elemT.fields[i].typ)
                            else: ("v" & $i, tUnknown)
        let local = e.declare(vn, ftyp)
        e.line "let " & local & " = " & item & "." & fname
      e.ind -= 2
      e.emitBlock(n.foreachBody)
      dec e.loopDepth
      e.popScope()
      return
    # Go's `for i, v := range xs`, either side possibly `_`
    if vs.len == 2 and vs[0].isBlank:
      head = e.declare(if vs[1].isBlank: "item" else: vs[1].identName, elemT)
    else:
      var names: seq[string]
      for i, v in vs:
        if v.isBlank and i > 0:
          names.add "_"   # Tuck's wildcard binds nothing
          continue
        let vn = if v.kind == xnkIdentifier and not v.isBlank: v.identName
                 else: "item" & $i
        names.add e.declare(vn, if i == 0 and vs.len == 2: tInt else: elemT)
      head = names.join(", ")
  else:
    head = e.declare("item", elemT)
  if it.typ.kind == tkSeq: e.useImport "seq"
  e.line "for " & head & " in " & src.code & ":"
  inc e.loopDepth
  e.emitBlock(n.foreachBody)
  dec e.loopDepth
  e.popScope()

proc comprehension(e: Emitter, n: XLangNode): Ex =
  ## `[f(x) for x in xs if p(x)]`, and the set, dict and generator forms: a
  ## list (a dict) built by a loop. Its type is what the loop puts in it, so
  ## the declaration is written first and its type filled in after.
  let isMap = n.extCompExpr.kind == xnkDictEntry
  let name = e.temp(if isMap: "dict" else: "items")
  e.flush()
  let at = e.lines.len
  e.line ""   # the declaration, once its type is known
  e.comps.add Comp(name: name, isMap: isMap, key: tUnknown, elem: tUnknown)
  var body = XLangNode(kind: xnkCallExpr, callee: ident(CompPush))
  if isMap:
    body.args = @[n.extCompExpr.key, n.extCompExpr.value]
  else:
    body.args = @[n.extCompExpr]
  var test: XLangNode = nil
  for c in n.extCompIf:
    test = if test.isNil: c
           else: XLangNode(kind: xnkBinaryExpr, binaryOp: opLogicalAnd,
                           binaryLeft: test, binaryRight: c)
  if test != nil:
    body = XLangNode(kind: xnkIfStmt, ifCondition: test,
                     ifBody: XLangNode(kind: xnkBlockStmt, blockBody: @[body]))
  for i in countdown(n.extCompFors.high, 0):
    let f = n.extCompFors[i]
    let v = if f.vars.len == 1: f.vars[0] else: XLangNode(kind: xnkTupleExpr, elements: f.vars)
    body = XLangNode(kind: xnkForeachStmt, foreachVar: v, foreachIter: f.iter,
                     foreachBody: XLangNode(kind: xnkBlockStmt, blockBody: @[body]))
  e.stmt(body)
  let c = e.comps.pop()
  let t = if isMap: mapOf(c.key, c.elem) else: seqOf(c.elem)
  if isMap: e.useLib "Map"
  let init = if isMap: "{keys: [], values: []} Map" else: "[]"
  e.lines[at] = spaces(e.ind) & "var " & name & ": " & $concrete(t) & " = " & init
  e.scopes[^1][" " & name] = Local(name: name, typ: t)
  ex(name, t)

proc isTerminator(n: XLangNode): bool =
  if n.isNil: return false
  case n.kind
  of xnkBreakStmt, xnkReturnStmt, xnkThrowStmt, xnkContinueStmt, xnkGotoStmt: true
  of xnkBlockStmt: n.blockBody.len > 0 and n.blockBody[^1].isTerminator
  else: false

proc withoutTrailingBreak(n: XLangNode): XLangNode =
  if n.isNil: return XLangNode(kind: xnkBlockStmt)
  if n.kind == xnkBreakStmt: return XLangNode(kind: xnkBlockStmt)
  if n.kind != xnkBlockStmt: return n
  var body = n.blockBody
  if body.len > 0 and body[^1].isNil:
    discard
  elif body.len > 0 and body[^1].kind == xnkBreakStmt and body[^1].label.isNone:
    body.setLen body.len - 1
  elif body.len > 0 and body[^1].kind == xnkBlockStmt:
    body[^1] = withoutTrailingBreak(body[^1])
  XLangNode(kind: xnkBlockStmt, blockBody: body)

proc leavesSwitch(n: XLangNode, kind: XLangNodeKind): bool =
  ## Does `n` hold a `kind` (`break` or `continue`) that targets the switch's
  ## level, not a loop nested inside the arm? (A nested switch still passes a
  ## `continue` through to the enclosing loop, but owns its own `break`s.)
  if n.isNil: return false
  case n.kind
  of xnkBreakStmt, xnkContinueStmt: n.kind == kind
  of xnkWhileStmt, xnkForeachStmt, xnkDoWhileStmt, xnkExternal_ForStmt,
     xnkExternal_DoWhile: false
  of xnkSwitchStmt:
    if kind == xnkBreakStmt: return false
    for c in n.switchCases:
      let b = if c.kind == xnkCaseClause: c.caseBody
              elif c.kind == xnkDefaultClause: c.defaultBody
              else: nil
      if leavesSwitch(b, kind): return true
    false
  of xnkExternal_GoTaglessSwitch:
    if kind == xnkBreakStmt: return false
    for c in n.extGoTaglessSwitchCases:
      let b = if c.kind == xnkCaseClause: c.caseBody
              elif c.kind == xnkDefaultClause: c.defaultBody
              else: nil
      if leavesSwitch(b, kind): return true
    false
  of xnkExternal_GoTypeSwitch:
    if kind == xnkBreakStmt: return false
    for c in n.extGoTypeSwitchCases:
      if c.kind == xnkExternal_GoTypeCase and leavesSwitch(c.extTypeCaseBody, kind): return true
    false
  of xnkBlockStmt:
    for s in n.blockBody:
      if leavesSwitch(s, kind): return true
    false
  of xnkIfStmt:
    if leavesSwitch(n.ifBody, kind): return true
    for (_, b) in n.elifBranches:
      if leavesSwitch(b, kind): return true
    n.elseBody.isSome and leavesSwitch(n.elseBody.get, kind)
  else: false

proc hasBreak(n: XLangNode): bool = leavesSwitch(n, xnkBreakStmt)

proc appendBody(a, b: XLangNode): XLangNode =
  result = XLangNode(kind: xnkBlockStmt)
  for x in [a, b]:
    if x.isNil: continue
    if x.kind == xnkBlockStmt: result.blockBody.add x.blockBody
    else: result.blockBody.add x

proc casePattern(e: Emitter, v: XLangNode, subjT: TType): Option[string] =
  ## A `match` arm pattern for a case label: an int or string literal, or an
  ## enum variant. Anything else needs an if-chain.
  ## A negative number is not a Tuck pattern (tuck#249), so a label like
  ## `-1` needs the if-chain too.
  case v.kind
  of xnkIntLit:
    let lit = intLiteral(v.literalValue)
    if lit.startsWith("-"): none(string) else: some(lit)
  of xnkStringLit: some(tuckString(v.literalValue))
  of xnkCharLit:
    let c = e.charLiteral(v.literalValue).code
    if c.startsWith("-"): none(string) else: some(c)
  of xnkMemberAccessExpr, xnkIdentifier:
    let ti = e.m.userType(subjT)
    if ti.isNil or ti.kind != tyEnum: return none(string)
    let name = if v.kind == xnkIdentifier: v.identName else: v.memberName
    for (s, tn) in ti.enumMembers:
      if s == name: return some(tn)
    none(string)
  else: none(string)

proc armBody(e: Emitter, body: XLangNode): XLangNode =
  ## A switch arm's body, its closing `break` dropped. A `break` left inside
  ## (`if done: break`) leaves the switch, which a Tuck arm cannot say: the
  ## body runs inside a `loop:` that ends after one pass, so the `break` means
  ## what it meant. A `continue` in the same arm would then restart that
  ## `loop:` instead of the enclosing one, so that case is reported instead.
  let b = withoutTrailingBreak(body)
  if not hasBreak(b): return b
  if leavesSwitch(b, xnkContinueStmt):
    e.note "`break` and `continue` in one switch arm: the `break` leaves the enclosing loop"
    return b
  XLangNode(kind: xnkWhileStmt, whileCondition: XLangNode(kind: xnkBoolLit, boolValue: true),
            whileBody: appendBody(b, XLangNode(kind: xnkBreakStmt)))

type SwitchArm = tuple[values: seq[XLangNode], body: XLangNode, isDefault: bool]

proc switchArms(e: Emitter, cases: seq[XLangNode]): seq[SwitchArm] =
  ## One arm per non-empty clause. Empty clauses lend their values to the next
  ## body. A clause falls through into the next one when the parser marked it
  ## (`caseFallthrough`: Go's `fallthrough`, C's open case) or, for a C-family
  ## source, when its body does not end in a jump; its body then runs the
  ## following bodies too, up to one that does not fall through.
  type Clause = tuple[values: seq[XLangNode], body: XLangNode, isDefault, falls: bool]
  let openFalls = e.m.sourceLang in ["java", "javascript", "typescript", "c", "cpp"]
  var clauses: seq[Clause]
  for c in cases:
    case c.kind
    of xnkCaseClause:
      clauses.add (c.caseValues, c.caseBody, false,
                   c.caseFallthrough or (openFalls and not c.caseBody.isTerminator))
    of xnkDefaultClause:
      clauses.add (newSeq[XLangNode](), c.defaultBody, true,
                   openFalls and not c.defaultBody.isTerminator)
    else: discard
  proc isEmpty(b: XLangNode): bool =
    b.isNil or (b.kind == xnkBlockStmt and b.blockBody.len == 0)
  # stacked labels (`case 0: case 6:`) share the next body, except in Go,
  # where an empty case is a case that does nothing
  let stacks = e.m.sourceLang != "go"
  var pendingValues: seq[XLangNode]
  for i, c in clauses:
    pendingValues.add c.values
    if c.body.isEmpty and not c.isDefault and i + 1 < clauses.len and
       (stacks or c.falls): continue
    var body = c.body
    var j = i
    while clauses[j].falls and j + 1 < clauses.len:
      inc j
      body = appendBody(body, clauses[j].body)
    result.add (pendingValues, body, c.isDefault)
    pendingValues = @[]

proc ifChain(e: Emitter, arms: seq[SwitchArm], cond: proc (v: XLangNode): XLangNode) =
  ## The arms as an if-chain, `cond` giving each label's test. Built as an
  ## `xnkIfStmt` so `ifStmt` hoists a test that needs statements. Labels on
  ## `default` change nothing: whatever no other arm takes reaches `else`.
  var n = XLangNode(kind: xnkIfStmt)
  var started = false
  var defaultBody: XLangNode = nil
  for a in arms:
    if a.isDefault:
      defaultBody = a.body
      continue
    var c: XLangNode = nil
    for v in a.values:
      let t = cond(v)
      c = if c.isNil: t
          else: XLangNode(kind: xnkBinaryExpr, binaryOp: opLogicalOr, binaryLeft: c, binaryRight: t)
    if c.isNil: continue
    if not started:
      n.ifCondition = c
      n.ifBody = e.armBody(a.body)
      started = true
    else:
      n.elifBranches.add (c, e.armBody(a.body))
  if defaultBody != nil:
    if not started:
      e.emitStmts(e.armBody(defaultBody))
      return
    n.elseBody = some(e.armBody(defaultBody))
  if started: e.ifStmt(n)

proc switchStmt(e: Emitter, n: XLangNode) =
  let subj0 = e.expr(n.switchExpr)
  let arms = e.switchArms(n.switchCases)
  var canMatch = subj0.typ.kind in {tkInt, tkStr} or
                 (subj0.typ.kind == tkNamed and e.m.userType(subj0.typ) != nil and
                  e.m.userType(subj0.typ).kind == tyEnum)
  var patterns: seq[seq[string]]
  for a in arms:
    var ps: seq[string]
    for v in a.values:
      let p = e.casePattern(v, subj0.typ)
      if p.isNone: canMatch = false
      else: ps.add p.get
    patterns.add ps
  let subj = e.asPayload(subj0)
  e.flush()
  if canMatch:
    e.line "match " & subj.code & ":"
    e.ind += 2
    var hasDefault = false
    var covered: HashSet[string]
    for i, a in arms:
      let body = e.armBody(a.body)
      for p in patterns[i]:
        if p in covered: continue
        covered.incl p
        e.line p & ":"
        e.emitBlock(body)
      if a.isDefault:
        hasDefault = true
        e.line "_:"
        e.emitBlock(body)
    let ti = e.m.userType(subj0.typ)
    let exhaustive = ti != nil and ti.kind == tyEnum and covered.len == ti.enumMembers.len
    if not hasDefault and not exhaustive:
      e.line "_:"
      e.line "  discard"
    e.ind -= 2
    return
  # an if-chain over `subject == label`; a subject that is not a plain name
  # is evaluated once, into a local
  var subjNode = n.switchExpr
  if n.switchExpr.kind != xnkIdentifier:
    const key = " switch subject"   # no source name has a space
    let name = e.declare(key, subj.typ)
    e.line "let " & name & " = " & subj.code
    subjNode = XLangNode(kind: xnkIdentifier, identName: key)
  e.ifChain(arms, proc (v: XLangNode): XLangNode =
    XLangNode(kind: xnkBinaryExpr, binaryOp: opEqual, binaryLeft: subjNode, binaryRight: v))

proc bindLocal(e: Emitter, src: string, v: Ex)
proc armScope(e: Emitter, bindings: proc (), body: XLangNode)

proc hasReturn(n: XLangNode): bool =
  if n.isNil: return false
  var found = false
  walkAll(n, proc (k: XLangNode) =
    if k.kind == xnkReturnStmt: found = true)
  found

proc goDefer(e: Emitter, n: XLangNode) =
  ## Go's `defer f(a, b)`: Tuck's `defer:` block, when the `defer` is in the
  ## fn's own block (Tuck's runs when its block ends, Go's when the fn
  ## returns: the same only there; both after the result is taken, last
  ## first). Go reads `f`'s arguments at the `defer`, so each is bound then.
  ## `defer func() { ... }()` is its body, which reads the fn's locals when it
  ## runs, as Go's closure does.
  let c = n.extGoDeferCall
  if e.ind != 0:
    e.note "`defer` inside a block: Tuck's runs when the block ends, Go's when the fn returns"
    e.flush()
    e.line "# untranslated: defer inside a block"
    return
  if c.isNil or c.kind != xnkCallExpr:
    e.note "`defer` of something other than a call"
    e.line "# untranslated: defer"
    return
  if c.callee.kind == xnkLambdaExpr:
    let lam = c.callee
    if lam.lambdaParams.len > 0 or c.args.len > 0 or lam.lambdaBody.hasReturn:
      e.note "`defer func(...)` with parameters or a `return` not translated"
      e.flush()
      e.line "# untranslated: defer of a closure"
      return
    e.flush()
    e.line "defer:"
    e.emitBlock(lam.lambdaBody)
    return
  var call = XLangNode(kind: xnkCallExpr, callee: c.callee, isConstructor: c.isConstructor)
  for a in c.args:
    let v = a.argOf
    if v.kind in {xnkIntLit, xnkFloatLit, xnkStringLit, xnkCharLit, xnkBoolLit, xnkNilLit}:
      call.args.add a
    else:
      call.args.add e.bindTemp(e.expr(v))
  e.flush()
  e.line "defer:"
  e.ind += 2
  e.exprStmt(call)
  e.flush()
  e.ind -= 2

proc typeSwitchStmt(e: Emitter, n: XLangNode) =
  ## Go's `switch v := x.(type)` over a user interface: Tuck's `match x:` with
  ## an arm per object (`| Circle v ->`), which is all Tuck can ask an
  ## interface value. A case listing several types binds `v` as the
  ## interface, its body written once per object. A type that no object of
  ## this file is (`int`, `nil`: a Tuck value is never nil) can never be held,
  ## so its case is left out.
  let subj0 = e.expr(n.extGoTypeSwitchExpr)
  let iface = e.m.userType(subj0.typ)
  if iface.isNil or iface.kind != tyInterface:
    e.note "type switch over " & $subj0.typ & ": Tuck can ask only an interface value which object it holds"
    e.flush()
    e.line "# untranslated: type switch"
    return
  var satisfiers: seq[TypeInfo]
  for ti in e.m.types.values:
    if ti.kind == tyObject and iface in ti.ifaces: satisfiers.add ti
  let subj = e.named(subj0)
  e.flush()
  let bindSrc = n.extGoTypeSwitchBind
  var covered: HashSet[string]
  var hasDefault = false
  var arms: seq[(string, TType, XLangNode)]   # label, the bound name's type, body
  for c in n.extGoTypeSwitchCases:
    if c.kind != xnkExternal_GoTypeCase or hasDefault: continue
    let body = e.armBody(c.extTypeCaseBody)
    var objs: seq[TypeInfo]
    var always = c.extTypeCaseIsDefault
    for t in c.extTypeCaseTypes:
      let ti = e.m.userType(e.m.mapType(t))
      if ti == iface: always = true   # `case Shape:` holds every non-nil value
      elif ti != nil and ti in satisfiers:
        if ti.name notin covered: objs.add ti
      elif t.baseNameOf != "nil":
        e.note "type switch case `" & t.baseNameOf & "` left out: no object of this file is one"
    if always:
      hasDefault = true
      arms.add ("_", subj0.typ, body)
      continue
    for o in objs:
      covered.incl o.name
      arms.add (o.name, (if objs.len == 1: named(o.name) else: subj0.typ), body)
  if arms.len == 0: return
  e.line "match " & subj.code & ":"
  e.ind += 2
  for (label, t, body) in arms:
    e.pushScope()
    let own = bindSrc.len > 0 and label != "_" and t.kind == tkNamed and t.name == label
    let nm = if own: e.declare(bindSrc, t) else: ""
    e.line "| " & label & (if label == "_": "" elif own: " " & nm else: " _") & " ->"
    e.armScope(proc () =
      if bindSrc.len > 0 and not own: e.bindLocal(bindSrc, subj), body)
    e.popScope()
  if not hasDefault and covered.len < satisfiers.len:
    e.line "| _ ->"
    e.line "  discard"
  e.ind -= 2

# --- sums and `match` ----------------------------------------------------------

proc sumFor(e: Emitter, ti: TypeInfo, expected: TType): TypeInfo =
  ## The sum a variant of `ti` builds here: `ti`, or for a generic sum the
  ## instance `expected` names. The template itself when that is unknown.
  if ti.genericParams.len == 0: return ti
  let x = e.m.userType(expected)
  if x != nil and x.generic == ti: x else: ti

proc sumVariantOf(e: Emitter, callee: XLangNode, expected: TType): (TypeInfo, int) =
  ## `Shape.Circle` (Rust `Shape::Circle`), or a bare `Circle` (after
  ## `use Shape::*`; `Ok` and `Err` always): the sum and the variant's index.
  ## A bare name is the expected sum's variant, else the one sum that has it.
  ## A generic sum is its template when the expected type names no instance.
  if callee.kind == xnkMemberAccessExpr:
    let ti = e.isTypeName(callee.memberExpr)
    if ti != nil and ti.kind == tySum:
      let i = ti.findVariant(callee.memberName)
      if i >= 0:
        let s = e.sumFor(ti, expected)
        return (s, if s == ti: i else: s.findVariant(callee.memberName))
  elif callee.kind == xnkIdentifier and e.lookup(callee.identName).isNone and
       not e.m.fns.hasKey(callee.identName) and e.m.typeOfDecl(callee.identName).isNil:
    let name = callee.identName
    let want = e.m.userType(expected)
    if want != nil and want.kind == tySum and want.findVariant(name) >= 0:
      return (want, want.findVariant(name))
    var found: seq[TypeInfo]
    for ti in e.m.types.values:
      if ti.kind == tySum and ti.findVariant(name) >= 0: found.add ti
    if found.len == 1: return (found[0], found[0].findVariant(name))
  (nil, -1)

proc variantValue(e: Emitter, ti: TypeInfo, vi: int, args: seq[XLangNode]): Ex =
  ## A variant built: `{v0: r} Shape.Circle`, `{w: w, h: h} Shape.Rect`.
  let v = ti.variants[vi]
  let t = named(ti.name)
  if v.fields.len == 0:
    return ex(ti.name & "." & v.name, t, fChain)
  var vals = newSeq[string](v.fields.len)
  for i, a in args:
    var fi = i
    if a.kind == xnkArgument and a.argName.isSome:
      fi = -1
      for j, f in v.fields:
        if f.src == a.argName.get: fi = j
    if fi < 0 or fi >= v.fields.len:
      return e.hole("argument " & $i & " of variant " & v.src, t)
    let f = v.fields[fi]
    vals[fi] = f.name & ": " & e.asPayload(e.coerce(e.expr(a.argOf, f.typ), f.typ)).code
  for x in vals:
    if x.len == 0: return e.hole("variant " & v.src & " with a field left out", t)
  ex("{" & vals.join(", ") & "} " & ti.name & "." & v.name, t, fCall)

proc bindLocal(e: Emitter, src: string, v: Ex) =
  ## A pattern's name, bound to what it matched.
  let kw = if src in e.mutated: "var " else: "let "
  let x = e.asPayload(v)
  e.flush()
  let name = e.declare(src, v.typ)
  e.line kw & name & " = " & x.code

proc snapshot(e: Emitter, v: Ex): Ex =
  ## `v` as a local, to be narrowed by a `match` and read again.
  if isIdentCode(v.code): return v
  let x = e.asPayload(v)
  e.flush()
  if isIdentCode(x.code): return ex(x.code, v.typ)   # hoisted: a local already
  let t = e.temp("subject")
  let ann = if v.typ.kind == tkOpt and v.typ.elem.isKnown: ": " & $concrete(v.typ) else: ""
  e.line "let " & t & ann & " = " & x.code
  ex(t, v.typ)

proc payloadOf(e: Emitter, p: XLangNode, v: VariantInfo, s: Ex): seq[(XLangNode, Ex)] =
  ## Each sub-pattern of a variant pattern, with the field it is matched to.
  for i, sp in p.patPositional:
    if i < v.fields.len:
      let f = v.fields[i]
      result.add (sp, ex(s.code & "." & f.name, f.typ, fChain))
  for np in p.patNamed:
    if np.kind != xnkFieldPattern: continue
    for f in v.fields:
      if f.src == np.fieldPatName:
        result.add (np.fieldPatPattern, ex(s.code & "." & f.name, f.typ, fChain))

proc matchPat(e: Emitter, p: XLangNode, v: Ex, k: proc ())

proc matchSeq(e: Emitter, pats: seq[(XLangNode, Ex)], k: proc ()) =
  ## Every pattern of `pats` against its value, then `k`.
  if pats.len == 0:
    k()
    return
  let rest = pats[1 .. ^1]
  e.matchPat(pats[0][0], pats[0][1], proc () = e.matchSeq(rest, k))

proc closeBlock(e: Emitter, before: int) =
  ## A block opened at line `before` that holds no statement gets `discard`:
  ## Tuck refuses an empty block (TK-PA09).
  for i in before ..< e.lines.len:
    if not e.lines[i].strip.startsWith("#"): return
  e.line "discard"

proc testThen(e: Emitter, cond: string, k: proc ()) =
  e.flush()
  e.line "if " & cond & ":"
  e.ind += 2
  let before = e.lines.len
  k()
  e.closeBlock(before)
  e.ind -= 2

proc refusePattern(e: Emitter, p: XLangNode, k: proc ()) =
  ## A pattern this backend cannot test: a typed stub stands for the test.
  let h = e.hole("pattern " & $p.kind, tBool)
  e.testThen(h.code, k)

proc satisfierNamed(e: Emitter, iface: TypeInfo, name: string): TypeInfo =
  ## The object of this file that the source names `name` and that
  ## satisfies interface `iface`; nil if none.
  for ti in e.m.types.values:
    if ti.kind == tyObject and ti.src == name and iface in ti.ifaces: return ti

proc isClassTest(e: Emitter, p: XLangNode, v: Ex): bool =
  ## Whether pattern `p` asks interface value `v` for one of its objects.
  if p.kind != xnkVariantPattern: return false
  let ti = e.m.userType(v.typ)
  ti != nil and ti.kind == tyInterface and e.satisfierNamed(ti, p.patVariantName) != nil

proc matchPat(e: Emitter, p: XLangNode, v: Ex, k: proc ()) =
  ## Code that runs `k` when `v` matches `p`, and falls through otherwise.
  ## `k` runs at the indentation it is called at.
  case p.kind
  of xnkWildcardPattern:
    k()
  of xnkBindingPattern:
    if p.bindSubpattern.isSome and e.isClassTest(p.bindSubpattern.get, v):
      # bound to the object the class test finds, not the interface value
      e.heldBind = p.bindName
      e.matchPat(p.bindSubpattern.get, v, k)
      return
    e.bindLocal(p.bindName, v)
    if p.bindSubpattern.isSome: e.matchPat(p.bindSubpattern.get, v, k)
    else: k()
  of xnkTuplePattern:
    let s = e.snapshot(v)
    if s.typ.kind != tkRecord or s.typ.fields.len != p.tuplePatElements.len:
      e.refusePattern(p, k)
      return
    var pats: seq[(XLangNode, Ex)]
    for i, sp in p.tuplePatElements:
      let f = s.typ.fields[i]
      pats.add (sp, ex(s.code & "." & f.name, f.typ, fChain))
    e.matchSeq(pats, k)
  of xnkOrPattern:
    # the first alternative that matches; `k` is written once per alternative,
    # since each binds its own names
    let hit = e.temp("alternative")
    e.line "var " & hit & " = false"
    for i, alt in p.orAlternatives:
      if i > 0:
        e.line "if not " & hit & ":"
        e.ind += 2
      e.pushScope()
      e.matchPat(alt, v, proc () =
        e.line hit & " = true"
        k())
      e.popScope()
      if i > 0: e.ind -= 2
  of xnkVariantPattern:
    let ti = e.m.userType(v.typ)
    let name = p.patVariantName
    let bare = p.patPositional.len == 0 and p.patNamed.len == 0
    if v.typ.kind == tkOpt and p.patTypeName in ["", "Option"] and
       ((name == "None" and bare) or (name == "Some" and p.patPositional.len == 1)):
      # an optional: `.ok` narrows a local, which then reads `.value`
      let s = e.snapshot(v)
      if name == "None":
        e.testThen("not " & s.code & ".ok", k)
      else:
        e.testThen(s.code & ".ok", proc () =
          e.matchPat(p.patPositional[0], ex(s.code & ".value", v.typ.elem, fChain), k))
    elif ti != nil and ti.kind == tySum and ti.findVariant(name) >= 0:
      let vi = ti.variants[ti.findVariant(name)]
      let s = e.snapshot(v)
      e.flush()
      e.line "match " & s.code & ":"
      e.ind += 2
      e.line vi.name & ":"
      e.ind += 2
      let before = e.lines.len
      e.matchSeq(e.payloadOf(p, vi, s), k)
      e.closeBlock(before)
      e.ind -= 2
      if ti.variants.len > 1:
        e.line "_:"
        e.line "  discard"
      e.ind -= 2
    elif ti != nil and ti.kind == tyEnum and bare:
      for (src, tn) in ti.enumMembers:
        if src == name:
          e.testThen(e.asPayload(v).code & " == " & ti.name & "." & tn, k)
          return
      e.refusePattern(p, k)
    elif ti != nil and ti.kind == tyInterface and e.satisfierNamed(ti, name) != nil:
      # a class of an interface value (Scala's `case Rect(w, h)` and `case r:
      # Rect`, a Java record pattern): Tuck asks the value which object it
      # holds (`| Rect r ->`), then its fields, in constructor order, match
      # the sub-patterns
      let oi = e.satisfierNamed(ti, name)
      let s = e.snapshot(v)
      e.flush()
      e.line "match " & s.code & ":"
      e.ind += 2
      let held = e.temp(valueName(oi.name))
      e.line "| " & oi.name & " " & held & " ->"
      e.ind += 2
      let before = e.lines.len
      var pats: seq[(XLangNode, Ex)]
      for i, sp in p.patPositional:
        if i < oi.fields.len:
          pats.add (sp, ex(held & "." & oi.fields[i].name, oi.fields[i].typ, fChain))
      for np in p.patNamed:
        let fi = oi.findField(np.fieldPatName)
        if np.kind == xnkFieldPattern and fi >= 0:
          pats.add (np.fieldPatPattern, ex(held & "." & oi.fields[fi].name, oi.fields[fi].typ, fChain))
      # `case r: Rect`: the name is the object held, so `r.w` reads its field
      let bindAs = e.heldBind
      e.heldBind = ""
      e.matchSeq(pats, proc () =
        if bindAs.len > 0: e.bindLocal(bindAs, ex(held, named(oi.name)))
        k())
      if e.lines.len == before: e.line "discard"
      e.ind -= 2
      e.line "| _ ->"
      e.line "  discard"
      e.ind -= 2
    elif ti != nil and ti.kind == tyObject and ti.src == name:
      # a struct pattern: `Point { x, y }` destructures, it does not test
      let s = e.snapshot(v)
      var pats: seq[(XLangNode, Ex)]
      for i, sp in p.patPositional:
        if i < ti.fields.len:
          pats.add (sp, ex(s.code & "." & ti.fields[i].name, ti.fields[i].typ, fChain))
      for np in p.patNamed:
        let fi = ti.findField(np.fieldPatName)
        if np.kind == xnkFieldPattern and fi >= 0:
          pats.add (np.fieldPatPattern, ex(s.code & "." & ti.fields[fi].name,
                                           ti.fields[fi].typ, fChain))
      e.matchSeq(pats, k)
    elif bare and (e.lookup(name).isSome or name in e.m.consts):
      # a constant: the value must equal it
      let c = e.expr(XLangNode(kind: xnkIdentifier, identName: name), v.typ)
      e.testThen(e.asPayload(v).code & " == " & e.asPayload(c).code, k)
    else:
      e.refusePattern(p, k)
  of xnkBinaryExpr:
    if p.binaryOp == opRange:
      let lo = e.asPayload(e.expr(p.binaryLeft, v.typ))
      let hi = e.asPayload(e.expr(p.binaryRight, v.typ))
      let x = e.asPayload(v).code
      e.testThen(x & " >= " & lo.code & " and " & x & " <= " & hi.code, k)
    else:
      e.refusePattern(p, k)
  of xnkIntLit, xnkFloatLit, xnkStringLit, xnkCharLit, xnkBoolLit, xnkUnaryExpr:
    let lit = e.asPayload(e.expr(p, v.typ))
    e.testThen(e.asPayload(v).code & " == " & lit.code, k)
  else:
    e.refusePattern(p, k)

proc nativeLabels(e: Emitter, p: XLangNode, ti: TypeInfo, subjT: TType): Option[seq[string]] =
  ## The labels of a plain Tuck `match` arm that tests exactly `p`: a
  ## variant whose payload is only bound, an enum member, a literal, `_`
  ## ("_", also for a name binding everything), or an or of names and
  ## literals that binds nothing. None when `p` needs the general form.
  case p.kind
  of xnkWildcardPattern: some(@["_"])
  of xnkBindingPattern:
    if p.bindSubpattern.isNone: some(@["_"]) else: none(seq[string])
  of xnkVariantPattern:
    if ti != nil and ti.kind == tySum:
      let i = ti.findVariant(p.patVariantName)
      if i < 0: return none(seq[string])
      for sp in p.patPositional:
        if sp.kind notin {xnkWildcardPattern, xnkBindingPattern} or
           (sp.kind == xnkBindingPattern and sp.bindSubpattern.isSome):
          return none(seq[string])
      for np in p.patNamed:
        let sp = np.fieldPatPattern
        if sp.kind notin {xnkWildcardPattern, xnkBindingPattern} or
           (sp.kind == xnkBindingPattern and sp.bindSubpattern.isSome):
          return none(seq[string])
      return some(@[ti.variants[i].name])
    if ti != nil and ti.kind == tyEnum and p.patPositional.len == 0 and p.patNamed.len == 0:
      for (src, tn) in ti.enumMembers:
        if src == p.patVariantName: return some(@[tn])
    none(seq[string])
  of xnkIntLit, xnkStringLit, xnkCharLit, xnkUnaryExpr:
    if subjT.kind notin {tkInt, tkStr}: return none(seq[string])
    let c = e.casePattern(p, subjT)
    if c.isSome: some(@[c.get]) else: none(seq[string])
  of xnkOrPattern:
    var all: seq[string]
    for alt in p.orAlternatives:
      if alt.kind == xnkBindingPattern: return none(seq[string])
      if alt.kind == xnkVariantPattern and (alt.patPositional.len > 0 or alt.patNamed.len > 0):
        for sp in alt.patPositional & alt.patNamed:
          if sp.kind != xnkWildcardPattern and
             not (sp.kind == xnkFieldPattern and sp.fieldPatPattern.kind == xnkWildcardPattern):
            return none(seq[string])
      let l = e.nativeLabels(alt, ti, subjT)
      if l.isNone or "_" in l.get: return none(seq[string])
      all.add l.get
    some(all)
  else: none(seq[string])

proc armScope(e: Emitter, bindings: proc (), body: XLangNode) =
  ## An arm's indented block: its bindings, then its body.
  e.ind += 2
  e.pushScope()
  let before = e.lines.len
  bindings()
  e.emitStmts(body)
  var real = false
  for i in before ..< e.lines.len:
    if not e.lines[i].strip.startsWith("#"): real = true
  if not real: e.line "discard"
  e.popScope()
  e.ind -= 2

proc isEmptyBody(n: XLangNode): bool =
  if n.isNil or n.kind == xnkEmptyStmt: return true
  if n.kind != xnkBlockStmt: return false
  for k in n.blockBody:
    if not k.isEmptyBody: return false
  true

proc matchStmt(e: Emitter, n: XLangNode) =
  ## A `match`: the first arm whose pattern matches (and whose guard holds)
  ## runs. A plain Tuck `match` when every arm tests one variant, member or
  ## literal and only binds what is inside; otherwise each arm is tried in
  ## turn, under a flag that the first match sets.
  let subj0 = e.expr(n.matchSubject)
  let ti = e.m.userType(subj0.typ)
  var labels: seq[seq[string]]
  var native = subj0.typ.kind in {tkInt, tkStr} or
               (ti != nil and ti.kind in {tySum, tyEnum})
  for a in n.matchArms:
    if not native: break
    if a.kind != xnkMatchArm or a.armGuard.isSome:
      native = false
      break
    let l = e.nativeLabels(a.armPattern, ti, subj0.typ)
    if l.isNone: native = false
    else: labels.add l.get
  let keep = n.matchSubject.kind == xnkIdentifier and
             n.matchSubject.identName notin e.mutated
  let subj = if keep: subj0 else: e.snapshot(subj0)
  e.flush()
  if native:
    e.line "match " & e.asPayload(subj).code & ":"
    e.ind += 2
    var covered: HashSet[string]
    var catchAll = false
    for i, a in n.matchArms:
      if catchAll: break   # unreachable after a catch-all
      let p = a.armPattern
      if "_" in labels[i]:
        catchAll = true
        e.line "_:"
        e.armScope(proc () =
          if p.kind == xnkBindingPattern: e.bindLocal(p.bindName, subj), a.armBody)
        continue
      for lbl in labels[i]:
        if lbl in covered: continue   # an earlier arm took it
        covered.incl lbl
        e.line lbl & ":"
        e.armScope(proc () =
          if p.kind == xnkVariantPattern and ti != nil and ti.kind == tySum:
            let vi = ti.variants[ti.findVariant(p.patVariantName)]
            for (sp, fv) in e.payloadOf(p, vi, subj):
              if sp.kind == xnkBindingPattern: e.bindLocal(sp.bindName, fv), a.armBody)
    let total = if ti.isNil: -1
                elif ti.kind == tySum: ti.variants.len
                elif ti.kind == tyEnum: ti.enumMembers.len
                else: -1
    if not catchAll and covered.len != total:
      e.line "_:"
      e.line "  discard"
    e.ind -= 2
    return
  var arms: seq[XLangNode]
  for a in n.matchArms:
    if a.kind == xnkMatchArm: arms.add a
  if arms.len > 1 and arms[^1].armPattern.kind == xnkWildcardPattern and
     arms[^1].armGuard.isNone and arms[^1].armBody.isEmptyBody:
    arms.setLen arms.len - 1   # `_ => {}`: nothing to do when no arm matched
  # the flag records a match for the arms after it: none needed for the last
  let done = if arms.len > 1: e.temp("matched") else: ""
  if done.len > 0: e.line "var " & done & " = false"
  for i, a in arms:
    let armAt = e.lines.len
    if i > 0:
      e.line "if not " & done & ":"
      e.ind += 2
    e.pushScope()
    e.matchPat(a.armPattern, subj, proc () =
      var guarded = false
      if a.armGuard.isSome:
        let g = e.condOf(a.armGuard.get)
        e.flush()
        e.line "if " & g.code & ":"
        e.ind += 2
        guarded = true
      if i < arms.len - 1: e.line done & " = true"
      e.pushScope()
      e.emitStmts(a.armBody)
      e.popScope()
      if guarded: e.ind -= 2)
    e.popScope()
    if i > 0:
      # an arm whose pattern or body is not translated leaves a comment only
      var real = false
      for k in armAt + 1 ..< e.lines.len:
        let l = e.lines[k].strip
        if l.len > 0 and not l.startsWith("#"): real = true
      if not real: e.line "discard"
      e.ind -= 2

proc taglessSwitchStmt(e: Emitter, n: XLangNode) =
  ## Go's `switch { case cond: ... }`: each label is a condition.
  e.ifChain(e.switchArms(n.extGoTaglessSwitchCases), proc (v: XLangNode): XLangNode = v)

proc writeBackResult(e: Emitter, value: Option[XLangNode]): string =
  ## What a fn with write-back params returns: its own result's fields, then
  ## each write-back param's current value. Pre-statements are flushed.
  let f = e.fn
  var parts: seq[string]
  if value.isSome and f.origRet.kind != tkVoid:
    var v = e.coerce(e.expr(value.get, f.origRet), f.origRet)
    if f.origRet.kind == tkRecord:
      if v.form != fAtom: v = e.hoist(v)
      for fl in f.origRet.fields: parts.add fl.name & ": " & v.code & "." & fl.name
    else:
      parts.add "v0: " & e.asPayload(v).code
  elif value.isSome:
    e.exprStmt(value.get)
  for i in f.writeBack:
    let p = f.params[i]
    let local = e.lookup(p.src)
    let name = if local.isSome: local.get.name else: p.name
    if f.singleWriteBack: return (e.flush(); name)
    parts.add e.wbField(f, i) & ": " & name
  e.flush()
  "{" & parts.join(", ") & "}"

proc returnStmt(e: Emitter, n: XLangNode)

proc returnThroughFinally(e: Emitter, n: XLangNode): bool =
  ## A `return` inside `try ... finally`: the value is taken first, then
  ## every finally it leaves runs (innermost first), then it returns.
  if e.finallies.len == 0: return false
  let fs = e.finallies
  e.finallies = @[]
  let ret = if e.fn.isNil: tUnknown else: e.fn.ret
  var tmp = ""
  if n.returnExpr.isSome and ret.kind != tkVoid and not e.inCtor and
     (e.fn.isNil or e.fn.writeBack.len == 0):
    let v = e.coerce(e.expr(n.returnExpr.get, ret), ret)
    tmp = e.temp("result")
    e.flush()
    e.line "let " & tmp & ": " & $concrete(ret) & " = " & v.code
  for i in countdown(fs.high, 0):
    e.line "# finally:"
    e.emitStmts(fs[i])
  if tmp.len > 0: e.line "return " & tmp
  else: e.returnStmt(n)
  e.finallies = fs
  true

proc returnStmt(e: Emitter, n: XLangNode) =
  if e.returnThroughFinally(n): return
  if e.inCtor:
    e.line "return self"
    return
  if n.returnExpr.isNone:
    e.line "return" & (if e.fn != nil and e.fn.writeBack.len > 0:
                         " " & e.writeBackResult(none(XLangNode)) else: "")
    return
  if e.fn != nil and e.fn.writeBack.len > 0:
    e.line "return " & e.writeBackResult(n.returnExpr)
    return
  let ret = if e.fn.isNil: tUnknown else: e.fn.ret
  if ret.kind == tkVoid:
    e.exprStmt(n.returnExpr.get)
    e.line "return"
    return
  var v = e.coerce(e.expr(n.returnExpr.get, ret), ret)
  if v.form == fEmptyList: v = e.hoist(v)
  e.flush()
  e.line "return " & v.code

proc throwStmt(e: Emitter, x: XLangNode) =
  ## Tuck has no exceptions (its errors are values, `!T`, which the common
  ## XLang subset has no shape for): a throw reports and exits.
  e.useImport "console"
  e.useImport "sys"
  e.markIo()
  var msg = ex("\"exception\"", tStr)
  var what = "exception"
  if x != nil and x.kind == xnkCallExpr:
    what = dottedName(x.callee)
    if x.args.len > 0:
      let a = e.expr(x.args[0].argOf)
      if a.typ.kind == tkStr: msg = a
  elif x != nil:
    let a = e.expr(x)
    if a.typ.kind == tkStr: msg = a
  let text = e.asPayload(ex(tuckString(what & ": ") & " + " & e.asOperand(msg, 1, true).code, tStr, fBin, 1))
  e.flush()
  e.line "{text: " & text.code & "} printError"
  e.line "{code: 1} exit"
  e.note "throw lowered to printError + exit (Tuck has no exceptions)"

proc finallyBody(f: XLangNode): XLangNode =
  if f.kind == xnkFinallyStmt: f.finallyBody else: f

proc tryStmt(e: Emitter, n: XLangNode) =
  ## The try body runs inline; a throw exits, so a catch is never reached.
  ## `finally` runs after the body, and before any `return` in it leaves
  ## (returnStmt), as the source runs it.
  e.note "try/catch: the try body runs inline and a throw exits; catch blocks dropped"
  e.line "# try:"
  if n.finallyClause.isSome: e.finallies.add n.finallyClause.get.finallyBody
  e.emitStmts(n.tryBody)
  if n.finallyClause.isSome: discard e.finallies.pop
  for c in n.catchClauses:
    e.line "# catch: not translated (a throw exits the program)"
  if n.finallyClause.isSome and not n.tryBody.isTerminator:
    e.line "# finally:"
    e.emitStmts(n.finallyClause.get.finallyBody)

proc stmt(e: Emitter, n: XLangNode) =
  if n.isNil: return
  case n.kind
  of xnkBlockStmt:
    # a nested block (a lowered loop's init + loop): no scope of its own in
    # Tuck, and every local already has a distinct name. A name it declares
    # that shadows an outer one (Haxe's inliner nests `var ret` in a block
    # beside the caller's `ret`) means the outer one again after it; a new
    # name stays visible, as a lowering may declare what follows reads.
    e.pushScope()
    for s in n.blockBody: e.stmt(s)
    let inner = e.scopes.pop()
    for src, l in inner:
      if e.lookup(src).isNone: e.scopes[^1][src] = l
  of xnkVarDecl, xnkLetDecl, xnkConstDecl: e.localDecl(n)
  of xnkAsgn: e.assign(n.asgnLeft, n.asgnRight)
  of xnkExternal_Destructure: e.destructure(n)
  of xnkTupleUnpacking: e.unpack(n.unpackTargets, n.unpackExpr)
  of xnkIfStmt: e.ifStmt(n)
  of xnkWhileStmt: e.whileStmt(n)
  of xnkForeachStmt: e.foreachStmt(n)
  of xnkSwitchStmt: e.switchStmt(n)
  of xnkExternal_GoTypeSwitch: e.typeSwitchStmt(n)
  of xnkExternal_GoDefer: e.goDefer(n)
  of xnkMatchStmt: e.matchStmt(n)
  of xnkExternal_GoTaglessSwitch: e.taglessSwitchStmt(n)
  of xnkReturnStmt: e.returnStmt(n)
  of xnkBreakStmt:
    if n.label.isSome: e.note "`break " & n.label.get & "` treated as plain `break`: no loop or switch of that label encloses it here"
    e.line "break"
  of xnkContinueStmt:
    if n.label.isSome: e.note "`continue " & n.label.get & "` treated as plain `continue`: no loop of that label encloses it here"
    e.line "continue"
  of xnkThrowStmt: e.throwStmt(n.throwExpr)
  of xnkExternal_ThrowExpr: e.throwStmt(n.extThrowExprValue)   # PHP 8 `throw` as a statement
  of xnkRaiseStmt: e.throwStmt(if n.raiseExpr.isSome: n.raiseExpr.get else: nil)
  of xnkTryStmt: e.tryStmt(n)
  of xnkDeferStmt:
    e.line "defer:"
    e.emitBlock(n.staticBody)
  of xnkExpressionStmt: e.exprStmt(n.exprStmtExpr)
  of xnkDiscardStmt:
    if n.discardExpr.isSome: e.exprStmt(n.discardExpr.get)
  of xnkPassStmt, xnkEmptyStmt, xnkExternal_Pass: discard
  of xnkComment:
    for l in n.commentText.splitLines:
      let t = l.strip(chars = {'/', '*', '#', ' '})
      if t.len > 0: e.line "# " & t
  of xnkLabeledStmt:
    e.note "statement label `" & n.labelName & "` dropped"
    e.stmt(n.labeledStmt)
  of xnkAssertStmt:
    e.useImport "console"
    e.useImport "sys"
    e.markIo()
    let c = e.condOf(n.assertCond)
    e.flush()
    e.line "if not (" & c.code & "):"
    e.line "  {text: \"assertion failed\"} printError"
    e.line "  {code: 1} exit"
  of xnkCallExpr, xnkUnaryExpr, xnkBinaryExpr, xnkMemberAccessExpr, xnkPropagateExpr:
    e.exprStmt(n)
  of xnkFuncDecl, xnkClassDecl, xnkStructDecl, xnkInterfaceDecl, xnkEnumDecl:
    e.note "local declaration of " & $n.kind & " not translated"
    e.line "# untranslated: local " & $n.kind
  of xnkBaseCall:
    if n.arguments.len == 0 and (e.cls == nil or e.cls.parent == nil):
      return   # `super()` with no base class: Object's constructor does nothing
    e.note "constructor chaining (`base(...)`/`super(...)`) not translated"
    e.flush()
    e.line "# untranslated: constructor chaining"
  of xnkIdentifier, xnkThisExpr, xnkIntLit, xnkFloatLit, xnkStringLit, xnkCharLit,
     xnkBoolLit, xnkNoneLit, xnkNilLit:
    discard   # a name or a literal alone (what an inlined call leaves): no effect
  else:
    e.note "statement " & $n.kind & " not translated"
    e.flush()
    e.line "# untranslated: " & $n.kind

proc firstAssigned(stmts: seq[XLangNode], name: string): XLangNode =
  ## The value first assigned to local `name` in `stmts` (in any branch).
  for s in stmts:
    var found: XLangNode = nil
    walkAll(s, proc(k: XLangNode) =
      if found.isNil and k.kind == xnkAsgn:
        if k.asgnLeft.kind == xnkIdentifier and k.asgnLeft.identName == name:
          found = k.asgnRight
        elif k.asgnLeft.kind == xnkTupleExpr and k.asgnRight.kind == xnkTupleExpr and
             k.asgnLeft.elements.len == k.asgnRight.elements.len:
          # Python's `a, b = 7.5, -7.5`
          for j, t in k.asgnLeft.elements:
            if t.kind == xnkIdentifier and t.identName == name:
              found = k.asgnRight.elements[j])
    if found != nil: return found

proc emitStmts(e: Emitter, n: XLangNode) =
  if n.isNil: return
  if n.kind == xnkBlockStmt:
    for i, s in n.blockBody:
      if s.kind in {xnkVarDecl, xnkLetDecl} and s.initializer.isNone and
         (s.declType.isNone or not e.m.mapType(s.declType.get).isKnown):
        # declared bare, then assigned in each branch of what follows (a
        # Scala or Rust `val x = c match {...}`): typed by a literal it is given
        let v = firstAssigned(n.blockBody[i + 1 .. ^1], s.declName)
        let t = literalType(v)
        if t.isKnown: e.declHints[s.declName] = t
      e.stmt(s)
  else:
    e.stmt(n)

proc emitBlock(e: Emitter, n: XLangNode) =
  ## An indented block, `discard` when nothing in it is a statement.
  e.ind += 2
  e.pushScope()
  let before = e.lines.len
  e.emitStmts(n)
  var real = false
  for i in before ..< e.lines.len:
    if not e.lines[i].strip.startsWith("#"): real = true
  if not real: e.line "discard"
  e.popScope()
  e.ind -= 2

# =============================================================================
# Mutation analysis
# =============================================================================

proc isUpdate(n: XLangNode): XLangNode =
  ## The target an assignment-like node writes, or nil.
  case n.kind
  of xnkAsgn: n.asgnLeft
  of xnkUnaryExpr:
    if n.unaryOp in {opPreIncrement, opPostIncrement, opPreDecrement, opPostDecrement}:
      n.unaryOperand
    else: nil
  of xnkBinaryExpr:
    if n.binaryOp in {opAddAssign .. opShiftRightUnsignedAssign, opPowAssign,
                      opConcatAssign, opNullCoalesceAssign}: n.binaryLeft
    else: nil
  else: nil

proc walk(n: XLangNode, f: proc(n: XLangNode)) =
  ## Every node under `n` (xlang_children: no kind is skipped).
  walkAll(n, f)

proc computeMutators(m: Model): HashSet[string] =
  ## Source names of methods that change their object: they assign a field,
  ## append to one, or call another mutator on `this` or a field. Settled by
  ## fixpoint; matched by name, which over-approximates safely (a receiver
  ## made `var` needlessly costs nothing).
  var muts: HashSet[string]
  for n in SeqAppendNames: muts.incl n
  for n in m.foreignMutators: muts.incl n
  var changed = true
  while changed:
    changed = false
    for owner in m.types.values:
      let ti = owner
      let known = muts
      for f in ti.methods:
        if f.src in muts or f.body.isNil or f.selfByValue: continue
        let recvName = f.selfName
        var mut = false
        walk(f.body, proc(k: XLangNode) =
          let t = isUpdate(k)
          if t != nil:
            let r = rootName(t)
            if (r.len > 0 and r == recvName) or
               (t.kind == xnkMemberAccessExpr and t.memberExpr.kind == xnkThisExpr) or
               (r.len > 0 and ti.findField(r) >= 0) or
               (t.kind in {xnkMemberAccessExpr, xnkIndexExpr} and r in ["self", "this"]):
              mut = true
            var cur = t
            while cur != nil and cur.kind in {xnkMemberAccessExpr, xnkIndexExpr}:
              cur = if cur.kind == xnkMemberAccessExpr: cur.memberExpr else: cur.indexExpr
            if cur != nil and cur.kind == xnkThisExpr: mut = true
          if k.kind == xnkCallExpr:
            let c = k.callee
            if c.kind == xnkIdentifier and c.identName in known and
               ti.findMethods(c.identName).len > 0:
              mut = true
            if c.kind == xnkMemberAccessExpr and c.memberName in known:
              let b = c.memberExpr
              var under = b   # `this.b.items.push(x)`: a field's field
              while under.kind in {xnkMemberAccessExpr, xnkIndexExpr}:
                under = if under.kind == xnkMemberAccessExpr: under.memberExpr else: under.indexExpr
              if under.kind == xnkThisExpr or rootName(b) in ["self", "this"] or
                 (rootName(b).len > 0 and rootName(b) == recvName) or
                 (rootName(b).len > 0 and ti.findField(rootName(b)) >= 0):
                mut = true)
        if mut:
          muts.incl f.src
          changed = true
  muts

proc inPlaceArg(callee: XLangNode): int =
  ## Which argument a library call changes in place (-1: none): the
  ## translation assigns it (`delete(m, k)` → `m = {...} mapDelete`).
  ## Over-approximate on a same-named user fn, which is the safe side: the
  ## argument is then only declared `var`.
  case dottedName(callee)
  of "delete", "copy", "sort.Strings", "sort.Ints", "sort.Float64s", "sort.Slice",
     "sort.SliceStable",                                         # Go
     "Arrays.fill", "Arrays.sort", "Collections.sort", "Collections.reverse",
     "Collections.swap", "Collections.shuffle":                  # Java
    0
  of "System.arraycopy": 2   # (src, srcPos, dest, destPos, length)
  else: -1

proc inPlaceTarget(call: XLangNode): XLangNode =
  ## The argument `call` changes in place, or nil.
  let i = inPlaceArg(call.callee)
  if i >= 0 and i < call.args.len: call.args[i].argOf else: nil

proc callees(e: Emitter, call: XLangNode): seq[FnInfo] =
  ## The fns a call may reach, read off its callee's name: a free fn or
  ## static, or every method of that name (over-approximate, which is the
  ## safe side for the write-back analysis).
  let c = call.callee
  if c.isNil: return
  case c.kind
  of xnkIdentifier:
    for f in e.m.fns.getOrDefault(c.identName, @[]):
      if not f.isGlobal: result.add f
    for ti in e.m.types.values:
      for f in ti.methods & ti.statics:
        if f.src == c.identName: result.add f
  of xnkMemberAccessExpr:
    for ti in e.m.types.values:
      for f in ti.methods & ti.statics:
        if f.src == c.memberName: result.add f
  else: discard

proc writtenArgs(e: Emitter, call: XLangNode): seq[XLangNode] =
  ## The arguments of `call` that a callee writes back: a fn of the file's
  ## own, or a compat fn that changes its first argument (`sort($xs)`).
  if call.args.len > 0:
    let c = call.callee
    var key = ""
    if c.kind == xnkIdentifier and freeHome(e.m.sourceLang).len > 0:
      key = freeHome(e.m.sourceLang) & "_" & c.identName
    elif c.kind == xnkMemberAccessExpr and c.memberExpr.kind == xnkIdentifier:
      key = c.memberExpr.identName & "_" & c.memberName
    if key.len > 0 and key in e.argMutators: result.add call.args[0].argOf
  let c = call.callee
  if e.ufcs and c != nil and c.kind == xnkMemberAccessExpr and
     c.memberName in e.m.fns:
    # `x.f(a)` is `f(x, a)`: the receiver is the first argument
    let full = @[c.memberExpr] & call.args
    for f in e.m.fns[c.memberName]:
      if f.writeBack.len == 0: continue
      let vals = bindArgs(f.params, full)
      for i in f.writeBack:
        if vals[i] != nil: result.add vals[i]
  for f in e.callees(call):
    if f.writeBack.len == 0: continue
    let vals = bindArgs(f.params, call.args)
    for i in f.writeBack:
      if vals[i] != nil: result.add vals[i]

proc writesThrough(e: Emitter, body: XLangNode, name: string): bool =
  ## Whether `body` changes what parameter `name` refers to (a field, an
  ## element, an entry, `*p`), as opposed to rebinding `name` itself.
  var found = false
  # a Nim `var` or D `ref` parameter is the caller's variable itself:
  # assigning it is the write (a Go pointer rebound is a local)
  let aliases = e.m.sourceLang in ["nim", "d"]
  proc through(t: XLangNode): bool =
    t != nil and rootName(t) == name and (t.kind != xnkIdentifier or aliases)
  walk(body, proc(k: XLangNode) =
    let t = isUpdate(k)
    if t != nil and through(t): found = true
    if k.kind == xnkTupleUnpacking:
      for x in k.unpackTargets:
        if through(x): found = true
    if k.kind == xnkCallExpr:
      if k.callee.kind == xnkMemberAccessExpr and k.callee.memberName in e.mutators and
         rootName(k.callee.memberExpr.heldIn) == name:
        found = true
      if k.inPlaceTarget != nil and rootName(k.inPlaceTarget) == name:
        found = true
      for a in e.writtenArgs(k):
        if rootName(a) == name: found = true)
  found

proc computeWriteBacks(e: Emitter) =
  ## Settle which params every fn writes back (a fixpoint: passing a param on
  ## to a callee that writes it back writes it too), then widen each such
  ## fn's result to carry them.
  var fns: seq[FnInfo]
  # a foreign fn (project mode) is settled in its own module already
  for fs in e.m.fns.values:
    for f in fs:
      if f.foreign.len == 0: fns.add f
  for ti in e.m.types.values:
    if ti.kind in {tyObject, tyEnum} and ti.foreign.len == 0: fns.add ti.methods & ti.statics
  var changed = true
  while changed:
    changed = false
    for f in fns:
      if f.body.isNil: continue
      for i, p in f.params:
        if p.byRef and i notin f.writeBack and e.writesThrough(f.body, p.src):
          f.writeBack.add i
          changed = true
  for f in fns:
    if f.writeBack.len == 0: continue
    f.writeBack.sort()
    f.origRet = f.ret
    if f.singleWriteBack:
      f.ret = f.params[f.writeBack[0]].typ
    else:
      var fields: seq[tuple[name: string, typ: TType]]
      if f.ret.kind == tkRecord: fields = f.ret.fields
      elif f.ret.kind != tkVoid: fields.add (name: "v0", typ: f.ret)
      for i in f.writeBack: fields.add (name: e.wbField(f, i, fresh = true), typ: f.params[i].typ)
      f.ret = recordOf(fields)
    e.note "`" & f.src & "` returns what it writes through its pointer, slice or map " &
           "parameters, and every call assigns it back"

proc computeMutated(e: Emitter, body: XLangNode): HashSet[string] =
  ## Source names of locals and params the body writes: assigned, updated,
  ## or the receiver of a mutating call.
  var r: HashSet[string]
  let mutators = e.mutators
  let rust = e.m.sourceLang == "rust"
  let crystal = e.m.sourceLang == "crystal"
  walk(body, proc(k: XLangNode) =
    let t = isUpdate(k)
    if t != nil:
      let n = rootName(t)
      if n.len > 0: r.incl n
    if k.kind == xnkCallExpr and k.inPlaceTarget != nil:
      let n = rootName(k.inPlaceTarget)
      if n.len > 0: r.incl n
    if k.kind == xnkCallExpr:
      for a in e.writtenArgs(k):
        let n = rootName(a)
        if n.len > 0: r.incl n
    if k.kind == xnkTupleUnpacking:
      for x in k.unpackTargets:
        let n = rootName(x)
        if n.len > 0: r.incl n
    if k.kind == xnkAsgn and k.asgnLeft.kind == xnkTupleExpr:
      for x in k.asgnLeft.elements:
        let n = rootName(x)
        if n.len > 0: r.incl n
    if k.kind == xnkCallExpr and k.callee.kind == xnkMemberAccessExpr and
       k.callee.memberName in mutators:
      let n = rootName(k.callee.memberExpr.heldIn)
      if n.len > 0: r.incl n
    if crystal and k.kind == xnkBlockStmt:
      # `xs << v` as a statement appends to xs (exprStmt)
      for st in k.blockBody:
        if st.kind == xnkBinaryExpr and st.binaryOp == opShiftLeft:
          let n = rootName(st.binaryLeft)
          if n.len > 0: r.incl n
    if rust and k.kind == xnkCallExpr and k.callee.kind == xnkMemberAccessExpr and
       k.callee.memberName == "entry":
      # `m.entry(k)` hands out a place in `m`: whatever is done to it writes `m`
      let n = rootName(k.callee.memberExpr)
      if n.len > 0: r.incl n)
  r

# =============================================================================
# Functions
# =============================================================================

proc emitFnBodyInner(e: Emitter, f: FnInfo): FnOut

proc ctorInit(e: Emitter, f: FnInfo, init: XLangNode, depth = 0)

proc chainedCtor(e: Emitter, f: FnInfo, init: XLangNode, depth: int) =
  ## `super(a, b)`, `base(a, b)`, `this(a, b)`: the constructor it names
  ## does its work on this same `self` (a derived object carries every base
  ## field): its parameters bound to the arguments, its own chained call,
  ## then its body.
  let target = if init.kind == xnkBaseCall: f.owner.parent else: f.owner
  if init.kind == xnkBaseCall and init.arguments.len == 0 and
     (target.isNil or target.ctors.len == 0):
    return   # `super()` with no base, or a base with no constructor: nothing to run
  var cands: seq[FnInfo]
  if target != nil:
    for c in target.ctors:
      if c != f: cands.add c
  let c = if cands.len > 0: e.pickByTypes(cands, init.arguments) else: nil
  if c.isNil or depth > 16:
    if init.arguments.len > 0 or target.isNil:
      e.note "constructor chaining (`base(...)`/`this(...)`) to no constructor of this file not translated"
      e.line "# untranslated: constructor chaining"
    return
  let body = if c.body.isNil: XLangNode(kind: xnkBlockStmt) else: c.body
  let written = e.computeMutated(body)
  e.pushScope()
  for i, p in c.params:
    let arg = if i < init.arguments.len: init.arguments[i].argOf
              elif p.default != nil: p.default
              else: nil
    if arg.isNil: continue
    let v = e.asPayload(e.coerce(e.expr(arg, p.typ), p.typ))
    e.flush()
    let nm = e.declare(p.src, p.typ)
    e.line (if p.src in written: "var " else: "let ") & nm & " = " & v.code
  for sub in c.initializers: e.ctorInit(c, sub, depth + 1)
  e.emitStmts(body)
  e.popScope()

proc ctorInit(e: Emitter, f: FnInfo, init: XLangNode, depth = 0) =
  if init.kind in {xnkBaseCall, xnkThisCall}: e.chainedCtor(f, init, depth)
  else: e.stmt(init)

proc emitFnBody(e: Emitter, f: FnInfo): FnOut =
  ## A generic fn's instance is emitted with its type parameters bound, so
  ## the types inside its body are concrete.
  let saved = e.m.typeParams
  for k, v in f.bound: e.m.typeParams[k] = v
  result = e.emitFnBodyInner(f)
  e.m.typeParams = saved

proc emitFnBodyInner(e: Emitter, f: FnInfo): FnOut =
  result = FnOut(fn: f)
  e.cur = result
  e.fn = f
  e.cls = f.owner
  e.inCtor = f.kind == fkCtor
  e.lines = @[]
  e.pre = @[]
  e.ind = 0
  e.scopes = @[]
  e.closures.clear()
  e.locals = NameSet()
  e.locals.incl "self"
  e.pushScope()
  let body = if f.body.isNil: XLangNode(kind: xnkBlockStmt) else: f.body
  e.finallies = @[]
  e.mutated = e.computeMutated(body)
  for init in f.initializers: e.mutated.incl e.computeMutated(init)
  for p in f.params:
    e.locals.incl p.name
    e.scopes[0][p.src] = Local(name: p.name, typ: p.typ)
  # a Go value receiver the body writes is a local copy: the caller's value
  # is not changed
  if f.selfByValue and f.selfName.len > 0 and f.selfName in e.mutated:
    let copy = e.locals.fresh(valueName(f.selfName))
    e.line "var " & copy & " = self"
    e.scopes[0][f.selfName] = Local(name: copy, typ: named(f.owner.name))
  # a param the body writes is copied first: Tuck params are immutable
  for p in f.params:
    if p.src in e.mutated:
      let copy = e.locals.fresh(p.name & "Var")
      e.line "var " & copy & " = " & p.name
      e.scopes[0][p.src] = Local(name: copy, typ: p.typ)
  if f.kind == fkCtor:
    let ti = f.owner
    if ti.initCallsMethods:
      # the object first, every field its zero value, then each initializer
      # in order, as the JVM runs them: one that calls a method has `self`,
      # and a field it reads that is not yet set reads as zero
      var parts: seq[string]
      for fl in ti.fields:
        parts.add fl.name & ": " & e.asPayload(e.defaultValue(fl.typ)).code
      e.flush()
      e.line "var self = {" & parts.join(", ") & "} " & ti.built
      for fl in ti.fields:
        if fl.init.isNil: continue
        let v = e.coerce(e.expr(fl.init, fl.typ), fl.typ)
        e.flush()
        e.line "self." & fl.name & " = " & v.code
    else:
      let parts = e.fieldValues(ti)
      e.flush()
      e.line "var self = {" & parts.join(", ") & "} " & ti.built
    for init in f.initializers: e.ctorInit(f, init)
  e.emitStmts(body)
  # a body of nothing but notes (`# untranslated: ...`) is no block to Tuck
  var real = false
  for l in e.lines:
    if not l.strip.startsWith("#") and l.strip.len > 0: real = true
  if not real: e.line "discard"
  if f.writeBack.len > 0 and f.origRet.kind == tkVoid and
     (body.blockBody.len == 0 or body.blockBody[^1].kind != xnkReturnStmt):
    e.line "return " & e.writeBackResult(none(XLangNode))
  if f.kind == fkCtor:
    if e.lines.len == 0 or e.lines[^1] != "return self": e.line "return self"
  elif f.ret.kind notin {tkVoid} and e.lines.len > 0 and e.lines[^1].strip == "{code: 1} exit":
    # Tuck wants every path to return; a source fn ending in a throw or an
    # exhaustive if/else does not look that way to it, and no backend builds
    # a fn with a result whose last statement is `exit` (tuck#255)
    e.line "return " & e.asPayload(e.defaultValue(f.ret)).code
  if e.lines.len == 0: e.line "discard"
  result.lines = e.lines
  e.cur = nil

proc signature(e: Emitter, f: FnInfo, name: string, selfType: string): string =
  ## `fn name({self: T, a: int}) -> R [io]`
  var params: seq[string]
  if selfType.len > 0: params.add "self: " & selfType
  for p in f.params: params.add p.name & ": " & $concrete(p.typ)
  result = "fn " & name & "(" & (if params.len > 0: "{" & params.join(", ") & "}" else: "") & ")"
  let ret = if f.ret.isNil: tVoid else: f.ret
  if ret.kind != tkVoid: result.add " -> " & $concrete(ret)
  if f.io: result.add " [io]"

# =============================================================================
# The module
# =============================================================================

proc settleEffects(e: Emitter) =
  ## `[io]` flows from callee to caller, and from an interface member's
  ## implementations to the member (a call through the interface may reach
  ## any of them). Fixpoint.
  for o in e.outs:
    o.fn.io = o.directIo
  var changed = true
  while changed:
    changed = false
    for o in e.outs:
      if o.fn.io: continue
      for c in o.callees:
        if c.io:
          o.fn.io = true
          changed = true
          break
      for sig in o.sigCalls:
        for c in e.sigRefs.getOrDefault(sig, @[]):
          if c.io and not o.fn.io:
            o.fn.io = true
            changed = true
    for ti in e.m.types.values:
      if ti.kind != tyObject: continue
      for f in ti.methods:
        if not f.implementsIface: continue
        for iface in ti.ifaces:
          for im in iface.methods:
            if im.src == f.src and im.params.len == f.params.len:
              if f.io and not im.io:
                im.io = true
                changed = true
              if im.io and not f.io:
                f.io = true   # an implementation must match its contract
                changed = true

proc compatMutators(lang: string, tag = "mutates"): seq[string] =
  ## The methods the language's compat modules mark `#: mutates` (or `tag`):
  ## `List_RemoveAt` → `RemoveAt`.
  let mods = compatModulesOf(lang)
  for (name, f) in LibEntries:
    if f.isType or f.module notin mods or tag notin f.tags: continue
    let i = name.find('_')
    if i < 0: continue
    var m = name[i + 1 .. ^1]
    for j in 0 ..< m.len - 1:
      if m[j] == '_' and m[j + 1] in {'A'..'Z'}:
        m = m[0 ..< j]   # a variant: `_Tag`
        break
    if m notin result: result.add m

proc mutatorNames*(e: Emitter): HashSet[string] =
  ## The method names this module's emitter found to change their object.
  e.mutators

proc newEmitter*(m: Model): Emitter =
  markVariantRecords(m)
  result = Emitter(m: m)
  result.mutators = computeMutators(m)
  for n in compatMutators(m.sourceLang): result.mutators.incl n
  for n in compatMutators(m.sourceLang, "chains"): result.chainers.incl n
  for (name, f) in LibEntries:
    if "mutates" in f.tags and f.module in compatModulesOf(m.sourceLang):
      result.argMutators.incl name.variantBase
  if m.sourceLang == "rust":
    for n in RsMutators: result.mutators.incl n   # rsMethod
  if m.sourceLang in JvmLangs:
    for n in JvMutators: result.mutators.incl n   # jvMethod
  if m.sourceLang == "kotlin":
    for n in KtMutators: result.mutators.incl n   # ktMethod

proc mainFn(m: Model): FnInfo =
  for f in m.fns.getOrDefault("main", @[]) & m.fns.getOrDefault("Main", @[]):
    if f.name == "main": return f
  for ti in m.types.values:
    for f in ti.statics:
      if f.name == "main": return f

proc writtenAnywhere(e: Emitter): HashSet[string] =
  ## Every source name any code in the module writes, or takes the address
  ## of. Locals included: a module variable a local shadows stays a variable,
  ## which is the safe side.
  let m = e.m
  var bodies: seq[XLangNode] = m.topLevelStmts
  for fs in m.fns.values:
    for f in fs:
      bodies.add f.body
      bodies.add f.initializers
  for ti in m.types.values:
    for f in ti.methods & ti.statics & ti.ctors:
      bodies.add f.body
      bodies.add f.initializers
  var written: HashSet[string]
  for b in bodies:
    if b.isNil: continue
    written.incl e.computeMutated(b)
    walk(b, proc(k: XLangNode) =
      if (k.kind == xnkUnaryExpr and k.unaryOp == opAddressOf) or k.kind == xnkRefExpr:
        let r = rootName(k)
        if r.len > 0: written.incl r)
  written

proc holdsStaticsOnly(ti: TypeInfo): bool =
  ## A class with no fields and no method bodies (a Java/C# utility class):
  ## Tuck has no empty object, so neither it nor its constructor is emitted;
  ## its statics are module fns.
  if ti.kind != tyObject or ti.fields.len > 0: return false
  for f in ti.methods:
    if f.body != nil: return false
  true

proc emitModule*(e: Emitter, header: seq[string]): string =
  let m = e.m
  let written = e.writtenAnywhere
  m.promoteGlobals(written)
  m.promoteStatics(written)
  e.computeWriteBacks()
  # scripts: statements outside any fn become main's body when there is none
  if m.topLevelStmts.len > 0:
    if m.mainFn.isNil:
      let f = FnInfo(src: "main", name: m.taken.fresh("main"), kind: fkFree,
                     ret: tVoid, body: XLangNode(kind: xnkBlockStmt, blockBody: m.topLevelStmts))
      m.fns["main"] = @[f]
    else:
      e.note $m.topLevelStmts.len & " top-level statement(s) outside any fn dropped"
  for g in m.globals:
    e.note "module variable `" & g.declName & "` not translated (Tuck has no global mutable state)"
  # main takes no arguments in Tuck
  let mf = m.mainFn
  if mf != nil and mf.params.len > 0:
    e.note "main's parameters dropped"
    mf.params = @[]
  # bodies (a foreign declaration's are its own module's)
  for fs in m.fns.values:
    for f in fs:
      if f.typeVars.len == 0 and f.foreign.len == 0: e.outs.add e.emitFnBody(f)
  for ti in m.types.values:
    if ti.kind notin {tyObject, tyEnum} or ti.foreign.len > 0: continue
    if not ti.holdsStaticsOnly:
      for f in ti.ctors: e.outs.add e.emitFnBody(f)
    for f in ti.statics:
      if f.typeVars.len == 0: e.outs.add e.emitFnBody(f)
    for f in ti.methods:
      if f.typeVars.len > 0: discard   # a generic template: its instances are emitted
      elif f.body != nil: e.outs.add e.emitFnBody(f)
      else:
        e.note "abstract method " & ti.src & "." & f.src & " left pending"
    for s in ti.staticVars:
      e.note "static variable " & ti.src & "." & s & " not translated"
  # lambdas lifted while emitting (which may lift more)
  # and generic fns' instances, made by the calls emitted so far (which may
  # make more)
  var nLifted = 0
  while nLifted < e.lifted.len or m.newInstances.len > 0:
    while nLifted < e.lifted.len:
      let f = e.lifted[nLifted]
      inc nLifted
      e.outs.add e.emitFnBody(f)
      m.fns[f.src & $nLifted] = @[f]
    let batch = m.newInstances
    m.placeInstances()
    for f in batch: e.outs.add e.emitFnBody(f)
  e.settleEffects()
  var byFn = initTable[FnInfo, FnOut]()
  for o in e.outs: byFn[o.fn] = o

  var o: seq[string]
  for h in header: o.add "# " & h
  if e.notes.len > 0 or m.warnings.len > 0:
    o.add "#"
    o.add "# Not translated, or translated approximately:"
    for w in m.warnings: o.add "#   - " & w
    for n in e.notes: o.add "#   - " & n
  o.add ""
  var std, compat: seq[string]
  for i in e.imports:
    if i in CompatModules: compat.add i else: std.add i
  for i in std.sorted: o.add "import " & i
  if std.len > 0: o.add ""
  if m.projectImports.len > 0:
    o.add "# the project's other modules this one uses"
    for i in m.projectImports.sorted: o.add "import " & i
    o.add ""
  if compat.len > 0:
    o.add "# the source language's library, in Tuck (compat_libs/tuck: the"
    o.add "# transpiler writes these modules beside this file)"
    for i in compat.sorted: o.add "import " & i
    o.add ""
  # constants
  var consts: seq[ConstInfo]
  for c in m.consts.values:
    if c.foreign.len == 0: consts.add c
  for c in m.classConsts.values:
    if c.foreign.len == 0: consts.add c
  if consts.len > 0:
    let saved = e.cur
    e.cur = nil
    for c in consts:
      e.fn = nil
      e.cls = nil
      e.scopes = @[initTable[string, Local]()]
      let v = e.expr(c.value, c.typ)
      if v.typ != nil and v.typ.kind == tkMap and v.code.endsWith("} Map"):
        # a const takes no call, `Map`'s included: a fn of no arguments gives
        # the map, and a bare `name` reads it as a const's name would
        o.add "fn " & c.name & "() -> " & $concrete(v.typ) & ":"
        o.add "  return " & v.code
      else:
        o.add "const " & c.name & " = " & v.code
    e.cur = saved
    o.add ""
  # fn types: `[io]` when a fn stored in one does I/O, so a call through it may
  for sig in m.fnSigs.values:
    var ps: seq[string]
    for f in sig.fields: ps.add f.name & ": " & $concrete(f.typ)
    var io = false
    for f in e.sigRefs.getOrDefault(sig.name, @[]):
      if f.io: io = true
    o.add "fnsig " & sig.name & " = {" & ps.join(", ") & "} -> " &
          (if sig.elem.isNil or sig.elem.kind == tkVoid: "void" else: $concrete(sig.elem)) &
          (if io: " [io]" else: "")
  if m.fnSigs.len > 0: o.add ""
  # enums
  for ti in m.types.values:
    if ti.kind == tyEnum and ti.foreign.len == 0:
      var names: seq[string]
      for (_, n) in ti.enumMembers: names.add n
      o.add "type " & ti.name & " = {" & names.join(", ") & "}"
      o.add ""
      # its methods: fns taking it as `self` (called `{self: d} f` or `d.f`)
      for f in ti.methods:
        if f.body.isNil: continue
        if f notin byFn: continue   # a generic template
        o.add e.signature(f, f.name, ti.name) & ":"
        for l in byFn[f].lines: o.add "  " & l
        o.add ""
      for f in ti.statics:
        if f notin byFn: continue   # a generic template
        o.add e.signature(f, f.name, "") & ":"
        for l in byFn[f].lines: o.add "  " & l
        o.add ""
  # sum types; a generic one (Tuck has none) as an instance per use
  var sums: seq[TypeInfo]
  for ti in m.types.values:
    if ti.kind == tySum and ti.genericParams.len == 0 and ti.foreign.len == 0: sums.add ti
  for ti in m.instances.values: sums.add ti
  for ti in sums:
    o.add "type " & ti.name & ":"
    for v in ti.variants:
      if v.fields.len == 0:
        o.add "  | " & v.name
      else:
        var fs: seq[string]
        for f in v.fields: fs.add f.name & ": " & $concrete(f.typ)
        o.add "  | " & v.name & "({" & fs.join(", ") & "})"
    o.add ""
  # interfaces
  for ti in m.types.values:
    if ti.kind != tyInterface or ti.methods.len == 0 or ti.foreign.len > 0: continue
    o.add "interface " & ti.name & ":"
    for f in ti.methods:
      o.add "  " & e.signature(f, f.name, "Self")
    o.add ""
  # objects with their member fns
  for ti in m.types.values:
    if ti.kind != tyObject or ti.foreign.len > 0: continue
    if ti.holdsStaticsOnly: continue
    if ti.asVariant:
      var fs: seq[string]
      for f in ti.fields: fs.add f.name & ": " & $concrete(f.typ)
      o.add "# a record on a cycle through a sum type: one variant, so that it can"
      o.add "# hold what holds it (a Tuck record cannot)"
      o.add "type " & ti.name & ":"
      o.add "  | " & ti.name & "({" & fs.join(", ") & "})"
      o.add ""
      continue
    o.add "object " & ti.name & ":"
    let bodyAt = o.len
    for i in ti.ifaces: o.add "  satisfies " & i.name
    for f in ti.fields: o.add "  " & f.name & ": " & $concrete(f.typ)
    for f in ti.methods:
      if f.body.isNil: continue
      o.add ""
      if f notin byFn: continue   # a generic template
      o.add "  " & e.signature(f, f.name, ti.name) & ":"
      for l in byFn[f].lines: o.add "    " & l
    var empty = true   # no field, no member: an empty object
    for k in bodyAt ..< o.len:
      if o[k].strip.len > 0: empty = false
    if empty:
      o.setLen bodyAt
      o.add "  ..."
    o.add ""
  # module-level fns: constructors, statics, free fns
  for ti in m.types.values:
    if ti.kind != tyObject or ti.foreign.len > 0: continue
    for f in (if ti.holdsStaticsOnly: ti.statics else: ti.ctors & ti.statics):
      if f notin byFn: continue   # a generic template
      o.add e.signature(f, f.name, "") & ":"
      for l in byFn[f].lines: o.add "  " & l
      o.add ""
  for fs in m.fns.values:
    for f in fs:
      if f notin byFn: continue   # a generic template
      o.add e.signature(f, f.name, "") & ":"
      for l in byFn[f].lines: o.add "  " & l
      o.add ""
  for name, body in e.helpers:
    o.add body
    o.add ""
  # abstract methods of objects become pending module fns would change their
  # call shape; they are listed in the notes instead.
  if e.stubs.len > 0:
    o.add "# Holes: what this file calls or reads but does not define. Each is"
    o.add "# a typed stub that checks, builds, and logs when reached."
    o.add "pending:"
    for s in e.stubs.values:
      var ps: seq[string]
      for p in s.params: ps.add p.name & ": " & $concrete(p.typ)
      o.add "  # " & s.note
      o.add "  fn " & s.name & "(" & (if ps.len > 0: "{" & ps.join(", ") & "}" else: "") &
            ")" & (if s.ret.kind == tkVoid: "" else: " -> " & $concrete(s.ret)) & " [io]"
    o.add ""
  while o.len > 0 and o[^1] == "": discard o.pop()
  o.join("\n") & "\n"
