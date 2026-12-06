## The whole-program model the Tuck emitter works from.
##
## Tuck needs things a line-by-line printer cannot know: a call names its
## arguments after the callee's parameters (`{a: 1, b: 2} add`), an object is
## constructed by naming every field, a method that implements an interface
## spells its receiver out (`fn area({self: Circle})`), and there is no
## inheritance. So before anything is emitted, every declaration in the file is
## collected here: types with their fields, methods, statics and constructors;
## free functions; constants. Inheritance is then flattened (a derived object
## carries copies of its bases' fields and of the methods it does not
## override) and interface conformance resolved, declared (`implements`) or
## structural (Go).

import std/[strutils, tables, options, sets]
import ../../core/xlangtypes
import tuck_names, tuck_lib

# =============================================================================
# Types
# =============================================================================

type
  TKind* = enum
    tkUnknown   ## not inferable; the emitter falls back to holes
    tkVoid
    tkInt       ## every source integer width (see README: deliberately widened)
    tkFloat     ## f64
    tkStr       ## str (also source chars)
    tkBool
    tkSeq       ## Seq[elem]
    tkOpt       ## elem?
    tkNamed     ## a user type: object, interface or enum
    tkFn        ## a fn value: a named `fnsig` (`name`), its params as
                ## `fields` (v0, v1, ...), its result as `elem`
    tkMap       ## Map[key, elem]: the `Map` helper type (tuck_lib)
    tkRecord    ## an inline record `{a: int, b: str}`: a tuple, or the
                ## results of a fn that returns several

  TType* = ref object
    kind*: TKind
    elem*: TType   ## tkSeq, tkOpt; tkMap: the value type
    key*: TType    ## tkMap
    name*: string  ## tkNamed: the Tuck type name
    fields*: seq[tuple[name: string, typ: TType]]  ## tkRecord, in order

let
  tUnknown* = TType(kind: tkUnknown)
  tVoid* = TType(kind: tkVoid)
  tInt* = TType(kind: tkInt)
  tFloat* = TType(kind: tkFloat)
  tStr* = TType(kind: tkStr)
  tBool* = TType(kind: tkBool)
  tError* = TType(kind: tkStr, name: "error")
    ## Go's `error`: a str holding its message, "" for nil. The name only
    ## marks where a nil one prints as `<nil>`; it is a str everywhere else.
  tByte* = TType(kind: tkInt, name: "byte")
    ## Go's `byte`: an int. The name only tells a `[]byte` from a `[]rune`,
    ## which `string(...)` reads differently.

proc seqOf*(t: TType): TType = TType(kind: tkSeq, elem: t)
proc optOf*(t: TType): TType = TType(kind: tkOpt, elem: t)
proc named*(name: string): TType = TType(kind: tkNamed, name: name)
proc mapOf*(key, value: TType): TType = TType(kind: tkMap, key: key, elem: value)
proc recordOf*(fields: seq[tuple[name: string, typ: TType]]): TType =
  TType(kind: tkRecord, fields: fields)

proc isKnown*(t: TType): bool =
  ## Fully known: no unknown anywhere inside.
  if t.isNil: return false
  case t.kind
  of tkUnknown: false
  of tkSeq, tkOpt: t.elem.isKnown
  of tkMap: t.key.isKnown and t.elem.isKnown
  of tkFn:
    for f in t.fields:
      if not f.typ.isKnown: return false
    t.elem.isNil or t.elem.kind == tkVoid or t.elem.isKnown
  of tkRecord:
    for f in t.fields:
      if not f.typ.isKnown: return false
    true
  else: true

proc isNumeric*(t: TType): bool = not t.isNil and t.kind in {tkInt, tkFloat}

proc `$`*(t: TType): string =
  ## Tuck spelling. Unknown renders as `int` only where a caller has decided a
  ## guess is acceptable; callers check `isKnown` first.
  if t.isNil: return "int"
  case t.kind
  of tkUnknown: "int"
  of tkVoid: "void"
  of tkInt: "int"
  of tkFloat: "f64"
  of tkStr: "str"
  of tkBool: "bool"
  of tkSeq: "Seq[" & $t.elem & "]"
  of tkOpt: $t.elem & "?"
  of tkNamed: t.name
  of tkMap: "Map[" & $t.key & ", " & $t.elem & "]"
  of tkFn: t.name
  of tkRecord:
    var parts: seq[string]
    for f in t.fields: parts.add f.name & ": " & $f.typ
    "{" & parts.join(", ") & "}"

proc sameType*(a, b: TType): bool =
  if a.isNil or b.isNil: return false
  if a.kind != b.kind: return false
  case a.kind
  of tkSeq, tkOpt: sameType(a.elem, b.elem)
  of tkMap: sameType(a.key, b.key) and sameType(a.elem, b.elem)
  of tkFn: a.name == b.name
  of tkNamed: a.name == b.name
  of tkRecord:
    # structural, as Tuck's own inline records are
    if a.fields.len != b.fields.len: return false
    for i in 0 ..< a.fields.len:
      if a.fields[i].name != b.fields[i].name or
         not sameType(a.fields[i].typ, b.fields[i].typ): return false
    true
  else: true

# =============================================================================
# Declarations
# =============================================================================

type
  ParamInfo* = object
    src*: string        ## source name
    name*: string       ## Tuck name
    typ*: TType
    default*: XLangNode ## nil when the parameter has none
    byRef*: bool        ## the caller sees what the callee writes through it:
                        ## a Go pointer, slice or map
    variadic*: bool     ## Go `...T`: a Seq[T] that takes the trailing
                        ## arguments (or one spread with `xs...`)

  FnKind* = enum
    fkFree      ## a module-level fn
    fkMethod    ## an instance method: a member fn of its object
    fkStatic    ## a static method: emitted as a module-level fn
    fkCtor      ## a constructor: emitted as `fn newT(...) -> T`

  FnInfo* = ref object
    src*: string
    name*: string           ## Tuck name: member name for methods, module name otherwise
    kind*: FnKind
    owner*: TypeInfo        ## the declaring type for methods/statics/ctors
    params*: seq[ParamInfo]
    ret*: TType
    body*: XLangNode        ## nil: abstract, an interface member, or external
    initializers*: seq[XLangNode]
    node*: XLangNode
    io*: bool               ## needs `[io]`; settled by the effect fixpoint
    inherited*: bool        ## a copy flattened in from a base class
    implementsIface*: bool  ## implements an interface member
    selfName*: string       ## the receiver's own name (Go `func (r Rect)`), read as `self`
    selfByValue*: bool      ## Go `func (r Rect)`: writes to the receiver stay local
    writeBack*: seq[int]    ## params whose writes the caller must see: returned
                            ## after the fn's own results and assigned back by
                            ## every call (settled by the emitter)
    origRet*: TType         ## `ret` before write-back params were added to it
    isGlobal*: bool         ## a module variable nothing writes, read by calling
                            ## this fn (`promoteGlobals`)

  FieldInfo* = object
    src*: string
    name*: string
    typ*: TType
    init*: XLangNode        ## nil when the field has no initializer

  TypeKind* = enum
    tyObject, tyInterface, tyEnum

  TypeInfo* = ref object
    src*: string
    name*: string
    kind*: TypeKind
    node*: XLangNode
    fields*: seq[FieldInfo]
    methods*: seq[FnInfo]
    statics*: seq[FnInfo]
    ctors*: seq[FnInfo]
    baseNames*: seq[string]       ## source names of bases, as written
    parent*: TypeInfo             ## the base class, if it is one we know
    ifaces*: seq[TypeInfo]        ## interfaces satisfied (declared, inherited or structural)
    enumMembers*: seq[tuple[src, name: string]]
    staticVars*: seq[string]      ## mutable statics: unsupported, reported
    flattened: bool

  ConstInfo* = object
    src*: string
    name*: string
    typ*: TType
    value*: XLangNode
    owner*: TypeInfo              ## nil for module constants

  Model* = ref object
    sourceLang*: string
    fileName*: string
    types*: OrderedTable[string, TypeInfo]        ## by source name
    aliases*: Table[string, XLangNode]            ## source alias name → target type
    fns*: OrderedTable[string, seq[FnInfo]]       ## free fns by source name, overloads in order
    consts*: OrderedTable[string, ConstInfo]      ## module consts by source name
    classConsts*: Table[string, ConstInfo]        ## "Type.field" → lifted const
    topLevelStmts*: seq[XLangNode]                ## script code outside any fn
    globals*: seq[XLangNode]                      ## module mutable vars (unsupported)
    taken*: NameSet                               ## every module-level Tuck name
    fnSigs*: OrderedTable[string, TType]          ## shape → its `fnsig` (tkFn)
    moduleValues*: HashSet[string]
      ## the Tuck spelling of every module-level fn, const and var the file
      ## declares, read before any type is mapped: an inline record's field
      ## steps around them (fields share the call namespace with fns)
    warnings*: seq[string]

proc newModel*(): Model =
  result = Model()
  for n in TuckStdFnNames: result.taken.incl n
  for n in libNames(): result.taken.incl n   # helpers the emitter may write

# =============================================================================
# Type mapping
# =============================================================================

const
  IntNames = ["int", "int8", "int16", "int32", "int64", "uint", "uint8",
              "uint16", "uint32", "uint64", "uintptr", "long", "short",
              "byte", "sbyte", "ushort", "ulong", "Int", "Int8", "Int16",
              "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64",
              "Integer", "Long", "Short", "Byte", "i8", "i16", "i32", "i64",
              "u8", "u16", "u32", "u64", "isize", "usize", "nint", "nuint",
              "BigInteger", "bigint", "Int32Array", "size_t"]
  FloatNames = ["float", "double", "float32", "float64", "decimal", "f32",
                "f64", "Float", "Double", "Decimal", "Single", "number",
                "Number", "real", "Float32", "Float64", "CGFloat"]
  StrNames = ["string", "String", "str", "char", "Char", "Character", "rune",
              "cstring", "System.String", "CharSequence", "StringBuilder"]
  BoolNames = ["bool", "boolean", "Boolean", "Bool"]
  VoidNames = ["void", "None", "Void", "Unit", "unit", "()", "NoneType"]
  SeqNames = ["List", "list", "IList", "ArrayList", "LinkedList",
              "IEnumerable", "ICollection", "IReadOnlyList", "Collection",
              "Array", "seq", "Seq", "Vec", "vector", "Iterable", "Sequence",
              "MutableList", "Slice", "Span", "ReadOnlySpan", "ImmutableArray"]
  OptNames = ["Optional", "Option", "Nullable", "Maybe"]

proc lastSegment(name: string): string =
  ## `System.Collections.Generic.List` → `List`.
  let i = name.rfind('.')
  if i >= 0: name[i + 1 .. ^1] else: name

proc mapType*(m: Model, t: XLangNode): TType

proc mapNamed(m: Model, rawName: string, args: seq[XLangNode]): TType =
  var name = rawName.strip
  # `T?`, `T[]`, `[]T`: some parsers keep these in the name
  if name.endsWith("?"):
    return m.mapNamed(name[0 .. ^2], args)
  if name.endsWith("[]"):
    return seqOf(m.mapNamed(name[0 .. ^3], @[]))
  if name.startsWith("[]"):
    return seqOf(m.mapNamed(name[2 .. ^1], @[]))
  if name.startsWith("*") or name.startsWith("&"):
    return m.mapNamed(name[1 .. ^1], args)
  let short = name.lastSegment
  if m.sourceLang == "go" and name in ["byte", "uint8"]: return tByte
  if name in IntNames or short in IntNames: return tInt
  if m.sourceLang == "go":
    case name
    of "rune": return tInt   # an alias of int32
    of "error": return tError
    of "strings.Builder":
      return tStr   # its text so far; WriteString appends
    else: discard
  if name in FloatNames or short in FloatNames: return tFloat
  if name in StrNames or short in StrNames: return tStr
  if name in BoolNames or short in BoolNames: return tBool
  if name in VoidNames or short in VoidNames: return tVoid
  if short in SeqNames:
    return seqOf(if args.len > 0: m.mapType(args[0]) else: tUnknown)
  if short in OptNames and args.len > 0:
    return m.mapType(args[0])   # nullability is not modelled; see README
  if name in m.types: return named(m.types[name].name)
  if short in m.types: return named(m.types[short].name)
  if name in m.aliases: return m.mapType(m.aliases[name])
  tUnknown

proc recordType(m: Model, elems: seq[XLangNode]): TType =
  ## A tuple type as an inline record. Its fields are the elements' names
  ## when every element has one (Go named results), else `v0`, `v1`, ...
  ## A field shares the call namespace with fns, so it steps around std's.
  var named = elems.len > 0
  for x in elems:
    if x.kind != xnkParameter or x.paramName.len == 0 or x.paramName == "_":
      named = false
  var taken: NameSet
  var fields: seq[tuple[name: string, typ: TType]]
  for i, x in elems:
    let t = if x.kind == xnkParameter:
              (if x.paramType.isSome: m.mapType(x.paramType.get) else: tUnknown)
            else: m.mapType(x)
    var base = if named: valueName(x.paramName) else: "v" & $i
    if base in TuckStdFnNames or base in m.moduleValues: base = base & "Value"
    fields.add (taken.fresh(base), t)
  recordOf(fields)

proc fnSig*(m: Model, params: seq[TType], ret: TType): TType =
  ## The `fnsig` for a fn of this shape, declared once per shape and named
  ## from it (`FnIntToInt`). Param names do not matter to a fnsig.
  var fields: seq[tuple[name: string, typ: TType]]
  var parts: seq[string]
  for i, p in params:
    fields.add (name: "v" & $i, typ: p)
    parts.add typeName(($p).replace("[", "Of").replace("]", "").replace(", ", "And"))
  let r = if ret.isNil: tVoid else: ret
  let key = parts.join(",") & "->" & $r
  if key in m.fnSigs: return m.fnSigs[key]
  var base = "Fn" & parts.join("And") & (if r.kind == tkVoid: "" else: "To" &
             typeName(($r).replace("[", "Of").replace("]", "").replace(", ", "And")))
  if not base.validIdentifier: base = "Fn" & $m.fnSigs.len
  result = TType(kind: tkFn, fields: fields, elem: r, name: m.taken.fresh(base))
  m.fnSigs[key] = result

proc mapType*(m: Model, t: XLangNode): TType =
  ## A source type node as a Tuck type. Integers of every width map to `int`
  ## and floats to `f64`: mixing widths is an error in Tuck, and a translation
  ## that type-checks is worth more than one that keeps `int32`.
  if t.isNil: return tUnknown
  case t.kind
  of xnkNamedType: m.mapNamed(t.typeName, @[])
  of xnkIdentifier: m.mapNamed(t.identName, @[])
  of xnkGenericType:
    var args = t.genericArgs
    m.mapNamed(t.genericTypeName, args)
  of xnkGenericName: m.mapNamed(t.genericNameIdentifier, t.genericNameArgs)
  of xnkArrayType: seqOf(m.mapType(t.elementType))
  of xnkMapType: mapOf(m.mapType(t.keyType), m.mapType(t.valueType))
  of xnkPointerType, xnkReferenceType: m.mapType(t.referentType)
  of xnkQualifiedName: m.mapType(t.qualifiedRight)
  of xnkDistinctType: m.mapType(t.distinctBaseType)
  of xnkExternal_GoVariadic: seqOf(m.mapType(t.extVariadicElemType))
  of xnkTupleType: m.recordType(t.tupleTypeElements)
  of xnkFuncType:
    var ps: seq[TType]
    for p in t.funcParams:
      ps.add(if p.kind == xnkParameter:
               (if p.paramType.isSome: m.mapType(p.paramType.get) else: tUnknown)
             else: m.mapType(p))
    m.fnSig(ps, if t.funcReturnType.isSome: m.mapType(t.funcReturnType.get) else: tVoid)
  of xnkTupleExpr:
    # some parsers write a tuple type as a tuple of types
    m.recordType(t.elements)
  of xnkUnionType:
    # `T | None` and friends: the non-void member
    for u in t.unionTypes:
      let mt = m.mapType(u)
      if mt.kind != tkVoid: return mt
    tUnknown
  else: tUnknown

proc typeOfDecl*(m: Model, srcName: string): TypeInfo =
  m.types.getOrDefault(srcName.lastSegment, nil)

proc typeByTuckName*(m: Model, name: string): TypeInfo =
  for ti in m.types.values:
    if ti.name == name: return ti

proc userType*(m: Model, t: TType): TypeInfo =
  ## The user type a Tuck type names, if any.
  if t.isNil or t.kind != tkNamed: return nil
  m.typeByTuckName(t.name)

# =============================================================================
# Member lookup
# =============================================================================

proc findField*(ti: TypeInfo, src: string): int =
  ## Index of field `src` (source name, case-sensitive then -insensitive), or -1.
  if ti.isNil: return -1
  for i, f in ti.fields:
    if f.src == src: return i
  for i, f in ti.fields:
    if cmpIgnoreCase(f.src, src) == 0: return i
  -1

proc findMethods*(ti: TypeInfo, src: string): seq[FnInfo] =
  if ti.isNil: return
  for f in ti.methods:
    if f.src == src: result.add f
  if result.len == 0:
    for f in ti.methods:
      if cmpIgnoreCase(f.src, src) == 0: result.add f

proc findStatics*(ti: TypeInfo, src: string): seq[FnInfo] =
  if ti.isNil: return
  for f in ti.statics:
    if f.src == src: result.add f
  if result.len == 0:
    for f in ti.statics:
      if cmpIgnoreCase(f.src, src) == 0: result.add f

proc pickOverload*(cands: seq[FnInfo], argc: int): FnInfo =
  ## The overload taking `argc` arguments (defaults may make up the
  ## difference), or nil.
  for f in cands:
    if f.params.len == argc: return f
  for f in cands:
    var required = 0
    for p in f.params:
      if p.default.isNil: inc required
    if argc >= required and argc <= f.params.len: return f
  for f in cands:
    # Go `...T`: any number of trailing arguments, none included
    if f.params.len > 0 and f.params[^1].variadic and argc >= f.params.len - 1:
      return f
  nil

# =============================================================================
# Collection
# =============================================================================

proc paramsOf*(m: Model, ps: seq[XLangNode], dropSelf: bool): seq[ParamInfo] =
  var names: NameSet
  names.incl "self"
  for i, p in ps:
    if p.kind != xnkParameter: continue
    if dropSelf and i == 0 and p.paramName in ["self", "cls", "this"]: continue
    let t = if p.paramType.isSome: m.mapType(p.paramType.get) else: tUnknown
    var base = valueName(p.paramName)
    if base in TuckStdFnNames: base = base & "Value"
    var byRef = false
    if m.sourceLang == "go" and p.paramType.isSome:
      let pt = p.paramType.get
      byRef = pt.kind in {xnkPointerType, xnkMapType} or
              (pt.kind == xnkArrayType and pt.arraySize.isNone)
    result.add ParamInfo(src: p.paramName,
                         name: names.fresh(base),
                         typ: t,
                         default: if p.defaultValue.isSome: p.defaultValue.get else: nil,
                         byRef: byRef,
                         variadic: p.paramType.isSome and
                                   p.paramType.get.kind == xnkExternal_GoVariadic)

proc retOf(m: Model, r: Option[XLangNode]): TType =
  if r.isNone: return tVoid
  m.mapType(r.get)   # several results: an inline record (`recordType`)

proc declareType(m: Model, node: XLangNode, kind: TypeKind, src: string) =
  if src.len == 0 or src in m.types: return
  var name = typeName(src)
  name = m.taken.fresh(name)
  m.types[src] = TypeInfo(src: src, name: name, kind: kind, node: node)

proc declareTypes(m: Model, decls: seq[XLangNode]) =
  ## First pass: every type name, so field and parameter types resolve
  ## regardless of declaration order. Nested types are lifted.
  for d in decls:
    case d.kind
    of xnkNamespace: m.declareTypes(d.namespaceBody)
    of xnkModule: m.declareTypes(d.moduleBody)
    of xnkClassDecl, xnkStructDecl:
      m.declareType(d, tyObject, d.typeNameDecl)
      m.declareTypes(d.members)
    of xnkInterfaceDecl:
      m.declareType(d, tyInterface, d.typeNameDecl)
    of xnkExternal_Interface:
      m.declareType(d, tyInterface, d.extInterfaceName)
    of xnkExternal_Record:
      discard
    of xnkEnumDecl:
      m.declareType(d, tyEnum, d.enumName)
    of xnkTypeAlias:
      m.aliases[d.aliasName] = d.aliasTarget
    of xnkTypeDecl:
      if d.typeDefBody != nil:
        m.aliases[d.typeDefName] = d.typeDefBody
    else: discard

proc baseNameOf(t: XLangNode): string =
  case t.kind
  of xnkNamedType: t.typeName.lastSegment
  of xnkIdentifier: t.identName.lastSegment
  of xnkGenericType: t.genericTypeName.lastSegment
  of xnkGenericName: t.genericNameIdentifier.lastSegment
  of xnkQualifiedName: baseNameOf(t.qualifiedRight)
  else: ""

proc isConstLiteral(n: XLangNode): bool =
  ## A value Tuck accepts after `const`: a literal, or arithmetic/negation
  ## over literals.
  if n.isNil: return false
  case n.kind
  of xnkIntLit, xnkFloatLit, xnkStringLit, xnkBoolLit, xnkCharLit: true
  of xnkUnaryExpr: n.unaryOp in {opNegate, opUnaryPlus} and n.unaryOperand.isConstLiteral
  of xnkBinaryExpr:
    n.binaryOp in {opAdd, opSub, opMul} and n.binaryLeft.isConstLiteral and
      n.binaryRight.isConstLiteral
  else: false

proc literalType(n: XLangNode): TType =
  if n.isNil: return tUnknown
  case n.kind
  of xnkIntLit: tInt
  of xnkFloatLit: tFloat
  of xnkStringLit, xnkCharLit: tStr
  of xnkBoolLit: tBool
  of xnkUnaryExpr: literalType(n.unaryOperand)
  of xnkBinaryExpr:
    let l = literalType(n.binaryLeft)
    let r = literalType(n.binaryRight)
    if l.kind == tkFloat or r.kind == tkFloat: tFloat else: l
  else: tUnknown

proc addConst(m: Model, src: string, typ: Option[XLangNode], value: XLangNode,
              owner: TypeInfo) =
  var t = if typ.isSome: m.mapType(typ.get) else: literalType(value)
  if not t.isKnown: t = literalType(value)
  let base = if owner.isNil: valueName(src)
             else: valueName(owner.name) & typeName(src)
  let ci = ConstInfo(src: src, name: m.taken.fresh(base), typ: t, value: value,
                     owner: owner)
  if owner.isNil: m.consts[src] = ci
  else: m.classConsts[owner.src & "." & src] = ci

proc newFn(m: Model, kind: FnKind, owner: TypeInfo, src: string,
           params: seq[ParamInfo], ret: TType, body: XLangNode,
           node: XLangNode): FnInfo =
  FnInfo(src: src, kind: kind, owner: owner, params: params, ret: ret,
         body: body, node: node)

proc collectMember(m: Model, ti: TypeInfo, mem: XLangNode)

proc collectProperty(m: Model, ti: TypeInfo, p: XLangNode) =
  ## An auto-property is a field. A computed one is a getter (and setter)
  ## member fn; reads and writes of it are rewritten to calls by the emitter.
  let t = if p.extPropType.isSome: m.mapType(p.extPropType.get) else: tUnknown
  let auto = p.extPropGetterBody.isNone and p.extPropSetterBody.isNone
  if p.extPropIsStatic:
    if p.extPropInitializer.isSome and p.extPropInitializer.get.isConstLiteral and
       not p.extPropHasSetter:
      m.addConst(p.extPropName, p.extPropType, p.extPropInitializer.get, ti)
    else:
      ti.staticVars.add p.extPropName
    return
  if auto:
    ti.fields.add FieldInfo(src: p.extPropName, typ: t,
                            init: if p.extPropInitializer.isSome: p.extPropInitializer.get else: nil)
    return
  if p.extPropGetterBody.isSome:
    var body = p.extPropGetterBody.get
    if body.kind != xnkBlockStmt:
      body = XLangNode(kind: xnkBlockStmt,
                       blockBody: @[XLangNode(kind: xnkReturnStmt, returnExpr: some(body))])
    ti.methods.add m.newFn(fkMethod, ti, p.extPropName, @[], t, body, p)
  if p.extPropSetterBody.isSome:
    var body = p.extPropSetterBody.get
    if body.kind != xnkBlockStmt:
      body = XLangNode(kind: xnkBlockStmt, blockBody: @[body])
    let prm = ParamInfo(src: "value", name: "value", typ: t)
    ti.methods.add m.newFn(fkMethod, ti, "set" & p.extPropName, @[prm], tVoid, body, p)

proc collectMember(m: Model, ti: TypeInfo, mem: XLangNode) =
  case mem.kind
  of xnkFieldDecl:
    if mem.fieldName.len == 0:
      # Go embedding (`struct { Address }`): flattened like a base class
      let b = baseNameOf(mem.fieldType)
      if b.len > 0: ti.baseNames.add b
      return
    if mem.fieldIsStatic:
      let init = if mem.fieldInitializer.isSome: mem.fieldInitializer.get else: nil
      if mem.fieldIsFinal and init.isConstLiteral:
        m.addConst(mem.fieldName, some(mem.fieldType), init, ti)
      else:
        ti.staticVars.add mem.fieldName
      return
    ti.fields.add FieldInfo(src: mem.fieldName, typ: m.mapType(mem.fieldType),
                            init: if mem.fieldInitializer.isSome: mem.fieldInitializer.get else: nil)
  of xnkConstDecl:
    if mem.initializer.isSome:
      m.addConst(mem.declName, mem.declType, mem.initializer.get, ti)
  of xnkVarDecl, xnkLetDecl:
    # a field written as a variable declaration (some parsers)
    let t = if mem.declType.isSome: m.mapType(mem.declType.get)
            elif mem.initializer.isSome: literalType(mem.initializer.get)
            else: tUnknown
    ti.fields.add FieldInfo(src: mem.declName, typ: t,
                            init: if mem.initializer.isSome: mem.initializer.get else: nil)
  of xnkFuncDecl:
    if mem.funcName == "__init__":
      # Python's initializer is the constructor
      ti.ctors.add m.newFn(fkCtor, ti, mem.funcName,
                           m.paramsOf(mem.params, dropSelf = true), named(ti.name),
                           mem.body, mem)
      return
    let kind = if mem.funcIsStatic: fkStatic else: fkMethod
    let f = m.newFn(kind, ti, mem.funcName,
                    m.paramsOf(mem.params, dropSelf = kind == fkMethod),
                    m.retOf(mem.returnType), mem.body, mem)
    if kind == fkStatic: ti.statics.add f else: ti.methods.add f
  of xnkMethodDecl:
    let f = m.newFn(if mem.methodIsStatic: fkStatic else: fkMethod, ti,
                    mem.methodName, m.paramsOf(mem.mparams, dropSelf = true),
                    m.retOf(mem.mreturnType), mem.mbody, mem)
    if f.kind == fkStatic: ti.statics.add f else: ti.methods.add f
  of xnkConstructorDecl:
    ti.ctors.add m.newFn(fkCtor, ti, "new", m.paramsOf(mem.constructorParams, false),
                         named(ti.name), mem.constructorBody, mem)
    ti.ctors[^1].initializers = mem.constructorInitializers
  of xnkExternal_Property:
    m.collectProperty(ti, mem)
  of xnkClassDecl, xnkStructDecl, xnkInterfaceDecl, xnkEnumDecl,
     xnkExternal_Interface:
    discard   # lifted by declareTypes / collectDecls
  of xnkBlockStmt:
    for x in mem.blockBody: m.collectMember(ti, x)
  of xnkComment, xnkEmptyStmt, xnkPassStmt, xnkDecorator, xnkAttribute,
     xnkDestructorDecl:
    discard
  else:
    m.warnings.add "member of " & ti.src & " not translated: " & $mem.kind

proc collectDecls(m: Model, decls: seq[XLangNode])

proc collectType(m: Model, d: XLangNode, src: string) =
  let ti = m.types.getOrDefault(src, nil)
  if ti.isNil: return
  case d.kind
  of xnkClassDecl, xnkStructDecl:
    for b in d.baseTypes:
      let n = baseNameOf(b)
      if n.len > 0: ti.baseNames.add n
    for mem in d.members: m.collectMember(ti, mem)
    # nested types are lifted to module level; nothing else is
    var nested: seq[XLangNode]
    for mem in d.members:
      if mem.kind in {xnkClassDecl, xnkStructDecl, xnkInterfaceDecl, xnkEnumDecl,
                      xnkExternal_Interface}:
        nested.add mem
    m.collectDecls(nested)
  of xnkInterfaceDecl:
    for b in d.baseTypes:
      let n = baseNameOf(b)
      if n.len > 0: ti.baseNames.add n
    for mem in d.members:
      if mem.kind == xnkFieldDecl and mem.fieldName.len == 0:
        let n = baseNameOf(mem.fieldType)   # Go interface embedding
        if n.len > 0: ti.baseNames.add n
      elif mem.kind in {xnkFuncDecl, xnkMethodDecl, xnkExternal_Property}:
        m.collectMember(ti, mem)
  of xnkExternal_Interface:
    for b in d.extInterfaceBaseTypes:
      let n = baseNameOf(b)
      if n.len > 0: ti.baseNames.add n
    for mem in d.extInterfaceMembers: m.collectMember(ti, mem)
  of xnkEnumDecl:
    var names: NameSet
    for em in d.enumMembers:
      if em.kind == xnkEnumMember:
        ti.enumMembers.add (em.enumMemberName, names.fresh(enumMemberName(em.enumMemberName)))
  else: discard

proc addFreeFn(m: Model, f: FnInfo) =
  m.fns.mgetOrPut(f.src, @[]).add f

proc collectDecls(m: Model, decls: seq[XLangNode]) =
  for d in decls:
    case d.kind
    of xnkNamespace: m.collectDecls(d.namespaceBody)
    of xnkModule: m.collectDecls(d.moduleBody)
    of xnkClassDecl, xnkStructDecl, xnkInterfaceDecl:
      m.collectType(d, d.typeNameDecl)
    of xnkExternal_Interface: m.collectType(d, d.extInterfaceName)
    of xnkEnumDecl: m.collectType(d, d.enumName)
    of xnkFuncDecl:
      m.addFreeFn m.newFn(fkFree, nil, d.funcName, m.paramsOf(d.params, false),
                          m.retOf(d.returnType), d.body, d)
    of xnkMethodDecl:
      if d.receiver.isSome:
        # Go: `func (p *Point) Scale(...)` is a method of Point
        let r = d.receiver.get
        let tn = if r.kind == xnkParameter and r.paramType.isSome: baseNameOf(
                   if r.paramType.get.kind in {xnkPointerType, xnkReferenceType}:
                     r.paramType.get.referentType else: r.paramType.get)
                 else: ""
        let ti = m.types.getOrDefault(tn, nil)
        if ti != nil:
          let f = m.newFn(fkMethod, ti, d.methodName, m.paramsOf(d.mparams, false),
                          m.retOf(d.mreturnType), d.mbody, d)
          if r.kind == xnkParameter: f.selfName = r.paramName
          f.selfByValue = m.sourceLang == "go" and r.kind == xnkParameter and
                          r.paramType.isSome and
                          r.paramType.get.kind notin {xnkPointerType, xnkReferenceType}
          ti.methods.add f
          continue
      m.addFreeFn m.newFn(fkFree, nil, d.methodName, m.paramsOf(d.mparams, false),
                          m.retOf(d.mreturnType), d.mbody, d)
    of xnkConstDecl, xnkLetDecl:
      if d.initializer.isSome and d.initializer.get.isConstLiteral:
        m.addConst(d.declName, d.declType, d.initializer.get, nil)
      else:
        m.globals.add d
    of xnkVarDecl:
      m.globals.add d
    of xnkImport, xnkImportStmt, xnkFromImportStmt, xnkComment, xnkEmptyStmt,
       xnkTypeAlias, xnkTypeDecl, xnkPassStmt, xnkExport, xnkExportStmt,
       xnkAttribute, xnkDecorator, xnkUsingStmt:
      discard
    else:
      m.topLevelStmts.add d

proc initializerType(m: Model, d: XLangNode): TType =
  ## The type of a module variable, from its declaration or its initializer.
  if d.declType.isSome:
    result = m.mapType(d.declType.get)
    if result.isKnown: return
  if d.initializer.isNone: return tUnknown
  let v = d.initializer.get
  result = literalType(v)
  if result.isKnown: return
  case v.kind
  of xnkSequenceLiteral, xnkArrayLiteral:
    if v.collectionType.isSome: return m.mapType(v.collectionType.get)
  of xnkMapLiteral:
    if v.mapLiteralType.isSome: return m.mapType(v.mapLiteralType.get)
  of xnkCallExpr:
    if v.isConstructor: return m.mapType(v.callee)
  else: discard
  result = tUnknown

proc promoteGlobals*(m: Model, written: HashSet[string]) =
  ## Module variables that nothing writes are not state. One with a literal
  ## value becomes a `const`; any other becomes a fn of no parameters that
  ## returns its value, which Tuck's value semantics make the same thing.
  ## A written one stays in `globals`: Tuck has no module-level mutable state.
  var keep: seq[XLangNode]
  for g in m.globals:
    if g.declName in written or g.initializer.isNone or g.declName == "_":
      keep.add g
      continue
    var v = g.initializer.get
    if m.sourceLang == "go" and v.kind == xnkCallExpr and v.args.len == 1 and
       v.callee.kind == xnkMemberAccessExpr and v.callee.memberName == "New" and
       v.callee.memberExpr.kind == xnkIdentifier and
       v.callee.memberExpr.identName == "errors":
      v = v.args[0]   # an error is its message (see mapNamed)
      if v.kind == xnkArgument: v = v.argValue
    if v.isConstLiteral:
      m.addConst(g.declName, g.declType, v, nil)
      continue
    let t = m.initializerType(g)
    if not t.isKnown:
      keep.add g
      continue
    let f = m.newFn(fkFree, nil, g.declName, @[], t,
                    XLangNode(kind: xnkBlockStmt, blockBody: @[
                      XLangNode(kind: xnkReturnStmt, returnExpr: some(v))]), g)
    f.isGlobal = true
    f.name = m.taken.fresh(valueName(g.declName))
    m.addFreeFn f
  m.globals = keep

# =============================================================================
# Inheritance flattening and conformance
# =============================================================================

proc sameSignature(a, b: FnInfo): bool =
  a.src == b.src and a.params.len == b.params.len

proc copyFn(f: FnInfo, owner: TypeInfo): FnInfo =
  result = FnInfo(src: f.src, name: f.name, kind: f.kind, owner: owner,
                  params: f.params, ret: f.ret, body: f.body,
                  initializers: f.initializers, node: f.node, inherited: true,
                  selfName: f.selfName, selfByValue: f.selfByValue)

proc flatten(m: Model, ti: TypeInfo, depth = 0) =
  ## Copy every base class's fields and non-overridden methods into `ti`, and
  ## collect the interfaces it satisfies. Tuck has no inheritance; a derived
  ## object carrying its base's state and behaviour is the faithful shape.
  if ti.flattened or depth > 32: return
  ti.flattened = true
  var inheritedFields: seq[FieldInfo]
  var inheritedMethods: seq[FnInfo]
  for bn in ti.baseNames:
    let b = m.types.getOrDefault(bn, nil)
    if b.isNil: continue
    m.flatten(b, depth + 1)
    case b.kind
    of tyObject:
      if ti.kind == tyObject:
        if ti.parent.isNil: ti.parent = b
        for f in b.fields:
          if ti.findField(f.src) < 0: inheritedFields.add f
        for bm in b.methods:
          var overridden = false
          for own in ti.methods:
            if own.sameSignature(bm): overridden = true
          if not overridden: inheritedMethods.add bm.copyFn(ti)
        for i in b.ifaces:
          if i notin ti.ifaces: ti.ifaces.add i
    of tyInterface:
      if ti.kind == tyInterface:
        for bm in b.methods:
          var dup = false
          for own in ti.methods:
            if own.sameSignature(bm): dup = true
          if not dup: inheritedMethods.add bm.copyFn(ti)
      elif b notin ti.ifaces:
        ti.ifaces.add b
    of tyEnum: discard
  ti.fields = inheritedFields & ti.fields
  ti.methods = inheritedMethods & ti.methods

proc structurallySatisfies(obj, iface: TypeInfo): bool =
  if iface.methods.len == 0: return false
  for im in iface.methods:
    var found = false
    for om in obj.methods:
      if om.src == im.src and om.params.len == im.params.len: found = true
    if not found: return false
  true

proc resolveConformance(m: Model) =
  ## Go satisfies interfaces implicitly; Tuck wants `satisfies I` spelled.
  ## Elsewhere an object declares its interfaces, and only those count.
  if m.sourceLang == "go":
    for obj in m.types.values:
      if obj.kind != tyObject: continue
      for iface in m.types.values:
        if iface.kind == tyInterface and iface notin obj.ifaces and
           obj.structurallySatisfies(iface):
          obj.ifaces.add iface
  # A declared interface the object does not fully implement would make Tuck
  # refuse the whole object (abstract classes); drop it and say so.
  for obj in m.types.values:
    if obj.kind != tyObject: continue
    var kept: seq[TypeInfo]
    for iface in obj.ifaces:
      if iface.methods.len == 0:
        continue   # a marker interface: nothing to satisfy, nothing to emit
      if obj.structurallySatisfies(iface):
        kept.add iface
      else:
        m.warnings.add obj.src & " does not implement every member of " &
                       iface.src & "; `satisfies " & iface.name & "` omitted"
    obj.ifaces = kept
    for f in obj.methods:
      for iface in obj.ifaces:
        for im in iface.methods:
          if im.src == f.src and im.params.len == f.params.len:
            f.implementsIface = true
            # the implementation must use the contract's parameter names
            for i in 0 ..< f.params.len:
              f.params[i].name = im.params[i].name

# =============================================================================
# Naming
# =============================================================================

proc assignNames(m: Model) =
  ## Settle every Tuck name. Module level shares one namespace: free fns,
  ## statics, constructors and constants. Members are per object.
  # main first, so it keeps its name
  for src, fs in m.fns:
    for f in fs:
      if f.src in ["main", "Main"] and f.name.len == 0:
        f.name = m.taken.fresh("main")
  for ti in m.types.values:
    for f in ti.statics:
      if f.src in ["main", "Main"] and "main" notin m.taken:
        f.name = m.taken.fresh("main")
  for src, fs in m.fns:
    for i, f in fs:
      if f.name.len > 0: continue
      var base = valueName(f.src)
      if i > 0: base = base & $f.params.len
      f.name = m.taken.fresh(base)
  for ti in m.types.values:
    for i, f in ti.ctors:
      var base = "new" & ti.name
      if i > 0: base = base & $f.params.len
      f.name = m.taken.fresh(base)
    for f in ti.statics:
      if f.name.len > 0: continue
      # a static keeps its own name unless that is taken at module level
      let plain = valueName(f.src)
      f.name = if plain notin m.taken and not m.fns.hasKey(f.src):
                 m.taken.fresh(plain)
               else:
                 m.taken.fresh(valueName(ti.name) & typeName(f.src))
  # members, once every module-level name is settled: a field shares the
  # call namespace with module fns, so it steps around them
  for ti in m.types.values:
    var members: NameSet
    for fld in ti.fields.mitems:
      var base = valueName(fld.src)
      if base in m.taken: base = base & "Value"
      fld.name = members.fresh(base)
    var counts: CountTable[string]
    for f in ti.methods:
      counts.inc f.src
    var seen: CountTable[string]
    for f in ti.methods:
      var base = memberName(f.src)
      seen.inc f.src
      if counts[f.src] > 1 and seen[f.src] > 1: base = base & $f.params.len
      f.name = members.fresh(base)

proc gatherModuleValues(m: Model, decls: seq[XLangNode]) =
  for d in decls:
    case d.kind
    of xnkNamespace: m.gatherModuleValues(d.namespaceBody)
    of xnkModule: m.gatherModuleValues(d.moduleBody)
    of xnkFuncDecl: m.moduleValues.incl valueName(d.funcName)
    of xnkMethodDecl:
      if d.receiver.isNone: m.moduleValues.incl valueName(d.methodName)
    of xnkConstDecl, xnkLetDecl, xnkVarDecl: m.moduleValues.incl valueName(d.declName)
    else: discard

proc build*(file: XLangNode): Model =
  ## Collect, flatten, conform and name everything in `file`.
  result = newModel()
  let m = result
  var decls: seq[XLangNode]
  case file.kind
  of xnkFile:
    m.sourceLang = file.sourceLang.toLowerAscii
    m.fileName = file.fileName
    decls = file.moduleDecls
  of xnkModule:
    decls = file.moduleBody
  else:
    decls = @[file]
  m.gatherModuleValues(decls)
  m.declareTypes(decls)
  m.collectDecls(decls)
  for ti in m.types.values: m.flatten(ti)
  m.resolveConformance()
  m.assignNames()
  # interface members are named by their implementers' contract names
  for ti in m.types.values:
    if ti.kind == tyObject:
      for f in ti.methods:
        for iface in ti.ifaces:
          for im in iface.methods:
            if im.src == f.src and im.params.len == f.params.len:
              f.name = im.name
