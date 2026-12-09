## C-style `for (init; cond; step) body`, lowered for a target whose loops are
## `for x in range` and `for cond` (Tuck).
##
## A counting loop — `for (i = a; i < b; i++)` whose body never assigns `i` —
## becomes a range loop, `for i in a .. b - 1` (`<=` keeps `b`). Everything else
## becomes `init; while cond: body; step`, with `step` also placed before every
## `continue` that targets this loop: the shared `for_to_while` pass appends
## the step only at the end, so a `continue` there skips it and the loop never
## advances.

import std/options
import core/xlangtypes
import core/apply_to_kids
import transforms/transform_context

proc identName(n: XLangNode): string =
  if n != nil and n.kind == xnkIdentifier: n.identName else: ""

proc stepVar(step: XLangNode): string =
  ## The variable a `++i` / `i++` / `i += 1` / `i = i + 1` step increments by
  ## one, or "".
  if step.isNil: return ""
  case step.kind
  of xnkUnaryExpr:
    if step.unaryOp in {opPreIncrement, opPostIncrement}: return identName(step.unaryOperand)
  of xnkBinaryExpr:
    if step.binaryOp == opAddAssign and step.binaryRight.kind == xnkIntLit and
       step.binaryRight.literalValue == "1":
      return identName(step.binaryLeft)
  of xnkAsgn:
    let r = step.asgnRight
    let v = identName(step.asgnLeft)
    if v.len > 0 and r.kind == xnkBinaryExpr and r.binaryOp == opAdd and
       identName(r.binaryLeft) == v and r.binaryRight.kind == xnkIntLit and
       r.binaryRight.literalValue == "1":
      return v
  of xnkExpressionStmt:
    return stepVar(step.exprStmtExpr)
  else: discard
  ""

proc assignsHere(n: XLangNode, name: string): bool =
  ## Does this node itself assign, increment or decrement `name`?
  case n.kind
  of xnkAsgn: identName(n.asgnLeft) == name
  of xnkUnaryExpr:
    n.unaryOp in {opPreIncrement, opPostIncrement, opPreDecrement,
                  opPostDecrement} and identName(n.unaryOperand) == name
  of xnkBinaryExpr:
    n.binaryOp in {opAddAssign .. opShiftRightUnsignedAssign, opPowAssign,
                   opConcatAssign, opNullCoalesceAssign} and
      identName(n.binaryLeft) == name
  else: false

proc assigns(n: XLangNode, name: string): bool =
  ## Does anything in `n` assign, increment or decrement `name`?
  if n.isNil: return false
  var found = false
  var root = n
  visit(root, proc(k: var XLangNode) =
    if not found and assignsHere(k, name): found = true)
  found

proc mentionsOnlyStable(n: XLangNode, body: XLangNode): bool =
  ## The loop bound is re-read every iteration by the source loop and once by a
  ## range: equivalent only if nothing in it can change. Literals, names the
  ## body never assigns, and `.length`-style reads of such names qualify.
  if n.isNil: return false
  case n.kind
  of xnkIntLit: true
  of xnkIdentifier: not assigns(body, n.identName)
  of xnkMemberAccessExpr:
    n.memberName in ["length", "Length", "Count", "size", "len"] and
      n.memberExpr.kind == xnkIdentifier and mentionsOnlyStable(n.memberExpr, body) and
      not assigns(body, n.memberExpr.identName)
  of xnkBinaryExpr:
    n.binaryOp in {opAdd, opSub, opMul} and mentionsOnlyStable(n.binaryLeft, body) and
      mentionsOnlyStable(n.binaryRight, body)
  else: false

proc rangeLoop(node: XLangNode): XLangNode =
  ## `for (var i = a; i < b; i++)` → `foreach i in a .. b-1`, or nil.
  if node.extForInit.isNone or node.extForCond.isNone or node.extForIncrement.isNone:
    return nil
  let init = node.extForInit.get
  if init.kind notin {xnkVarDecl, xnkLetDecl} or init.initializer.isNone: return nil
  let v = init.declName
  if stepVar(node.extForIncrement.get) != v: return nil
  let cond = node.extForCond.get
  if cond.kind != xnkBinaryExpr or cond.binaryOp notin {opLess, opLessEqual} or
     identName(cond.binaryLeft) != v:
    return nil
  let body = if node.extForBody.isSome: node.extForBody.get
             else: XLangNode(kind: xnkBlockStmt)
  if assigns(body, v) or not mentionsOnlyStable(cond.binaryRight, body):
    return nil
  let hi = if cond.binaryOp == opLessEqual: cond.binaryRight
           else: XLangNode(kind: xnkBinaryExpr, binaryOp: opSub,
                           binaryLeft: cond.binaryRight,
                           binaryRight: XLangNode(kind: xnkIntLit, literalValue: "1"))
  XLangNode(kind: xnkForeachStmt,
            foreachVar: XLangNode(kind: xnkIdentifier, identName: v),
            foreachIter: XLangNode(kind: xnkBinaryExpr, binaryOp: opRange,
                                   binaryLeft: init.initializer.get, binaryRight: hi),
            foreachBody: body)

proc withStepBeforeContinue(n: XLangNode, step: XLangNode): XLangNode =
  ## Copy of `n` with `step` placed before each `continue` of the enclosing
  ## loop. Nested loops own their `continue`s and are left alone.
  if n.isNil: return n
  case n.kind
  of xnkContinueStmt:
    if n.label.isSome: return n
    XLangNode(kind: xnkBlockStmt, blockBody: @[step, n])
  of xnkWhileStmt, xnkDoWhileStmt, xnkForeachStmt, xnkExternal_ForStmt,
     xnkExternal_DoWhile, xnkFuncDecl, xnkLambdaExpr, xnkExternal_LocalFunction:
    n
  of xnkBlockStmt:
    var stmts: seq[XLangNode]
    for s in n.blockBody: stmts.add withStepBeforeContinue(s, step)
    XLangNode(kind: xnkBlockStmt, blockBody: stmts)
  of xnkIfStmt:
    var elifs: seq[tuple[condition: XLangNode, body: XLangNode]]
    for (c, b) in n.elifBranches: elifs.add (c, withStepBeforeContinue(b, step))
    XLangNode(kind: xnkIfStmt, ifCondition: n.ifCondition,
              ifBody: withStepBeforeContinue(n.ifBody, step), elifBranches: elifs,
              elseBody: if n.elseBody.isSome: some(withStepBeforeContinue(n.elseBody.get, step))
                        else: none(XLangNode))
  of xnkSwitchStmt:
    var cases: seq[XLangNode]
    for c in n.switchCases:
      case c.kind
      of xnkCaseClause:
        cases.add XLangNode(kind: xnkCaseClause, caseValues: c.caseValues,
                            caseBody: withStepBeforeContinue(c.caseBody, step),
                            caseFallthrough: c.caseFallthrough)
      of xnkDefaultClause:
        cases.add XLangNode(kind: xnkDefaultClause,
                            defaultBody: withStepBeforeContinue(c.defaultBody, step))
      else: cases.add c
    XLangNode(kind: xnkSwitchStmt, switchExpr: n.switchExpr, switchCases: cases)
  of xnkMatchStmt:
    var arms: seq[XLangNode]
    for a in n.matchArms:
      arms.add XLangNode(kind: xnkMatchArm, armPattern: a.armPattern, armGuard: a.armGuard,
                         armBody: withStepBeforeContinue(a.armBody, step))
    XLangNode(kind: xnkMatchStmt, matchSubject: n.matchSubject, matchArms: arms)
  of xnkTryStmt:
    XLangNode(kind: xnkTryStmt, tryBody: withStepBeforeContinue(n.tryBody, step),
              catchClauses: n.catchClauses, finallyClause: n.finallyClause)
  else: n

proc transformTuckForLoop*(node: XLangNode, ctx: TransformContext): XLangNode =
  if node.kind != xnkExternal_ForStmt: return node
  let r = rangeLoop(node)
  if r != nil: return r
  var body = if node.extForBody.isSome: node.extForBody.get
             else: XLangNode(kind: xnkBlockStmt)
  var stmts: seq[XLangNode]
  if node.extForIncrement.isSome:
    let step = node.extForIncrement.get
    body = withStepBeforeContinue(body, step)
    let inner = if body.kind == xnkBlockStmt: body.blockBody else: @[body]
    body = XLangNode(kind: xnkBlockStmt, blockBody: inner & @[step])
  if node.extForInit.isSome: stmts.add node.extForInit.get
  stmts.add XLangNode(kind: xnkWhileStmt,
                      whileCondition: if node.extForCond.isSome: node.extForCond.get
                                      else: XLangNode(kind: xnkBoolLit, boolValue: true),
                      whileBody: body)
  XLangNode(kind: xnkBlockStmt, blockBody: stmts)
