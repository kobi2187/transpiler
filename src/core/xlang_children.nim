## Every child node of an XLang node, read off `XLangNode`'s own fields.
##
## `apply_to_kids.visit` is written by hand and ends in `else: discard`, so a
## kind it does not list (Go's `xnkExternal_Destructure`, for one) hides its
## children from every pass that walks with it. This list is generated from
## the type, so a new field or kind is walked without anyone remembering to.

import std/[macros, options, strutils]
import xlangtypes

macro genChildren(T: typedesc): untyped =
  var impl = getTypeImpl(T)[1]
  impl = getTypeImpl(impl)
  if impl.kind == nnkRefTy: impl = getTypeImpl(impl[0])
  var recCase: NimNode = nil
  for n in impl[2]:
    if n.kind == nnkRecCase: recCase = n
  let node = ident("n")
  let acc = ident("result")
  var cs = nnkCaseStmt.newTree(newDotExpr(node, ident("kind")))
  proc fieldsOf(n: NimNode, out1: var seq[(string, string)]) =
    case n.kind
    of nnkRecList:
      for c in n: fieldsOf(c, out1)
    of nnkIdentDefs:
      let shape = n[^2].repr.replace(" ", "")
      for j in 0 ..< n.len - 2:
        var nm = n[j]
        if nm.kind == nnkPostfix: nm = nm[1]
        if nm.kind == nnkPragmaExpr: nm = nm[0]
        out1.add ($nm, shape)
    else: discard
  for i in 1 ..< recCase.len:
    let br = recCase[i]
    var fields: seq[(string, string)]
    fieldsOf(br[^1], fields)
    var body = newStmtList()
    for (name, shape) in fields:
      let f = newDotExpr(node, ident(name))
      if shape == "XLangNode":
        body.add quote do:
          if `f` != nil: `acc`.add `f`
      elif shape == "seq[XLangNode]":
        body.add quote do:
          for x in `f`:
            if x != nil: `acc`.add x
      elif shape == "Option[XLangNode]":
        body.add quote do:
          if `f`.isSome and `f`.get != nil: `acc`.add `f`.get
      elif shape.startsWith("seq[tuple[condition:XLangNode,body:XLangNode]]"):
        body.add quote do:
          for b in `f`:
            if b.condition != nil: `acc`.add b.condition
            if b.body != nil: `acc`.add b.body
    if body.len == 0: body.add nnkDiscardStmt.newTree(newEmptyNode())
    if br.kind == nnkOfBranch:
      var ob = nnkOfBranch.newTree()
      for j in 0 ..< br.len - 1: ob.add br[j]
      ob.add body
      cs.add ob
    else:
      cs.add nnkElse.newTree(body)
  result = quote do:
    proc children*(`node`: XLangNode): seq[XLangNode] =
      ## The direct children of `n`, in field order; nil fields left out.
      if `node`.isNil: return
      `cs`

genChildren(XLangNode)

proc walkAll*(n: XLangNode, f: proc (k: XLangNode)) =
  ## `f` on `n` and on every node below it.
  if n.isNil: return
  f(n)
  for c in n.children: walkAll(c, f)
