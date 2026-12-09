## Switch with Fallthrough Transformation
##
## Transforms: switch with fallthrough → if-elif chain
## Because Nim's case statement doesn't support fallthrough

import core/xlangtypes
import transforms/transform_context
import options
import switch_breaks

proc mergeBlocks(body1, body2: XLangNode): XLangNode =
  ## Merge two block statements into one
  var stmts: seq[XLangNode] = @[]

  # Add statements from first block
  if body1.kind == xnkBlockStmt:
    stmts.add(body1.blockBody)
  else:
    stmts.add(body1)

  # Add statements from second block
  if body2.kind == xnkBlockStmt:
    stmts.add(body2.blockBody)
  else:
    stmts.add(body2)

  result = XLangNode(kind: xnkBlockStmt, blockBody: stmts)

proc buildOrCondition(switchExpr: XLangNode, values: seq[XLangNode]): XLangNode =
  ## Build: x == val1 or x == val2 or x == val3
  if values.len == 0:
    # Shouldn't happen, but handle it
    return XLangNode(kind: xnkBoolLit, boolValue: false)

  if values.len == 1:
    return XLangNode(
      kind: xnkBinaryExpr,
      binaryOp: opEqual,
      binaryLeft: switchExpr,
      binaryRight: values[0]
    )

  # Build chain of 'or' expressions
  var condition = XLangNode(
    kind: xnkBinaryExpr,
    binaryOp: opEqual,
    binaryLeft: switchExpr,
    binaryRight: values[0]
  )

  for i in 1..<values.len:
    let nextCond = XLangNode(
      kind: xnkBinaryExpr,
      binaryOp: opEqual,
      binaryLeft: switchExpr,
      binaryRight: values[i]
    )

    condition = XLangNode(
      kind: xnkBinaryExpr,
      binaryOp: opLogicalOr,
      binaryLeft: condition,
      binaryRight: nextCond
    )

  result = condition

proc transformSwitchFallthrough*(node: XLangNode, ctx: TransformContext): XLangNode =
  ## A switch whose cases fall through becomes an if-chain (Nim's `case`
  ## has no fallthrough). Either way, a `break` inside a case keeps leaving
  ## the switch: a trailing one is the case's end and goes, any other
  ## becomes `break L` out of a block labelled L around it.
  if node.kind != xnkSwitchStmt:
    return node

  var hasFallthrough = false
  for caseNode in node.switchCases:
    if caseNode.kind == xnkCaseClause and caseNode.caseFallthrough:
      hasFallthrough = true

  let label = freshSwitchLabel()
  if not hasFallthrough:
    # Nim's `case` can hold it; its breaks still leave only the switch
    var retargeted = 0
    for c in node.switchCases:
      if c.kind == xnkCaseClause:
        c.caseBody = withoutTrailingBreak(c.caseBody)
        retargeted += retargetBreaks(c.caseBody, label)
      elif c.kind == xnkDefaultClause:
        c.defaultBody = withoutTrailingBreak(c.defaultBody)
        retargeted += retargetBreaks(c.defaultBody, label)
    if retargeted == 0: return node
    return labelledBlock(label, node)

  var ifNodes: seq[XLangNode] = @[]
  var defaultBody: Option[XLangNode] = none(XLangNode)
  var retargeted = 0

  var i = 0
  while i < node.switchCases.len:
    let caseNode = node.switchCases[i]
    if caseNode.kind == xnkDefaultClause:
      let d = withoutTrailingBreak(caseNode.defaultBody)
      retargeted += retargetBreaks(d, label)
      defaultBody = some(d)
      i += 1
      continue
    if caseNode.kind != xnkCaseClause:
      i += 1
      continue
    let condition = buildOrCondition(node.switchExpr, caseNode.caseValues)
    # a case that falls through runs the next case's body too, and so on
    var body = caseNode.caseBody
    if caseNode.caseFallthrough:
      var j = i + 1
      while j < node.switchCases.len:
        let nextCase = node.switchCases[j]
        if nextCase.kind == xnkCaseClause:
          body = mergeBlocks(body, nextCase.caseBody)
          if not nextCase.caseFallthrough:
            break
        elif nextCase.kind == xnkDefaultClause:
          body = mergeBlocks(body, nextCase.defaultBody)
          break
        j += 1
    body = withoutTrailingBreak(body)
    retargeted += retargetBreaks(body, label)
    ifNodes.add(XLangNode(kind: xnkIfStmt, ifCondition: condition, ifBody: body,
                          elseBody: none(XLangNode)))
    i += 1

  if ifNodes.len == 0:
    return if defaultBody.isSome: defaultBody.get else: XLangNode(kind: xnkBlockStmt)

  result = ifNodes[0]
  var current = result
  for k in 1..<ifNodes.len:
    current.elseBody = some(ifNodes[k])
    current = ifNodes[k]
  if defaultBody.isSome:
    current.elseBody = some(defaultBody.get)
  result = if retargeted > 0: labelledBlock(label, result)
           else: XLangNode(kind: xnkBlockStmt, blockBody: @[result])
