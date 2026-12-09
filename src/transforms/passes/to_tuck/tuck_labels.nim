## A labeled `break` or `continue` (Go's `break Outer`, Rust's
## `continue 'outer`), lowered for Tuck, whose loops take no labels: a jump
## that names an enclosing loop from inside a nested loop or switch sets a
## flag and leaves the innermost one, and each enclosing level checks the
## flag after the statement it left, until the labeled loop's own body:
##
##   Outer: for ... {            var leaveOuter = false
##     for ... {                 for ...:
##       if c { break Outer }      for ...:
##     }                             if c:
##   }                                 leaveOuter = true
##                                     break
##                                 if leaveOuter:
##                                   break
##
## `continue Outer` does the same with its own flag, which the labeled body
## clears before its `continue`. A jump straight in the labeled body is a
## plain one. A label on anything but a loop or a switch (one a `goto`
## names) is left alone.
##
## It runs before the C-style `for` lowering (the traversal visits a parent
## first), so that lowering still puts the step before the `continue`.

import std/options
import core/xlangtypes
import transforms/transform_context

proc isBreakable(n: XLangNode): bool =
  ## What a plain `break` leaves.
  n != nil and n.kind in {xnkWhileStmt, xnkForeachStmt, xnkDoWhileStmt, xnkExternal_ForStmt,
                          xnkExternal_DoWhile, xnkSwitchStmt, xnkExternal_GoTypeSwitch,
                          xnkExternal_GoTaglessSwitch, xnkExternal_GoSelect}

type Lowering = object
  label: string
  leave, again: string    # the break and continue flags
  usedLeave, usedAgain: bool
  sets: int               # flag sets written so far

proc ident(name: string): XLangNode = XLangNode(kind: xnkIdentifier, identName: name)

proc setAndBreak(flag: string): XLangNode =
  XLangNode(kind: xnkBlockStmt, blockBody: @[
    XLangNode(kind: xnkAsgn, asgnLeft: ident(flag),
              asgnRight: XLangNode(kind: xnkBoolLit, boolValue: true)),
    XLangNode(kind: xnkBreakStmt)])

proc checks(l: Lowering, depth: int): seq[XLangNode] =
  ## After a statement a flag may have left: at the labeled body (`depth`
  ## 0) do what the label asked; deeper, leave this level too.
  if l.usedLeave:
    result.add XLangNode(kind: xnkIfStmt, ifCondition: ident(l.leave),
                         ifBody: XLangNode(kind: xnkBreakStmt))
  if l.usedAgain:
    let act = if depth == 0:
                XLangNode(kind: xnkBlockStmt, blockBody: @[
                  XLangNode(kind: xnkAsgn, asgnLeft: ident(l.again),
                            asgnRight: XLangNode(kind: xnkBoolLit, boolValue: false)),
                  XLangNode(kind: xnkContinueStmt)])
              else: XLangNode(kind: xnkBreakStmt)
    result.add XLangNode(kind: xnkIfStmt, ifCondition: ident(l.again), ifBody: act)

proc rewrite(l: var Lowering, n: var XLangNode, depth: int)

proc rewriteBody(l: var Lowering, n: var XLangNode, depth: int) =
  ## A body as a block, so checks can follow its statements.
  if n.isNil: return
  if n.kind != xnkBlockStmt:
    n = XLangNode(kind: xnkBlockStmt, blockBody: @[n])
  l.rewrite(n, depth)

proc rewrite(l: var Lowering, n: var XLangNode, depth: int) =
  ## `n`, `depth` breakable statements inside the labeled one.
  if n.isNil: return
  case n.kind
  of xnkBreakStmt, xnkContinueStmt:
    if n.label.isNone or n.label.get != l.label: return
    if depth == 0:
      n = if n.kind == xnkBreakStmt: XLangNode(kind: xnkBreakStmt)
          else: XLangNode(kind: xnkContinueStmt)
    elif n.kind == xnkBreakStmt:
      l.usedLeave = true
      inc l.sets
      n = setAndBreak(l.leave)
    else:
      l.usedAgain = true
      inc l.sets
      n = setAndBreak(l.again)
  of xnkBlockStmt:
    var stmts: seq[XLangNode]
    for s in n.blockBody.mitems:
      let before = l.sets
      l.rewrite(s, depth)
      stmts.add s
      if s.isBreakable and l.sets > before: stmts.add l.checks(depth)
    n.blockBody = stmts
  of xnkLabeledStmt:
    l.rewrite(n.labeledStmt, depth)
  of xnkIfStmt:
    l.rewriteBody(n.ifBody, depth)
    for b in n.elifBranches.mitems: l.rewriteBody(b.body, depth)
    if n.elseBody.isSome:
      var b = n.elseBody.get
      l.rewriteBody(b, depth)
      n.elseBody = some(b)
  of xnkMatchStmt:
    # a match arm's `break` is the loop's: not a level of its own
    for a in n.matchArms.mitems:
      if a.kind == xnkMatchArm: l.rewriteBody(a.armBody, depth)
  of xnkWhileStmt, xnkDoWhileStmt: l.rewriteBody(n.whileBody, depth + 1)
  of xnkForeachStmt: l.rewriteBody(n.foreachBody, depth + 1)
  of xnkExternal_DoWhile: l.rewriteBody(n.extDoWhileBody, depth + 1)
  of xnkExternal_ForStmt:
    if n.extForBody.isSome:
      var b = n.extForBody.get
      l.rewriteBody(b, depth + 1)
      n.extForBody = some(b)
  of xnkSwitchStmt:
    for c in n.switchCases.mitems:
      if c.kind == xnkCaseClause: l.rewriteBody(c.caseBody, depth + 1)
      elif c.kind == xnkDefaultClause: l.rewriteBody(c.defaultBody, depth + 1)
  of xnkExternal_GoTypeSwitch:
    for c in n.extGoTypeSwitchCases.mitems:
      if c.kind == xnkExternal_GoTypeCase: l.rewriteBody(c.extTypeCaseBody, depth + 1)
  of xnkExternal_GoTaglessSwitch:
    for c in n.extGoTaglessSwitchCases.mitems:
      if c.kind == xnkCaseClause: l.rewriteBody(c.caseBody, depth + 1)
      elif c.kind == xnkDefaultClause: l.rewriteBody(c.defaultBody, depth + 1)
  else: discard   # an expression, a lambda (its jumps are its own), ...

var labelCounter = 0

proc transformTuckLabels*(node: XLangNode, ctx: TransformContext): XLangNode =
  if node.kind != xnkLabeledStmt or not node.labeledStmt.isBreakable:
    return node
  inc labelCounter
  let suffix = if labelCounter > 1: $labelCounter else: ""
  var l = Lowering(label: node.labelName,
                   leave: "leave_" & node.labelName & suffix,
                   again: "again_" & node.labelName & suffix)
  var s = node.labeledStmt
  # the labeled statement's own body is depth 0: its jumps are plain
  case s.kind
  of xnkWhileStmt, xnkDoWhileStmt: l.rewriteBody(s.whileBody, 0)
  of xnkForeachStmt: l.rewriteBody(s.foreachBody, 0)
  of xnkExternal_DoWhile: l.rewriteBody(s.extDoWhileBody, 0)
  of xnkExternal_ForStmt:
    if s.extForBody.isSome:
      var b = s.extForBody.get
      l.rewriteBody(b, 0)
      s.extForBody = some(b)
  of xnkSwitchStmt:
    for c in s.switchCases.mitems:
      if c.kind == xnkCaseClause: l.rewriteBody(c.caseBody, 0)
      elif c.kind == xnkDefaultClause: l.rewriteBody(c.defaultBody, 0)
  of xnkExternal_GoTypeSwitch:
    for c in s.extGoTypeSwitchCases.mitems:
      if c.kind == xnkExternal_GoTypeCase: l.rewriteBody(c.extTypeCaseBody, 0)
  of xnkExternal_GoTaglessSwitch:
    for c in s.extGoTaglessSwitchCases.mitems:
      if c.kind == xnkCaseClause: l.rewriteBody(c.caseBody, 0)
      elif c.kind == xnkDefaultClause: l.rewriteBody(c.defaultBody, 0)
  else: discard
  var stmts: seq[XLangNode]
  for (used, flag) in [(l.usedLeave, l.leave), (l.usedAgain, l.again)]:
    if used:
      stmts.add XLangNode(kind: xnkVarDecl, declName: flag,
                          declType: some(XLangNode(kind: xnkNamedType, typeName: "bool")),
                          initializer: some(XLangNode(kind: xnkBoolLit, boolValue: false)))
  stmts.add s
  XLangNode(kind: xnkBlockStmt, blockBody: stmts)
