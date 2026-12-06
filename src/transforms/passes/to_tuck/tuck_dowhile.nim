## `do body while cond`, lowered for Tuck, whose only conditional loop is
## `for cond:`. The body must run once before the condition is read, and a
## `continue` must still reach the condition:
##
##   var first = true
##   while first or cond:
##     first = false
##     body
##
## The shared `dowhile_to_while` pass instead checks the condition at the end
## of the body, which a `continue` jumps past.

import std/options
import core/xlangtypes
import transforms/transform_context

var doWhileCounter = 0

proc transformTuckDoWhile*(node: XLangNode, ctx: TransformContext): XLangNode =
  var cond, body: XLangNode
  case node.kind
  of xnkExternal_DoWhile:
    cond = node.extDoWhileCondition
    body = node.extDoWhileBody
  of xnkDoWhileStmt:
    cond = node.whileCondition
    body = node.whileBody
  else:
    return node
  inc doWhileCounter
  let flag = "doFirst" & (if doWhileCounter > 1: $doWhileCounter else: "")
  let flagRef = XLangNode(kind: xnkIdentifier, identName: flag)
  let inner = if body.kind == xnkBlockStmt: body.blockBody else: @[body]
  XLangNode(kind: xnkBlockStmt, blockBody: @[
    XLangNode(kind: xnkVarDecl, declName: flag,
              declType: some(XLangNode(kind: xnkNamedType, typeName: "bool")),
              initializer: some(XLangNode(kind: xnkBoolLit, boolValue: true))),
    XLangNode(kind: xnkWhileStmt,
              whileCondition: XLangNode(kind: xnkBinaryExpr, binaryOp: opLogicalOr,
                                        binaryLeft: flagRef, binaryRight: cond),
              whileBody: XLangNode(kind: xnkBlockStmt, blockBody: @[
                XLangNode(kind: xnkAsgn, asgnLeft: flagRef,
                          asgnRight: XLangNode(kind: xnkBoolLit, boolValue: false))] & inner))])
