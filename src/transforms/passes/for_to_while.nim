## C-Style For Loop to While Loop Transformation
##
## Transforms: for (init; condition; update) body
## Into:       a range loop when it counts (`for i in a .. b-1`), else
##             `block: init; while condition: body; update` with `update` also
##             placed before every `continue` of the loop, so a `continue` still
##             advances it. The lowering itself is the language-neutral one in
##             to_tuck/tuck_for_loop.nim; this pass adds the scope: the init's
##             variables belong to the loop, and a second loop in the same body
##             may declare the same names.
import core/xlangtypes
import transforms/transform_context
import transforms/passes/to_tuck/tuck_for_loop
import options

proc transformForToWhile*(node: XLangNode, ctx: TransformContext): XLangNode =
  if node.kind != xnkExternal_ForStmt:
    return node
  result = transformTuckForLoop(node, ctx)
  if result.kind == xnkBlockStmt and node.extForInit.isSome:
    # an unnamed labelled statement prints as a plain `block:` scope
    result = XLangNode(kind: xnkLabeledStmt, labelName: "", labeledStmt: result)
