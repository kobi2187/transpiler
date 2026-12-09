## `xnkExternal_Property` → the members a Tuck object can hold.
##
## An auto-property (`int X { get; set; } = 5`) is plain state: a field. A
## computed one becomes member functions: the getter takes the property's own
## name, so a read `obj.X` still names it (the Tuck emitter calls a zero-
## parameter member read as a field), and the setter is `setX(value)`. A
## static property becomes a static field, which the emitter treats like any
## other static.
##
## The shared `property_to_procs` pass instead introduces `_x` backing fields
## and `getX`/`setX` procs for every property, auto ones included.

import std/options
import core/xlangtypes
import transforms/transform_context

proc asBlock(n: XLangNode): XLangNode =
  if n.kind == xnkBlockStmt: n else: XLangNode(kind: xnkBlockStmt, blockBody: @[n])

proc transformTuckProperty*(node: XLangNode, ctx: TransformContext): XLangNode =
  if node.kind != xnkExternal_Property: return node
  let typ = if node.extPropType.isSome: node.extPropType.get
            else: XLangNode(kind: xnkNamedType, typeName: "auto")
  let isAuto = node.extPropGetterBody.isNone and node.extPropSetterBody.isNone
  if isAuto or node.extPropIsStatic:
    return XLangNode(kind: xnkFieldDecl, fieldName: node.extPropName, fieldType: typ,
                     fieldInitializer: node.extPropInitializer,
                     fieldIsStatic: node.extPropIsStatic,
                     fieldIsFinal: not node.extPropHasSetter,
                     fieldIsPublic: node.extPropVisibility == "public")
  var members: seq[XLangNode]
  if node.extPropGetterBody.isSome:
    var body = node.extPropGetterBody.get
    if body.kind != xnkBlockStmt:
      body = XLangNode(kind: xnkBlockStmt,
                       blockBody: @[XLangNode(kind: xnkReturnStmt, returnExpr: some(body))])
    members.add XLangNode(kind: xnkFuncDecl, funcName: node.extPropName,
                          returnType: some(typ), body: body,
                          funcVisibility: node.extPropVisibility)
  if node.extPropSetterBody.isSome:
    members.add XLangNode(kind: xnkFuncDecl, funcName: "set" & node.extPropName,
                          params: @[XLangNode(kind: xnkParameter, paramName: "value",
                                              paramType: some(typ))],
                          body: node.extPropSetterBody.get.asBlock,
                          funcVisibility: node.extPropVisibility)
  if members.len == 1: members[0]
  else: XLangNode(kind: xnkBlockStmt, blockBody: members)
