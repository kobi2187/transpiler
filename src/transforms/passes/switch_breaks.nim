## A `break` inside a switch case leaves the switch. Once a pass lowers the
## switch to an if-chain, or the backend writes it as a `case` (which takes
## no `break`), that `break` would leave the enclosing loop instead. These
## helpers keep its meaning: a trailing `break` is the case's end and is
## dropped, and any other `break` aimed at the switch becomes `break L` out
## of a block labelled L around the lowered switch.

import core/xlangtypes
import options

var switchLabels = 0

proc freshSwitchLabel*(): string =
  ## A label no source program uses.
  inc switchLabels
  "xlSwitch" & $switchLabels

proc withoutTrailingBreak*(body: XLangNode): XLangNode =
  ## `body` without a final unlabelled `break`: the end of a case.
  if body.isNil: return body
  if body.kind == xnkBreakStmt and body.label.isNone:
    return XLangNode(kind: xnkBlockStmt, blockBody: @[])
  if body.kind == xnkBlockStmt and body.blockBody.len > 0:
    let last = body.blockBody[^1]
    if last.kind == xnkBreakStmt and last.label.isNone:
      return XLangNode(kind: xnkBlockStmt, blockBody: body.blockBody[0 ..< ^1])
  body

proc retargetBreaks*(n: XLangNode, label: string): int =
  ## Gives each unlabelled `break` in `n` that leaves the switch the label
  ## `label`; counts them. Loops and nested switches keep their own breaks,
  ## and a nested fn or lambda its own.
  if n.isNil: return 0
  case n.kind
  of xnkBreakStmt:
    if n.label.isNone:
      n.label = some(label)
      return 1
  of xnkBlockStmt:
    for s in n.blockBody: result += retargetBreaks(s, label)
  of xnkIfStmt:
    result += retargetBreaks(n.ifBody, label)
    for b in n.elifBranches: result += retargetBreaks(b.body, label)
    if n.elseBody.isSome: result += retargetBreaks(n.elseBody.get, label)
  of xnkTryStmt:
    result += retargetBreaks(n.tryBody, label)
    for c in n.catchClauses:
      if c.kind == xnkCatchStmt: result += retargetBreaks(c.catchBody, label)
    if n.finallyClause.isSome:
      let f = n.finallyClause.get
      result += retargetBreaks(if f.kind == xnkFinallyStmt: f.finallyBody else: f, label)
  of xnkLabeledStmt:
    result += retargetBreaks(n.labeledStmt, label)
  else:
    discard   # loops, switches, fns, lambdas: their breaks are their own

proc labelledBlock*(label: string, body: XLangNode): XLangNode =
  ## `block label: body`, which `break label` leaves.
  XLangNode(kind: xnkLabeledStmt, labelName: label, labeledStmt:
    if body.kind == xnkBlockStmt: body else: XLangNode(kind: xnkBlockStmt, blockBody: @[body]))
