## Transformation pass to lower Go's tagless switch to if-elif-else chains
##
## Go tagless switch:
##   switch {
##   case x > 10:
##     // ...
##   case y < 5:
##     // ...
##   default:
##     // ...
##   }
##
## Becomes:
##   if x > 10:
##     // ...
##   elif y < 5:
##     // ...
##   else:
##     // ...

import core/xlangtypes
import transforms/transform_context
import options
import ../switch_breaks

proc anyOf(conds: seq[XLangNode]): XLangNode =
  ## `case a, b, c:` holds when any of them does
  if conds.len == 0: return XLangNode(kind: xnkBoolLit, boolValue: true)
  result = conds[0]
  for c in conds[1 .. ^1]:
    result = XLangNode(kind: xnkBinaryExpr, binaryOp: opLogicalOr, binaryLeft: result, binaryRight: c)

proc lowerGoTaglessSwitch*(node: XLangNode, ctx: TransformContext): XLangNode =
  ## Convert xnkExternal_GoTaglessSwitch to an if-elif-else chain. A
  ## `fallthrough` runs the next case's body too; a `break` in a case leaves
  ## the switch, so it becomes `break L` out of a block labelled L around
  ## the chain.
  if node.kind != xnkExternal_GoTaglessSwitch:
    return node

  let label = freshSwitchLabel()
  var retargeted = 0
  var ifStmt = XLangNode(kind: xnkIfStmt)
  ifStmt.elifBranches = @[]
  var hasIf = false
  var defaultBody: Option[XLangNode] = none(XLangNode)
  let cases = node.extGoTaglessSwitchCases

  for i, caseNode in cases:
    if caseNode.kind == xnkCaseClause:
      var conds: seq[XLangNode]
      for v in caseNode.caseValues: conds.add lowerGoTaglessSwitch(v, ctx)
      let condition = anyOf(conds)
      var body = lowerGoTaglessSwitch(caseNode.caseBody, ctx)
      if caseNode.caseFallthrough:
        var j = i + 1
        while j < cases.len:
          let next = cases[j]
          let nb = lowerGoTaglessSwitch(
            if next.kind == xnkCaseClause: next.caseBody else: next.defaultBody, ctx)
          body = XLangNode(kind: xnkBlockStmt, blockBody: @[body, nb])
          if next.kind != xnkCaseClause or not next.caseFallthrough: break
          j += 1
      retargeted += retargetBreaks(body, label)
      if not hasIf:
        ifStmt.ifCondition = condition
        ifStmt.ifBody = body
        hasIf = true
      else:
        ifStmt.elifBranches.add((condition: condition, body: body))
    elif caseNode.kind == xnkDefaultClause:
      let d = lowerGoTaglessSwitch(caseNode.defaultBody, ctx)
      retargeted += retargetBreaks(d, label)
      defaultBody = some(d)

  if hasIf:
    ifStmt.elseBody = defaultBody
    return if retargeted > 0: labelledBlock(label, ifStmt) else: ifStmt
  elif defaultBody.isSome():
    return if retargeted > 0: labelledBlock(label, defaultBody.get()) else: defaultBody.get()
  else:
    return XLangNode(kind: xnkBlockStmt, blockBody: @[])

proc transformGoTaglessSwitch*(ast: XLangNode, ctx: TransformContext): XLangNode =
  ## Main entry point for the transformation pass
  result = lowerGoTaglessSwitch(ast, ctx)
