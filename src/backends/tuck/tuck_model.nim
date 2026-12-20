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

import std/[strutils, tables, options, sets, unicode]
import ../../core/xlangtypes
import ../../core/xlang_children
import ../../core/apply_to_kids
import tuck_names, tuck_lib

# =============================================================================
# Types
# =============================================================================

const RefLangs* = ["java", "csharp", "kotlin", "scala", "typescript", "python", "php", "haxe"]
  ## languages whose class instances and collections are passed by reference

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
    size*: XLangNode  ## tkSeq from a Go fixed-size array `[N]T`: N, whose
                      ## zero value is N zero elements, not an empty Seq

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
  tChar* = TType(kind: tkStr, name: "char")
    ## a source `char` that is not a number (Java's, Kotlin's, C#'s): a str of
    ## one character. The name tells `c.toInt()` (its code) from `s.toInt()`
    ## (a number parsed) where a library method differs between the two.
  tByte* = TType(kind: tkInt, name: "byte")
    ## Go's `byte`: an int. The name tells a `[]byte` from a `[]rune`, which
    ## `string(...)` reads differently, and gives the width arithmetic wraps
    ## to (see `goIntType`).

proc goIntType*(name: string): TType =
  ## A Go integer type: an `int` whose name keeps the Go width, so that
  ## arithmetic can wrap where Go's would (`uint32` hashes, `x << 31 >> 31`
  ## on an int32). `int` and `int64` are plain `int`.
  case name
  of "byte", "uint8": tByte
  of "int8", "int16", "int32", "uint16", "uint32", "uint64", "rune":
    TType(kind: tkInt, name: name)
  of "uint", "uintptr": TType(kind: tkInt, name: "uint64")
  else: TType(kind: tkInt)

proc intWidth*(t: TType): tuple[bits: int, signed: bool] =
  ## The Go width of an int type: 64 and signed for a plain `int`.
  if t.isNil or t.kind != tkInt: return (64, true)
  case t.name
  of "byte": (8, false)
  of "uint16": (16, false)
  of "uint32": (32, false)
  of "uint64": (64, false)
  of "int8": (8, true)
  of "int16": (16, true)
  of "int32", "rune": (32, true)
  else: (64, true)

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
    typeVars*: seq[string]  ## a generic fn's type parameters: it is a template,
                            ## never emitted; each use calls an instance
    bound*: Table[string, TType]   ## an instance: its type parameters' types
    instances*: OrderedTable[string, FnInfo]   ## a template's, by bound types
    foreign*: string        ## project mode: the module that declares it, which
                            ## this one imports; "" for its own

  FieldInfo* = object
    src*: string
    name*: string
    typ*: TType
    init*: XLangNode        ## nil when the field has no initializer
    isChar*: bool           ## declared a char (a one-char `str` here): Rust's
                            ## Debug quotes it with `'`

  TypeKind* = enum
    tyObject, tyInterface, tyEnum, tySum

  VariantInfo* = object
    ## One variant of a sum type. Its payload is a record: a tuple variant's
    ## positional fields are named `v0`, `v1`, ... (`src` "0", "1", ...).
    src*: string
    name*: string
    fields*: seq[FieldInfo]
    isTuple*: bool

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
    variants*: seq[VariantInfo]   ## tySum: in declaration order
    asVariant*: bool              ## tyObject: a data record on a cycle through a
      ## sum type, written as a one-variant sum (a record cannot hold itself)
    outer*: TypeInfo              ## the class a nested class is declared in: its
                                  ## statics are in scope unqualified (Java)
    genericParams*: seq[string]   ## tySum: type parameters, as written. Such a
                                  ## sum is a template, never emitted itself:
                                  ## each use with known arguments is an instance
    generic*: TypeInfo            ## an instance: the template it was made from
    typeArgs*: seq[TType]         ## an instance: its arguments
    staticVars*: seq[string]      ## mutable statics: unsupported, reported
    staticFields*: seq[XLangNode] ## non-constant static field declarations
    staticInits*: seq[XLangNode]  ## bodies of the type's `static { }` blocks, in order
    flattened: bool
    foreign*: string              ## project mode: the module that declares it,
                                  ## which this one imports; "" for its own

  ConstInfo* = object
    src*: string
    name*: string
    typ*: TType
    value*: XLangNode
    owner*: TypeInfo              ## nil for module constants
    foreign*: string              ## project mode: the declaring module, or ""

  Model* = ref object
    sourceLang*: string
    fileName*: string
    types*: OrderedTable[string, TypeInfo]        ## by source name
    aliases*: Table[string, XLangNode]            ## source alias name → target type
    aliasParams*: Table[string, seq[string]]      ## a generic alias's parameters
    instances*: OrderedTable[string, TypeInfo]    ## generic sums made concrete, by
                                                  ## template and arguments
    typeParams*: Table[string, TType]  ## while instantiating: parameter → argument
    newInstances*: seq[FnInfo]          ## generic fn instances not yet placed
    named: bool                        ## assignNames has run
    fns*: OrderedTable[string, seq[FnInfo]]       ## free fns by source name, overloads in order
    consts*: OrderedTable[string, ConstInfo]      ## module consts by source name
    classConsts*: Table[string, ConstInfo]        ## "Type.field" → lifted const
    topLevelStmts*: seq[XLangNode]                ## script code outside any fn
    globals*: seq[XLangNode]                      ## module mutable vars (unsupported)
    taken*: NameSet                               ## every module-level Tuck name
    projectImports*: seq[string]                  ## project mode: the modules
                                                  ## this one's foreign decls are from
    fnSigs*: OrderedTable[string, TType]          ## shape → its `fnsig` (tkFn)
    foreignMutators*: HashSet[string]             ## project mode: the methods
      ## the modules before this one found to change their object (a foreign
      ## type here is a shape, its bodies empty)
    moduleValues*: HashSet[string]
    resolvingAliases: HashSet[string]  ## mapNamed: aliases being expanded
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
              "MutableList", "Slice", "Span", "ReadOnlySpan", "ImmutableArray",
              "ArrayDeque", "Deque", "Queue", "Vector"]
  StackNames = ["Stack"]   # Java's: `push` and `peek` at its end, a Deque's at its start
  OptNames = ["Optional", "Option", "Nullable", "Maybe"]
  SetNames = ["Set", "HashSet", "LinkedHashSet", "MutableSet", "ISet"]
  SortedSetNames = ["TreeSet", "SortedSet", "NavigableSet", "SortedDictionary.Keys", "BTreeSet"]
  MapNames = ["Dictionary", "IDictionary", "IReadOnlyDictionary", "SortedDictionary",
              "Map", "HashMap", "TreeMap", "LinkedHashMap", "BTreeMap", "MutableMap"]

proc isCharType*(t: XLangNode): bool =
  ## A source `char` (mapped to `str`, but quoted as one by Rust's Debug).
  t != nil and t.kind == xnkNamedType and t.typeName in ["char", "Char"]

proc lastSegment(name: string): string =
  ## `System.Collections.Generic.List` → `List`.
  let i = name.rfind('.')
  if i >= 0: name[i + 1 .. ^1] else: name

proc mapType*(m: Model, t: XLangNode): TType
proc instantiate(m: Model, tmpl: TypeInfo, args: seq[TType]): TType

proc mapNamed(m: Model, rawName: string, args: seq[XLangNode]): TType =
  var name = rawName.strip
  if name in m.typeParams and args.len == 0: return m.typeParams[name]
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
  if m.sourceLang == "haxe" and short == "IMap" and args.len == 2:
    # haxe.Constraints.IMap, the interface every Haxe map satisfies: a map,
    # before the std's own IMap (converted with the program) is found
    return mapOf(m.mapType(args[0]), m.mapType(args[1]))
  if m.sourceLang == "go" and name in ["byte", "uint8", "int8", "int16", "int32",
                                       "uint16", "uint32", "uint64", "uint",
                                       "uintptr", "rune"]:
    return goIntType(name)
  if name in IntNames or short in IntNames: return tInt
  if m.sourceLang == "go":
    case name
    of "error": return tError
    of "strings.Builder":
      return tStr   # its text so far; WriteString appends
    else: discard
  if name in FloatNames or short in FloatNames: return tFloat
  if name in ["char", "Char", "Character"]: return tChar
  if name in StrNames or short in StrNames: return tStr
  if name in BoolNames or short in BoolNames: return tBool
  if name in VoidNames or short in VoidNames: return tVoid
  if name in m.types and m.types[name].genericParams.len == 0:
    # the file's own type, even one named like a library's (`enum List`)
    return named(m.types[name].name)
  if m.sourceLang == "haxe" and short in ["Iterator", "Iterable"] and args.len == 1:
    # what a Haxe loop visits: the elements, a Seq here
    return seqOf(m.mapType(args[0]))
  if m.sourceLang == "haxe" and short == "List":
    # haxe.ds.List: a Seq marked `hxlist` (haxecompat's `HxList_*`)
    result = seqOf(if args.len > 0: m.mapType(args[0]) else: tUnknown)
    result.name = "hxlist"
    return
  if short in SeqNames:
    return seqOf(if args.len > 0: m.mapType(args[0]) else: tUnknown)
  if m.sourceLang in ["haxe", "typescript"]:
    # JavaScript's typed arrays: a Seq whose int elements keep their width, so
    # that a store wraps (a Float32Array's elements are f64 here: rounding a
    # store to 32 bits is not translated)
    case short
    of "Uint8Array": return seqOf(goIntType("uint8"))
    of "Int8Array": return seqOf(goIntType("int8"))
    of "Uint16Array": return seqOf(goIntType("uint16"))
    of "Int16Array": return seqOf(goIntType("int16"))
    of "Uint32Array": return seqOf(goIntType("uint32"))
    of "Int32Array": return seqOf(goIntType("int32"))
    of "Float32Array", "Float64Array": return seqOf(tFloat)
    else: discard
  if m.sourceLang == "haxe" and short == "Bytes":
    # haxe.io.Bytes: a Seq[u8] (haxecompat's `Bytes_*`), marked so that its
    # methods find their compat fns
    result = seqOf(goIntType("uint8"))
    result.name = "bytes"
    return
  if short in StackNames and m.sourceLang == "java":
    result = seqOf(if args.len > 0: m.mapType(args[0]) else: tUnknown)
    result.name = "stack"
    return
  if short in SetNames or short in SortedSetNames:
    # a Seq that holds each value once (and, sorted, in order): see jvMethod
    result = seqOf(if args.len > 0: m.mapType(args[0]) else: tUnknown)
    result.name = if short in SetNames: "set" else: "sortedset"
    return
  if short in MapNames and args.len == 2:
    return mapOf(m.mapType(args[0]), m.mapType(args[1]))
  if short in MapNames and args.len == 0:
    return mapOf(tUnknown, tUnknown)   # Java's diamond `new HashMap<>()`: from its use
  if short in OptNames and args.len > 0:
    # Rust's and Scala's Option (TypeScript's `T | null`) is a value that may
    # be absent, read only through a
    # match, `?` or its methods: Tuck's `T?`. Elsewhere nullability is not
    # modelled (see README).
    if m.sourceLang in ["rust", "scala", "typescript"] and short == "Option":
      return optOf(m.mapType(args[0]))
    return m.mapType(args[0])
  if name in m.aliases and name notin m.resolvingAliases and
     m.aliasParams.getOrDefault(name).len > 0:
    # a generic alias (`type Res<T> = Result<T, String>`): its target with
    # the arguments in place of its parameters
    let ps = m.aliasParams[name]
    if args.len != ps.len: return tUnknown
    var bound = m.typeParams
    for i, p in ps: bound[p] = m.mapType(args[i])
    let saved = m.typeParams
    m.typeParams = bound
    m.resolvingAliases.incl name
    result = m.mapType(m.aliases[name])
    m.resolvingAliases.excl name
    m.typeParams = saved
    return
  if name in m.aliases and name notin m.resolvingAliases and
     (name notin m.types or m.types[name].genericParams.len > 0):
    # an alias can name itself through a path (Rust's
    # `type Result = std::result::Result<i32, E>`): that is the other one
    m.resolvingAliases.incl name
    result = m.mapType(m.aliases[name])
    m.resolvingAliases.excl name
    return
  for key in [name, short]:
    if key in m.types and m.types[key].genericParams.len > 0:
      # a generic sum: the instance for these arguments, once all are known
      let tmpl = m.types[key]
      if args.len != tmpl.genericParams.len: return tUnknown
      var targs: seq[TType]
      for a in args:
        let t = m.mapType(a)
        if not t.isKnown: return tUnknown
        targs.add t
      return m.instantiate(tmpl, targs)
  if name in m.types: return named(m.types[name].name)
  if short in m.types: return named(m.types[short].name)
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
  of xnkArrayType:
    let r = seqOf(m.mapType(t.elementType))
    if m.sourceLang == "go" and t.arraySize.isSome and t.arraySize.get != nil and
       t.arraySize.get.kind != xnkExternal_GoVariadic:
      r.size = t.arraySize.get
    r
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
  for ti in m.instances.values:
    if ti.name == name: return ti

proc userType*(m: Model, t: TType): TypeInfo =
  ## The user type a Tuck type names, if any.
  if t.isNil or t.kind != tkNamed: return nil
  m.typeByTuckName(t.name)

# =============================================================================
# Member lookup
# =============================================================================

proc findVariant*(ti: TypeInfo, src: string): int =
  ## The index of the sum variant named `src`, or -1.
  if ti.isNil: return -1
  for i, v in ti.variants:
    if v.src == src: return i
  -1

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

proc isRefType(m: Model, t: TType): bool =
  ## Whether a value of `t` is shared, not copied, when passed in a language
  ## where classes and collections are references.
  case t.kind
  of tkSeq, tkMap: true
  of tkNamed:
    for ti in m.types.values:
      if ti.name == t.name:
        return ti.kind == tyObject and ti.node != nil and ti.node.kind == xnkClassDecl
    false
  else: false

proc typeOfDefault(m: Model, d: XLangNode): TType =
  ## A parameter written with a default and no type (Nim's `blend =
  ## NormalBlend`, Python's `n=0`): the default's type where it says one
  ## plainly, a literal, an enum member or a constructed type; nil otherwise.
  if d.isNil: return nil
  case d.kind
  of xnkIntLit: tInt
  of xnkFloatLit: tFloat
  of xnkStringLit: tStr
  of xnkBoolLit: tBool
  of xnkIdentifier:
    for ti in m.types.values:
      if ti.kind == tyEnum:
        for (src, _) in ti.enumMembers:
          if src == d.identName: return named(ti.name)
    nil
  of xnkMemberAccessExpr:
    # `BlendMode.NormalBlend`
    if d.memberExpr.kind == xnkIdentifier and d.memberExpr.identName in m.types:
      let ti = m.types[d.memberExpr.identName]
      if ti.kind == tyEnum: return named(ti.name)
    nil
  of xnkCallExpr:
    # `Point()`, `new Point(...)`: the type it builds
    if d.callee.kind == xnkIdentifier and d.callee.identName in m.types:
      return named(m.types[d.callee.identName].name)
    nil
  else: nil

proc paramsOf*(m: Model, ps: seq[XLangNode], dropSelf: bool): seq[ParamInfo] =
  var names: NameSet
  names.incl "self"
  for i, p in ps:
    if p.kind != xnkParameter: continue
    if dropSelf and i == 0 and p.paramName in ["self", "cls", "this"]: continue
    var t = if p.paramType.isSome: m.mapType(p.paramType.get) else: tUnknown
    if p.paramType.isNone and p.defaultValue.isSome:
      let dt = m.typeOfDefault(p.defaultValue.get)
      if dt != nil: t = dt
    var base = valueName(p.paramName)
    if base in TuckStdFnNames: base = base & "Value"
    var byRef = false
    if m.sourceLang == "go" and p.paramType.isSome:
      let pt = p.paramType.get
      byRef = pt.kind in {xnkPointerType, xnkMapType} or
              (pt.kind == xnkArrayType and pt.arraySize.isNone)
    elif m.sourceLang in ["rust", "nim", "d"] and p.paramType.isSome:
      # `&mut T`, the one Rust parameter whose writes the caller sees; a Nim
      # `var T` parameter, or one of a `ref object` type; a D `ref`/`out` one
      byRef = p.paramType.get.kind == xnkPointerType
    elif m.sourceLang in RefLangs:
      # every array, collection and class instance is passed by reference
      byRef = m.isRefType(t)
    result.add ParamInfo(src: p.paramName,
                         name: names.fresh(base),
                         typ: t,
                         default: if p.defaultValue.isSome: p.defaultValue.get else: nil,
                         byRef: byRef,
                         variadic: p.paramType.isSome and
                                   p.paramType.get.kind == xnkExternal_GoVariadic)

proc retOf(m: Model, r: Option[XLangNode], body: XLangNode = nil): TType =
  if r.isNone:
    if m.sourceLang == "d" and body != nil:
      # D's `auto`: what the body returns, where a return says so plainly
      var found: TType = nil
      var valued = false
      proc look(n: XLangNode) =
        if n.isNil or found != nil: return
        if n.kind == xnkReturnStmt and n.returnExpr.isSome and n.returnExpr.get != nil:
          valued = true
          let t = m.typeOfDefault(n.returnExpr.get)
          if t != nil: found = t
        if n.kind in {xnkFuncDecl, xnkMethodDecl, xnkLambdaExpr}: return
        for k in n.children: look(k)
      look(body)
      if found != nil: return found
      if valued: return tUnknown
    return tVoid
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
    of xnkSumTypeDecl:
      m.declareType(d, tySum, d.sumName)
      # known before any type is mapped: a use of a generic sum instantiates it
      let ti = m.types[d.sumName]
      if ti.node == d:
        for g in d.sumGenericParams:
          if g.kind == xnkGenericParameter: ti.genericParams.add g.genericParamName
    of xnkTypeAlias:
      m.aliases[d.aliasName] = d.aliasTarget
      for g in d.aliasGenericParams:
        if g.kind == xnkGenericParameter:
          m.aliasParams.mgetOrPut(d.aliasName, @[]).add g.genericParamName
    of xnkTypeDecl:
      if d.typeDefBody != nil:
        m.aliases[d.typeDefName] = d.typeDefBody
    else: discard

proc baseNameOf*(t: XLangNode): string =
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

proc literalType*(n: XLangNode): TType =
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
  var value = value
  if m.sourceLang == "go" and value.kind == xnkCharLit:
    # a rune constant is its code point
    let code = if value.literalValue.len == 0: 0 else: int(value.literalValue.runeAt(0))
    value = XLangNode(kind: xnkIntLit, literalValue: $code)
  var t = if typ.isSome: m.mapType(typ.get) else: literalType(value)
  if not t.isKnown: t = literalType(value)
  let base = if owner.isNil: valueName(src)
             else: valueName(owner.name) & typeName(src)
  let ci = ConstInfo(src: src, name: m.taken.fresh(base), typ: t, value: value,
                     owner: owner)
  if owner.isNil: m.consts[src] = ci
  else: m.classConsts[owner.src & "." & src] = ci

proc genericParamsOf(node: XLangNode): seq[XLangNode] =
  if node.isNil: return
  case node.kind
  of xnkFuncDecl: node.funcGenericParams
  of xnkMethodDecl: node.methodGenericParams
  else: @[]

proc newFn(m: Model, kind: FnKind, owner: TypeInfo, src: string,
           params: seq[ParamInfo], ret: TType, body: XLangNode,
           node: XLangNode): FnInfo =
  result = FnInfo(src: src, kind: kind, owner: owner, params: params, ret: ret,
                  body: body, node: node)
  for g in genericParamsOf(node):
    if g.kind == xnkGenericParameter: result.typeVars.add g.genericParamName
  if m.sourceLang == "java" and src != "equals" and node != nil and
     node.kind in {xnkFuncDecl, xnkMethodDecl}:
    # a parameter typed `Object` takes any value: an implicit type parameter
    # of its own, bound at each use (`checkArgument(boolean, Object)`)
    let ps = if node.kind == xnkFuncDecl: node.params else: node.mparams
    for i, p in ps:
      if p.kind == xnkParameter and p.paramType.isSome and
         p.paramType.get.kind == xnkNamedType and
         p.paramType.get.typeName in ["Object", "java.lang.Object"]:
        let v = "Object " & $i   # no source type has a space
        p.paramType = some(XLangNode(kind: xnkNamedType, typeName: v))
        result.typeVars.add v

proc srcSignature*(f: FnInfo): (seq[XLangNode], Option[XLangNode]) =
  ## The parameter type nodes (`nil` where untyped) and the result type node
  ## a fn was declared with, the receiver left out.
  var ps: seq[XLangNode]
  var ret: Option[XLangNode]
  case f.node.kind
  of xnkFuncDecl:
    ps = f.node.params
    ret = f.node.returnType
  of xnkMethodDecl:
    ps = f.node.mparams
    ret = f.node.mreturnType
  else: discard
  var types: seq[XLangNode]
  for i, p in ps:
    if p.kind != xnkParameter: continue
    if f.kind == fkMethod and i == 0 and p.paramName in ["self", "cls", "this"]: continue
    types.add(if p.paramType.isSome: p.paramType.get else: nil)
  (types, ret)

proc unify*(m: Model, node: XLangNode, t: TType, vars: seq[string],
            bound: var Table[string, TType]) =
  ## Bind the type variables `node` (a declared type) mentions from `t`,
  ## the type a value in its place has: `List<T>` against `Seq[str]` binds
  ## `T` to `str`. A binding already made stands.
  if node.isNil or t.isNil or not t.isKnown: return
  case node.kind
  of xnkNamedType:
    if node.typeName in vars and node.typeName notin bound: bound[node.typeName] = t
  of xnkGenericType:
    let g = node.genericArgs
    let shape = m.mapType(node)
    if shape.kind == tkSeq and t.kind == tkSeq and g.len >= 1:
      m.unify(g[0], t.elem, vars, bound)
    elif shape.kind == tkMap and t.kind == tkMap and g.len >= 2:
      m.unify(g[0], t.key, vars, bound)
      m.unify(g[1], t.elem, vars, bound)
    elif shape.kind == tkOpt and t.kind == tkOpt and g.len >= 1:
      m.unify(g[0], t.elem, vars, bound)
  of xnkArrayType:
    if t.kind == tkSeq: m.unify(node.elementType, t.elem, vars, bound)
  else: discard

proc typeLabel(t: TType): string =
  ## A type as a name part: `Map[Parity, str]` → `MapParityStr`.
  var part = ""
  for c in $t:
    if c in {'a'..'z', 'A'..'Z', '0'..'9'}: part.add c
    else:
      if part.len > 0: result.add typeName(part)
      part = ""
  if part.len > 0: result.add typeName(part)

proc instantiate*(m: Model, f: FnInfo, bound: Table[string, TType]): FnInfo =
  ## Generic fn `f` with its type parameters bound: Tuck cannot infer a type
  ## parameter that only the result mentions (`newHashMap<T, D>()`), so each
  ## use calls a copy of its own. The copy's body is emitted with `bound`
  ## in force (`typeParams`), so the types inside it are concrete too.
  var key = ""
  for v in f.typeVars: key.add "|" & $bound.getOrDefault(v, tUnknown)
  if key in f.instances: return f.instances[key]
  let saved = m.typeParams
  for k, v in bound: m.typeParams[k] = v
  let (ps, ret) = f.srcSignature
  var params = f.params
  for i in 0 ..< min(params.len, ps.len):
    if ps[i] != nil: params[i].typ = m.mapType(ps[i])
  let rt = if ret.isSome: m.mapType(ret.get) else: f.ret
  m.typeParams = saved
  result = FnInfo(src: f.src, kind: f.kind, owner: f.owner, params: params, ret: rt,
                  body: f.body, node: f.node, selfName: f.selfName,
                  selfByValue: f.selfByValue, bound: bound)
  var suffix = ""
  for v in f.typeVars: suffix.add typeLabel(bound.getOrDefault(v, tUnknown))
  result.name = m.taken.fresh(f.name & suffix)
  f.instances[key] = result
  m.newInstances.add result   # emitted, then placed, by the emitter

proc placeInstances*(m: Model) =
  ## Put the instances made so far where their template was declared.
  for f in m.newInstances:
    if f.owner != nil:
      if f.kind == fkMethod: f.owner.methods.add f
      else: f.owner.statics.add f
    else:
      m.fns.mgetOrPut(f.src & " " & f.name, @[]).add f
  m.newInstances = @[]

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
  if ti.kind == tyInterface:
    # an interface's property is a getter (and setter) its objects implement
    let empty = XLangNode(kind: xnkBlockStmt)
    ti.methods.add m.newFn(fkMethod, ti, p.extPropName, @[], t, empty, p)
    if p.extPropHasSetter:
      let prm = ParamInfo(src: "value", name: "value", typ: t)
      ti.methods.add m.newFn(fkMethod, ti, "set" & p.extPropName, @[prm], tVoid, empty, p)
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

proc typeEquals(m: Model, ti: TypeInfo, f: FnInfo, params: seq[XLangNode]) =
  ## Java's `equals(Object o)` compares like with like (its body tests
  ## `getClass()` or `instanceof` first): its parameter is the class itself.
  if m.sourceLang != "java" or f.src != "equals" or params.len != 1 or f.kind != fkMethod:
    return
  let p = params[0]
  if p.kind == xnkParameter and p.paramType.isSome and
     p.paramType.get.kind == xnkNamedType and p.paramType.get.typeName in ["Object", "java.lang.Object"]:
    f.params[0].typ = named(ti.name)

proc withCtorKind*(m: Model, t: TType, init: XLangNode): TType =
  ## `Set<T> s = new TreeSet<>()`: the interface says what is read, the class
  ## what each call does (a TreeSet's `add` keeps its order, a Stack's `push`
  ## is at its end). `t` with the constructed class's kind, where it has one.
  if t.isNil or t.kind != tkSeq or init.isNil or init.kind != xnkCallExpr or
     not init.isConstructor or init.callee.kind notin {xnkGenericType, xnkNamedType}:
    return t
  let c = m.mapType(init.callee)
  if c.kind == tkSeq and c.name in ["sortedset", "stack"] and c.name != t.name:
    result = seqOf(t.elem)
    result.name = c.name
  else:
    result = t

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
        ti.staticFields.add mem
      return
    let init = if mem.fieldInitializer.isSome: mem.fieldInitializer.get else: nil
    ti.fields.add FieldInfo(src: mem.fieldName, typ: m.withCtorKind(m.mapType(mem.fieldType), init),
                            init: init,
                            isChar: mem.fieldType.isCharType)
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
                    m.retOf(mem.returnType, mem.body), mem.body, mem)
    m.typeEquals(ti, f, mem.params)
    if kind == fkStatic: ti.statics.add f else: ti.methods.add f
  of xnkMethodDecl:
    let f = m.newFn(if mem.methodIsStatic: fkStatic else: fkMethod, ti,
                    mem.methodName, m.paramsOf(mem.mparams, dropSelf = true),
                    m.retOf(mem.mreturnType, mem.mbody), mem.mbody, mem)
    m.typeEquals(ti, f, mem.mparams)
    if f.kind == fkStatic: ti.statics.add f else: ti.methods.add f
  of xnkConstructorDecl:
    # `super(...)` / `this(...)` as the body's first statement (Java, Kotlin's
    # secondary constructors) is the chained constructor, as C#'s `: base(...)`
    # is: run first, inlined
    var body = mem.constructorBody
    var inits = mem.constructorInitializers
    if inits.len == 0 and body != nil and body.kind == xnkBlockStmt and body.blockBody.len > 0:
      var first = body.blockBody[0]
      if first.kind == xnkExpressionStmt: first = first.exprStmtExpr
      if first.kind in {xnkBaseCall, xnkThisCall}:
        inits = @[first]
        body = XLangNode(kind: xnkBlockStmt, blockBody: body.blockBody[1 .. ^1])
    ti.ctors.add m.newFn(fkCtor, ti, "new", m.paramsOf(mem.constructorParams, false),
                         named(ti.name), body, mem)
    ti.ctors[^1].initializers = inits
  of xnkExternal_Property:
    m.collectProperty(ti, mem)
  of xnkClassDecl, xnkStructDecl, xnkInterfaceDecl, xnkEnumDecl,
     xnkExternal_Interface:
    discard   # lifted by declareTypes / collectDecls
  of xnkBlockStmt:
    for x in mem.blockBody: m.collectMember(ti, x)
  of xnkInitializerBlock:
    if mem.initIsStatic: ti.staticInits.add mem.initBody
    else: m.warnings.add "instance initializer block of " & ti.src & " not translated"
  of xnkComment, xnkEmptyStmt, xnkPassStmt, xnkDecorator, xnkAttribute,
     xnkDestructorDecl:
    discard
  else:
    m.warnings.add "member of " & ti.src & " not translated: " & $mem.kind

proc collectDecls(m: Model, decls: seq[XLangNode])

proc collectVariants(m: Model, ti: TypeInfo, d: XLangNode) =
  ## A sum's variants from its declaration, field types mapped as things stand
  ## (an instance's parameters bound in `typeParams`). A `()` field (Rust's
  ## `Ok(())`) holds nothing and is left out.
  var names: NameSet
  for v in d.sumVariants:
    if v.kind != xnkSumVariant: continue
    var vi = VariantInfo(src: v.variantName, isTuple: v.variantIsTuple,
                         name: names.fresh(typeName(v.variantName)))
    for f in v.variantFields:
      if f.kind == xnkFieldDecl:
        let t = m.mapType(f.fieldType)
        if t.kind != tkVoid:
          vi.fields.add FieldInfo(src: f.fieldName, typ: t, isChar: f.fieldType.isCharType)
    ti.variants.add vi

proc nameVariants(m: Model, ti: TypeInfo)

proc instantiate(m: Model, tmpl: TypeInfo, args: seq[TType]): TType =
  ## The sum `tmpl` with `args` for its parameters, declared on first use
  ## (`Result<i32, String>` is `ResultIntStr`). Registered before its fields
  ## are mapped, so a recursive one finds itself.
  var parts: seq[string]
  for a in args: parts.add $a
  let key = tmpl.src & "<" & parts.join(", ") & ">"
  if key in m.instances: return named(m.instances[key].name)
  # from the source name: `Result` is Tuck's own, but `ResultIntStr` is not
  var base = camel(tmpl.src, upperFirstWord = true)
  for a in args:
    base.add typeName(($a).replace("[", "").replace("]", "").replace(", ", "").replace("?", "Opt"))
  if base in TuckReservedTypeNames: base = "X" & base
  if not base.validIdentifier: base = tmpl.name & $m.instances.len
  let ti = TypeInfo(src: tmpl.src, name: m.taken.fresh(base), kind: tySum,
                    node: tmpl.node, generic: tmpl, typeArgs: args)
  m.instances[key] = ti
  let saved = m.typeParams
  m.typeParams = initTable[string, TType]()
  for i, p in tmpl.genericParams: m.typeParams[p] = args[i]
  m.collectVariants(ti, tmpl.node)
  m.typeParams = saved
  if m.named: m.nameVariants(ti)
  named(ti.name)

proc rustResult(): XLangNode =
  ## Rust's `enum Result<T, E> { Ok(T), Err(E) }`, which every file may name.
  proc param(n: string): XLangNode =
    XLangNode(kind: xnkGenericParameter, genericParamName: n)
  proc variant(n, t: string): XLangNode =
    XLangNode(kind: xnkSumVariant, variantName: n, variantIsTuple: true,
              variantFields: @[XLangNode(kind: xnkFieldDecl, fieldName: "0",
                                         fieldType: XLangNode(kind: xnkNamedType, typeName: t))])
  XLangNode(kind: xnkSumTypeDecl, sumName: "Result",
            sumGenericParams: @[param("T"), param("E")],
            sumVariants: @[variant("Ok", "T"), variant("Err", "E")])

proc sortedSetFields(m: Model, ti: TypeInfo, d: XLangNode) =
  ## A field declared a `Set` that the class assigns a `new TreeSet` is a
  ## sorted set: Java's object is the TreeSet, whatever the declared type.
  walkAll(d, proc(k: XLangNode) =
    if k.kind != xnkAsgn or k.asgnRight.kind != xnkCallExpr: return
    let l = k.asgnLeft
    let name = if l.kind == xnkIdentifier: l.identName
               elif l.kind == xnkMemberAccessExpr and l.memberExpr.kind == xnkThisExpr: l.memberName
               else: ""
    if name.len == 0: return
    let t = m.mapType(k.asgnRight.callee)
    if t.kind != tkSeq or t.name != "sortedset": return
    for f in ti.fields.mitems:
      if f.src == name and f.typ.kind == tkSeq and f.typ.name == "set":
        f.typ = seqOf(f.typ.elem)
        f.typ.name = "sortedset")

proc collectType(m: Model, d: XLangNode, src: string) =
  let ti = m.types.getOrDefault(src, nil)
  if ti.isNil: return
  case d.kind
  of xnkClassDecl, xnkStructDecl:
    for b in d.baseTypes:
      let n = baseNameOf(b)
      if n.len > 0: ti.baseNames.add n
    for mem in d.members: m.collectMember(ti, mem)
    m.sortedSetFields(ti, d)
    # nested types are lifted to module level; nothing else is
    var nested: seq[XLangNode]
    for mem in d.members:
      if mem.kind in {xnkClassDecl, xnkStructDecl, xnkInterfaceDecl, xnkEnumDecl,
                      xnkExternal_Interface}:
        nested.add mem
    m.collectDecls(nested)
    for mem in nested:
      let n = case mem.kind
              of xnkEnumDecl: mem.enumName
              of xnkExternal_Interface: mem.extInterfaceName
              else: mem.typeNameDecl
      let inner = m.types.getOrDefault(n, nil)
      if inner != nil and inner != ti and inner.outer.isNil: inner.outer = ti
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
    # a rich enum's (Java) methods are fns over it; its statics are module fns
    for mem in d.enumBody: m.collectMember(ti, mem)
  of xnkSumTypeDecl:
    # a template's own fields are untyped (its parameters are unknown): only
    # its variants' names are read off it. Each instance types its own.
    m.collectVariants(ti, d)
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
    of xnkSumTypeDecl: m.collectType(d, d.sumName)
    of xnkFuncDecl:
      m.addFreeFn m.newFn(fkFree, nil, d.funcName, m.paramsOf(d.params, false),
                          m.retOf(d.returnType, d.body), d.body, d)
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
                          m.retOf(d.mreturnType, d.mbody), d.mbody, d)
          if r.kind == xnkParameter: f.selfName = r.paramName
          f.selfByValue = m.sourceLang == "go" and r.kind == xnkParameter and
                          r.paramType.isSome and
                          r.paramType.get.kind notin {xnkPointerType, xnkReferenceType}
          ti.methods.add f
          continue
      m.addFreeFn m.newFn(fkFree, nil, d.methodName, m.paramsOf(d.mparams, false),
                          m.retOf(d.mreturnType, d.mbody), d.mbody, d)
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

# --- Go constants ---------------------------------------------------------------
# Go evaluates a constant declaration at compile time, and a library is full of
# them (`runeErrorByte0 = t3 | (RuneError >> 12)`). Tuck's `const` takes a
# literal, so the translation evaluates them too: every operator Go allows
# over integer, string and bool constants, conversions to an integer type,
# and `len` of a string constant.

type GoConst = object
  case kind: TKind
  of tkInt: i: BiggestInt
  of tkStr: s: string
  of tkBool: b: bool
  else: discard

proc parseGoInt(raw: string): Option[BiggestInt] =
  var s = raw.replace("_", "")
  try:
    if s.len > 2 and s[0] == '0' and s[1] in {'x', 'X'}: return some(fromHex[BiggestInt](s))
    if s.len > 2 and s[0] == '0' and s[1] in {'b', 'B'}: return some(fromBin[BiggestInt](s))
    if s.len > 2 and s[0] == '0' and s[1] in {'o', 'O'}: return some(fromOct[BiggestInt](s))
    if s.len > 1 and s[0] == '0' and s.allCharsInSet({'0'..'7'}):
      return some(fromOct[BiggestInt]("0o" & s[1 .. ^1]))
    return some(parseBiggestInt(s))
  except ValueError, OverflowDefect:
    # past int64: a Go uint64 constant, held as its bit pattern
    try: return some(cast[BiggestInt](parseBiggestUInt(s)))
    except ValueError, OverflowDefect: return none(BiggestInt)

proc wrapInt*(v: BiggestInt, typeName: string): Option[BiggestInt] =
  ## `v` converted to Go integer type `typeName`: wrapped to its width.
  ## none for a name that is not a sized integer type.
  let (bits, signed) = case typeName
    of "int8": (8, true)
    of "int16": (16, true)
    of "int32", "rune": (32, true)
    of "uint8", "byte": (8, false)
    of "uint16": (16, false)
    of "uint32": (32, false)
    of "int", "int64", "uint", "uint64", "uintptr": (64, true)
    else: (0, false)
  if bits == 0: return none(BiggestInt)
  if bits == 64: return some(v)
  let size = BiggestInt(1) shl bits
  var r = v and (size - 1)
  if signed and r >= size div 2: r -= size
  some(r)

proc foldGo(m: Model, n: XLangNode, depth = 0): Option[GoConst] =
  ## The value of Go constant expression `n`, none when it is not one (or
  ## overflows an int64).
  if n.isNil or depth > 64: return
  case n.kind
  of xnkIntLit:
    let v = parseGoInt(n.literalValue)
    if v.isSome: return some(GoConst(kind: tkInt, i: v.get))
  of xnkCharLit:
    let code = if n.literalValue.len == 0: 0 else: int(n.literalValue.runeAt(0))
    return some(GoConst(kind: tkInt, i: code))
  of xnkStringLit: return some(GoConst(kind: tkStr, s: n.literalValue))
  of xnkBoolLit: return some(GoConst(kind: tkBool, b: n.boolValue))
  of xnkIdentifier:
    if n.identName in m.consts:
      return m.foldGo(m.consts[n.identName].value, depth + 1)
  of xnkArgument: return m.foldGo(n.argValue, depth + 1)
  of xnkCallExpr:
    if n.args.len != 1 or n.callee.kind != xnkIdentifier: return
    let a = m.foldGo(n.args[0], depth + 1)
    if a.isNone: return
    let name = n.callee.identName
    if name == "len" and a.get.kind == tkStr:
      return some(GoConst(kind: tkInt, i: a.get.s.len))
    if a.get.kind == tkInt:
      let w = wrapInt(a.get.i, name)
      if w.isSome: return some(GoConst(kind: tkInt, i: w.get))
    if name == "string" and a.get.kind == tkStr: return a
  of xnkUnaryExpr:
    let a = m.foldGo(n.unaryOperand, depth + 1)
    if a.isNone: return
    let x = a.get
    case n.unaryOp
    of opUnaryPlus: return a
    of opNegate:
      if x.kind == tkInt and x.i != low(BiggestInt): return some(GoConst(kind: tkInt, i: -x.i))
    of opBitNot:
      if x.kind == tkInt: return some(GoConst(kind: tkInt, i: not x.i))
    of opNot:
      if x.kind == tkBool: return some(GoConst(kind: tkBool, b: not x.b))
    else: discard
  of xnkBinaryExpr:
    let a = m.foldGo(n.binaryLeft, depth + 1)
    let b = m.foldGo(n.binaryRight, depth + 1)
    if a.isNone or b.isNone: return
    let x = a.get
    let y = b.get
    if x.kind == tkStr and y.kind == tkStr:
      case n.binaryOp
      of opAdd: return some(GoConst(kind: tkStr, s: x.s & y.s))
      of opEqual: return some(GoConst(kind: tkBool, b: x.s == y.s))
      of opNotEqual: return some(GoConst(kind: tkBool, b: x.s != y.s))
      else: return
    if x.kind == tkBool and y.kind == tkBool:
      case n.binaryOp
      of opLogicalAnd: return some(GoConst(kind: tkBool, b: x.b and y.b))
      of opLogicalOr: return some(GoConst(kind: tkBool, b: x.b or y.b))
      else: return
    if x.kind != tkInt or y.kind != tkInt: return
    let (i, j) = (x.i, y.i)
    template int(v: BiggestInt): untyped = some(GoConst(kind: tkInt, i: v))
    template bool(v: bool): untyped = some(GoConst(kind: tkBool, b: v))
    try:
      case n.binaryOp
      of opAdd: return int(i + j)
      of opSub: return int(i - j)
      of opMul: return int(i * j)
      of opDiv, opIntDiv:
        if j != 0: return int(i div j)
      of opMod:
        if j != 0: return int(i mod j)
      of opBitAnd: return int(i and j)
      of opBitOr: return int(i or j)
      of opBitXor: return int(i xor j)
      of opBitAndNot: return int(i and not j)
      of opShiftLeft:
        if j >= 0 and j < 63 and (i shl j) shr j == i: return int(i shl j)
      of opShiftRight:
        if j >= 0: return int(if j >= 63: (if i < 0: -1 else: 0) else: i shr j)
      of opEqual: return bool(i == j)
      of opNotEqual: return bool(i != j)
      of opLess: return bool(i < j)
      of opLessEqual: return bool(i <= j)
      of opGreater: return bool(i > j)
      of opGreaterEqual: return bool(i >= j)
      else: discard
    except OverflowDefect:
      return
  else: discard

proc foldGoInt*(m: Model, n: XLangNode): Option[BiggestInt] =
  ## The value of Go integer constant expression `n`, if it is one.
  let c = m.foldGo(n)
  if c.isSome and c.get.kind == tkInt: some(c.get.i) else: none(BiggestInt)

proc goConstLiteral(c: GoConst): XLangNode =
  case c.kind
  of tkInt:
    if c.i < 0:
      XLangNode(kind: xnkUnaryExpr, unaryOp: opNegate,
                unaryOperand: XLangNode(kind: xnkIntLit, literalValue: ($c.i)[1 .. ^1]))
    else: XLangNode(kind: xnkIntLit, literalValue: $c.i)
  of tkStr: XLangNode(kind: xnkStringLit, literalValue: c.s)
  else: XLangNode(kind: xnkBoolLit, boolValue: c.b)

proc foldGoConsts(m: Model) =
  ## Go `const` declarations whose values are expressions, evaluated into
  ## module consts. Declaration order does not matter in Go, so this runs to
  ## a fixed point.
  if m.sourceLang != "go": return
  var changed = true
  while changed:
    changed = false
    var keep: seq[XLangNode]
    for g in m.globals:
      if g.kind == xnkConstDecl and g.initializer.isSome:
        let c = m.foldGo(g.initializer.get)
        if c.isSome:
          m.addConst(g.declName, g.declType, goConstLiteral(c.get), nil)
          changed = true
          continue
      keep.add g
    m.globals = keep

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

proc staticRefs(n: XLangNode, ti: TypeInfo, names: HashSet[string]): HashSet[string] =
  ## The statics of `ti` among `names` that `n` reads or writes, bare or
  ## qualified (`Base32.characters`).
  var r: HashSet[string]
  walkAll(n, proc(k: XLangNode) =
    if k.kind == xnkIdentifier and k.identName in names: r.incl k.identName
    elif k.kind == xnkMemberAccessExpr and k.memberName in names and
         k.memberExpr.kind == xnkIdentifier and k.memberExpr.identName == ti.src:
      r.incl k.memberName)
  r

proc unqualifyStatics(n: var XLangNode, ti: TypeInfo, names: HashSet[string]) =
  ## `Base32.characters` → `characters`: inside a promoted static's own fn
  ## the statics it replays are locals.
  let cls = ti.src
  visit(n, proc(x: var XLangNode) =
    if x.kind == xnkMemberAccessExpr and x.memberName in names and
       x.memberExpr.kind == xnkIdentifier and x.memberExpr.identName == cls:
      x = XLangNode(kind: xnkIdentifier, identName: x.memberName))

proc promoteStatics*(m: Model, written: HashSet[string]) =
  ## A static field nothing but its own initializer and the type's
  ## `static { }` blocks writes is a table computed once in the source. Tuck
  ## has no module state, so it becomes a static fn of no parameters that
  ## computes it: the statics it depends on are declared as locals (with
  ## their initializers, in declaration order), the static blocks that touch
  ## any of them are replayed, and the field is returned. Each read calls the
  ## fn, which recomputes the table: the value is the same, the time is not.
  ## A static written anywhere else is state, and stays in `staticVars`.
  # members are named by now (assignNames ran first), and a fn shares the
  # call namespace with every type's fields and methods
  var memberNames: HashSet[string]
  for ti in m.types.values:
    for fld in ti.fields: memberNames.incl fld.name
    for f in ti.methods: memberNames.incl f.name
  for ti in m.types.values:
    if ti.staticFields.len == 0: continue
    var all: HashSet[string]
    for f in ti.staticFields: all.incl f.fieldName
    var keep: seq[string]
    for target in ti.staticFields:
      let tname = target.fieldName
      if tname in written or (target.fieldInitializer.isNone and ti.staticInits.len == 0):
        keep.add tname
        continue
      # the statics `target` depends on, and the blocks that compute them
      var need = toHashSet([tname])
      var blocks: seq[bool] = newSeq[bool](ti.staticInits.len)
      var changed = true
      while changed:
        changed = false
        for f in ti.staticFields:
          if f.fieldName in need and f.fieldInitializer.isSome:
            for r in staticRefs(f.fieldInitializer.get, ti, all):
              if r notin need: need.incl r; changed = true
        for i, b in ti.staticInits:
          let refs = staticRefs(b, ti, all)
          if not blocks[i] and (refs * need).len > 0:
            blocks[i] = true; changed = true
          if blocks[i]:
            for r in refs:
              if r notin need: need.incl r; changed = true
      var stmts: seq[XLangNode]
      for f in ti.staticFields:
        if f.fieldName notin need: continue
        var d = XLangNode(kind: xnkVarDecl, declName: f.fieldName, declType: some(f.fieldType))
        if f.fieldInitializer.isSome:
          var v: XLangNode
          deepCopy(v, f.fieldInitializer.get)
          unqualifyStatics(v, ti, need)
          d.initializer = some(v)
        stmts.add d
      for i, b in ti.staticInits:
        if not blocks[i]: continue
        var c: XLangNode
        deepCopy(c, b)
        unqualifyStatics(c, ti, need)
        if c.kind == xnkBlockStmt: stmts.add c.blockBody else: stmts.add c
      stmts.add XLangNode(kind: xnkReturnStmt,
                          returnExpr: some(XLangNode(kind: xnkIdentifier, identName: tname)))
      let f = m.newFn(fkStatic, ti, tname, @[], m.mapType(target.fieldType),
                      XLangNode(kind: xnkBlockStmt, blockBody: stmts), target)
      f.isGlobal = true
      # named as assignNames names a static
      let plain = valueName(tname)
      f.name = if plain notin m.taken and plain notin libFieldNames() and
                  plain notin memberNames and not m.fns.hasKey(tname): m.taken.fresh(plain)
               else: m.taken.fresh(valueName(ti.name) & typeName(tname))
      ti.statics.add f
    ti.staticVars = keep

# =============================================================================
# Inheritance flattening and conformance
# =============================================================================

proc sameSignature(a, b: FnInfo): bool =
  a.src == b.src and a.params.len == b.params.len

proc callsSuper(ti: TypeInfo, name: string): bool =
  ## Whether a method of `ti`'s own calls `super.name(...)`.
  for f in ti.methods:
    if f.body.isNil: continue
    var found = false
    walkAll(f.body, proc (k: XLangNode) =
      if k.kind == xnkMemberAccessExpr and k.memberName == name and
         k.memberExpr != nil and k.memberExpr.kind == xnkBaseExpr: found = true)
    if found: return true
  false

proc hasDefaultBody(f: FnInfo): bool =
  ## An interface method with a body of its own, not an abstract signature.
  f.node != nil and f.node.kind == xnkMethodDecl and not f.node.methodIsAbstract and
    f.body != nil and f.body.kind == xnkBlockStmt and f.body.blockBody.len > 0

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
          elif bm.body != nil and bm.body.kind == xnkBlockStmt and bm.body.blockBody.len > 0 and
               not (bm.node != nil and bm.node.kind == xnkMethodDecl and bm.node.methodIsAbstract) and
               not bm.src.startsWith("super.") and ti.callsSuper(bm.src):
            # kept for `super.m()`, which runs the base's body on this object
            let sup = bm.copyFn(ti)
            sup.src = "super." & bm.src   # named by assignNames, as `superLabel`
            inheritedMethods.add sup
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
      if ti.kind == tyObject:
        # a default method (a Scala trait's `def name = "shape"`, a Java
        # `default`): the object's own, unless it overrides it
        for bm in b.methods:
          if not bm.hasDefaultBody: continue
          var overridden = false
          for own in ti.methods & inheritedMethods:
            if own.sameSignature(bm): overridden = true
          if not overridden: inheritedMethods.add bm.copyFn(ti)
    of tyEnum, tySum: discard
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

proc nameVariants(m: Model, ti: TypeInfo) =
  ## A payload field is named per variant (a positional one `v0`, `v1`,
  ## ...), but within one sum a name keeps one type: Tuck's recursive-sum
  ## lowering takes a field name for a handle in every variant once one
  ## variant's field of that name recurs, and its build then fails.
  var typeOfName: Table[string, string]
  for v in ti.variants.mitems:
    var payload: NameSet
    for fld in v.fields.mitems:
      var base = if v.isTuple: "v" & fld.src else: valueName(fld.src)
      if base in m.taken: base = base & "Value"
      let ts = $fld.typ
      if base in typeOfName and typeOfName[base] != ts:
        base = base & typeName(ts.replace("[", "").replace("]", "").replace(", ", "").replace("?", "Opt"))
      fld.name = payload.fresh(base)
      if fld.name notin typeOfName: typeOfName[fld.name] = ts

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
  # a fn steps around the names the helpers read as fields; a local or a
  # member may still take one
  var fieldOnly: seq[string]
  for n in libFieldNames():
    if n notin m.taken:
      fieldOnly.add n
      m.taken.incl n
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
  for n in fieldOnly: m.taken.excl n
  # members, once every module-level name is settled: a field shares the
  # call namespace with module fns, and with every type's methods (Tuck
  # refuses field `hash` of one object beside method `hash` of another), so
  # it steps around them
  var methodNames: HashSet[string]
  for ti in m.types.values:
    for f in ti.methods: methodNames.incl memberName(f.src)
  for ti in m.types.values:
    var members: NameSet
    for fld in ti.fields.mitems:
      var base = valueName(fld.src)
      if base in m.taken or base in methodNames: base = base & "Value"
      fld.name = members.fresh(base)
    m.nameVariants(ti)
    for n in fieldOnly: members.incl n   # a method is a fn: as above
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
  if m.sourceLang == "rust":
    decls.add rustResult()   # a file's own `Result` comes first and wins
  m.declareTypes(decls)
  m.collectDecls(decls)
  m.foldGoConsts()
  for ti in m.types.values: m.flatten(ti)
  m.resolveConformance()
  m.assignNames()
  for ti in m.instances.values: m.nameVariants(ti)
  m.named = true
  # interface members are named by their implementers' contract names
  for ti in m.types.values:
    if ti.kind == tyObject:
      for f in ti.methods:
        for iface in ti.ifaces:
          for im in iface.methods:
            if im.src == f.src and im.params.len == f.params.len:
              f.name = im.name
