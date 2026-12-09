## Simple Normalization Transformations
##
## Handles simple, straightforward transformations:
## - Remove pass statements (Python)
## - Normalize empty blocks
## - Clean up redundant constructs

import core/xlangtypes
import transforms/transform_context
import options

proc transformNormalizeSimple*(node: XLangNode, ctx: TransformContext): XLangNode =
  ## Simple normalizations: a block that only holds a block is that block;
  ## `unless c` is `if not c`, `until c` is `while not c`. (Python's `pass`
  ## the Nim backend converts itself; `with` is tpWithToDefer's.)
  case node.kind
  of xnkBlockStmt:
    # Normalize blocks: remove nested single-statement blocks
    if node.blockBody.len == 1:
      let child = node.blockBody[0]
      # If single child is also a block, unwrap it
      if child.kind == xnkBlockStmt:
        result = child
      else:
        result = node
    elif node.blockBody.len == 0:
      # Empty block - could be pass statement result
      result = node
    else:
      result = node

  of xnkExternal_Unless:
    # Ruby: unless x → if not x
    result = XLangNode(
      kind: xnkIfStmt,
      ifCondition: XLangNode(
        kind: xnkUnaryExpr,
        unaryOp: opNot,
        unaryOperand: transformNormalizeSimple(node.extUnlessCondition, ctx)
      ),
      ifBody: transformNormalizeSimple(node.extUnlessBody, ctx),
      elseBody: none(XLangNode)
    )

  of xnkExternal_Until:
    # repeat...until x → while not x
    result = XLangNode(
      kind: xnkWhileStmt,
      whileCondition: XLangNode(
        kind: xnkUnaryExpr,
        unaryOp: opNot,
        unaryOperand: transformNormalizeSimple(node.extUntilCondition, ctx)
      ),
      whileBody: transformNormalizeSimple(node.extUntilBody, ctx)
    )

  else:
    result = node
