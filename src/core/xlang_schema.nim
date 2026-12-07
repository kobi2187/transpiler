## The XLang schema, read off `XLangNode` itself, and a checker for the JSON a
## parser writes (`.xljs`).
##
## Every parser is a separate program in its own language, so nothing but this
## check keeps its output in step with `xlangtypes.nim`. The loader runs it
## before decoding (`jsontoxlangtypes.parseXLangJson`): an unknown kind, an
## unknown field, or a value of the wrong shape is reported with its JSON path,
## all of them at once. A field the producer leaves out is not an error (the
## loader fills it with its zero value); a field it spells wrong is, because
## that zero value would silently replace what it meant.

import std/[json, macros, tables, strutils, options, sets]
import xlangtypes

type
  FieldShape* = enum
    fsNode        ## XLangNode
    fsNodes       ## seq[XLangNode]
    fsOptNode     ## Option[XLangNode]
    fsString      ## string
    fsOptString   ## Option[string]
    fsStrings     ## seq[string]
    fsBool        ## bool
    fsOptBool     ## Option[bool]
    fsInt         ## int
    fsBinaryOp    ## BinaryOp
    fsUnaryOp     ## UnaryOp
    fsImportKind  ## ImportKind
    fsBranches    ## seq[tuple[condition, body: XLangNode]]
    fsBindings    ## seq[ImportBinding]
    fsOther       ## anything else: only checked to be present-or-absent

macro buildSchema(T: typedesc): untyped =
  ## `{kind: {field: shape}}` for every variant branch of `T`.
  proc shapeOf(t: NimNode): NimNode =
    let s = t.repr.replace(" ", "")
    let name =
      case s
      of "XLangNode": "fsNode"
      of "seq[XLangNode]": "fsNodes"
      of "Option[XLangNode]": "fsOptNode"
      of "string": "fsString"
      of "Option[string]": "fsOptString"
      of "seq[string]": "fsStrings"
      of "bool": "fsBool"
      of "Option[bool]": "fsOptBool"
      of "int": "fsInt"
      of "BinaryOp": "fsBinaryOp"
      of "UnaryOp": "fsUnaryOp"
      of "ImportKind": "fsImportKind"
      of "seq[ImportBinding]": "fsBindings"
      else:
        if s.startsWith("seq[tuple[condition:XLangNode,body:XLangNode]]"): "fsBranches"
        else: "fsOther"
    ident(name)
  var impl = getTypeImpl(T)[1]            # typedesc[XLangNode] -> XLangNode
  impl = getTypeImpl(impl)                # ref object
  if impl.kind == nnkRefTy: impl = getTypeImpl(impl[0])
  let recList = impl[2]
  var recCase: NimNode = nil
  for n in recList:
    if n.kind == nnkRecCase: recCase = n
  result = newStmtList()
  let tbl = genSym(nskVar, "schema")
  result.add quote do:
    var `tbl` = initTable[XLangNodeKind, Table[string, FieldShape]]()
  for i in 1 ..< recCase.len:
    let br = recCase[i]
    if br.kind != nnkOfBranch: continue
    var fields = newSeq[(string, NimNode)]()
    let body = br[^1]
    proc collect(n: NimNode, fields: var seq[(string, NimNode)]) =
      case n.kind
      of nnkRecList:
        for c in n: collect(c, fields)
      of nnkIdentDefs:
        for j in 0 ..< n.len - 2:
          var nm = n[j]
          if nm.kind == nnkPostfix: nm = nm[1]
          if nm.kind == nnkPragmaExpr: nm = nm[0]
          fields.add ($nm, shapeOf(n[^2]))
      of nnkSym:
        discard
      else: discard
    collect(body, fields)
    for j in 0 ..< br.len - 1:
      let k = br[j]
      var inner = newStmtList()
      let ft = genSym(nskVar, "fields")
      inner.add quote do:
        var `ft` = initTable[string, FieldShape]()
      for (nm, sh) in fields:
        let lit = newLit(nm)
        inner.add quote do:
          `ft`[`lit`] = `sh`
      inner.add quote do:
        `tbl`[`k`] = `ft`
      result.add newBlockStmt(inner)
  result.add tbl

let xlangSchema* = buildSchema(XLangNode)
  ## Every kind's fields and their shapes.

const commonFields = ["kind", "id", "parentId"]

proc shapeError(shape: FieldShape, v: JsonNode): string =
  ## "" when `v` fits `shape`, else what is wrong.
  template want(cond: bool, what: string): string =
    (if cond: "" else: "expected " & what & ", got " & $v.kind)
  case shape
  of fsNode: want(v.kind in {JObject, JNull}, "a node")   # null: an abstract body
  of fsOptNode: want(v.kind in {JObject, JNull}, "a node or null")
  of fsNodes: want(v.kind == JArray, "an array of nodes")
  of fsString: want(v.kind == JString, "a string")
  of fsOptString: want(v.kind in {JString, JNull}, "a string or null")
  of fsStrings: want(v.kind == JArray, "an array of strings")
  of fsBool: want(v.kind == JBool, "a bool")
  of fsOptBool: want(v.kind in {JBool, JNull}, "a bool or null")
  of fsInt: want(v.kind == JInt, "an int")
  of fsBinaryOp, fsUnaryOp, fsImportKind:
    if v.kind != JString: return "expected an operator name, got " & $v.kind
    try:
      case shape
      of fsBinaryOp: discard parseEnum[BinaryOp](v.getStr)
      of fsUnaryOp: discard parseEnum[UnaryOp](v.getStr)
      else: discard parseEnum[ImportKind](v.getStr)
      ""
    except ValueError:
      "unknown " & ($shape)[2 .. ^1] & " `" & v.getStr & "`"
  of fsBranches: want(v.kind == JArray, "an array of {condition, body}")
  of fsBindings: want(v.kind == JArray, "an array of import bindings")
  of fsOther: ""

proc checkNode(j: JsonNode, path: string, problems: var seq[string]) =
  case j.kind
  of JArray:
    for i, x in j.elems: checkNode(x, path & "[" & $i & "]", problems)
  of JObject:
    if not j.hasKey("kind"):
      # elif branches ({condition, body}) and import bindings are not nodes
      for k, v in j.pairs: checkNode(v, path & "." & k, problems)
      return
    let kindStr = j["kind"].getStr
    var kind: XLangNodeKind
    try:
      kind = parseEnum[XLangNodeKind](kindStr)
    except ValueError:
      problems.add path & ": unknown kind `" & kindStr & "`"
      return
    let fields = xlangSchema.getOrDefault(kind)
    for k, v in j.pairs:
      if k in commonFields: continue
      if k notin fields:
        problems.add path & ": " & kindStr & " has no field `" & k & "`"
        continue
      let e = shapeError(fields[k], v)
      if e.len > 0:
        problems.add path & "." & k & ": " & e
      checkNode(v, path & "." & k, problems)
  else: discard

proc checkSchema*(j: JsonNode): seq[string] =
  ## Every place `j` departs from the XLang schema, each with its JSON path.
  checkNode(j, "$", result)

const DeclBodies* = ["body", "mbody", "constructorBody", "destructorBody"]
  ## a declaration without its body (an interface or abstract method, an
  ## extern) is still a declaration: these may be absent

proc requiredNodesMissing*(j: JsonNode): seq[string] =
  ## Fields of shape `fsNode` (a node, not optional) that are absent or null:
  ## the loader fills them with nil, which a later stage dereferences.
  proc walk(j: JsonNode, path: string, acc: var seq[string]) =
    case j.kind
    of JArray:
      for i, x in j.elems: walk(x, path & "[" & $i & "]", acc)
    of JObject:
      if j.hasKey("kind"):
        try:
          let kind = parseEnum[XLangNodeKind](j["kind"].getStr)
          for f, sh in xlangSchema.getOrDefault(kind).pairs:
            if sh == fsNode and f notin DeclBodies and
               (not j.hasKey(f) or j[f].kind == JNull):
              acc.add path & ": " & $kind & "." & f & " is missing"
        except ValueError: discard
      for k, v in j.pairs: walk(v, path & "." & k, acc)
    else: discard
  walk(j, "$", result)
