## `xnkExternal_Interface` → `xnkInterfaceDecl`. Tuck has interfaces of its
## own (`interface I:` with member fn signatures), so the source construct maps
## onto the common declaration directly.
##
## An interface holds no state, so a property it declares (C#'s
## `string Name { get; }`) is the getter its objects implement, and a setter
## `setName(value)` when it has one: the same names `tuck_property` gives a
## computed property in an object. Whichever of the two passes reaches the
## member first, the property arrives here either whole or already made a
## field, and both become signatures.

import std/options
import core/xlangtypes
import transforms/transform_context

proc accessors(name: string, typ: XLangNode, writable: bool): seq[XLangNode] =
  let empty = XLangNode(kind: xnkBlockStmt)
  result.add XLangNode(kind: xnkFuncDecl, funcName: name, returnType: some(typ),
                       body: empty, funcVisibility: "public")
  if writable:
    result.add XLangNode(kind: xnkFuncDecl, funcName: "set" & name,
                         params: @[XLangNode(kind: xnkParameter, paramName: "value",
                                             paramType: some(typ))],
                         body: empty, funcVisibility: "public")

proc transformTuckInterface*(node: XLangNode, ctx: TransformContext): XLangNode =
  if node.kind != xnkExternal_Interface: return node
  var members: seq[XLangNode]
  for m in node.extInterfaceMembers:
    case m.kind
    of xnkExternal_Property:
      if m.extPropIsStatic or m.extPropType.isNone:
        members.add m
      else:
        members.add accessors(m.extPropName, m.extPropType.get, m.extPropHasSetter)
    of xnkFieldDecl:
      if m.fieldName.len == 0 or m.fieldIsStatic: members.add m   # Go embedding
      else: members.add accessors(m.fieldName, m.fieldType, not m.fieldIsFinal)
    else: members.add m
  XLangNode(kind: xnkInterfaceDecl, typeNameDecl: node.extInterfaceName,
            baseTypes: node.extInterfaceBaseTypes, members: members,
            typeIsPublic: true)
