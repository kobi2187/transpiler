## `xnkExternal_Interface` → `xnkInterfaceDecl`. Tuck has interfaces of its
## own (`interface I:` with member fn signatures), so the source construct maps
## onto the common declaration directly, members unchanged.

import core/xlangtypes
import transforms/transform_context

proc transformTuckInterface*(node: XLangNode, ctx: TransformContext): XLangNode =
  if node.kind != xnkExternal_Interface: return node
  XLangNode(kind: xnkInterfaceDecl, typeNameDecl: node.extInterfaceName,
            baseTypes: node.extInterfaceBaseTypes, members: node.extInterfaceMembers,
            typeIsPublic: true)
