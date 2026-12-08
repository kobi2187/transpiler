## The lowering passes the Tuck backend runs, in the role `nim_passes.nim`
## plays for Nim. Shared passes whose output is target-neutral are reused;
## the `tpTuck*` ones (passes/to_tuck) replace shared passes whose output
## assumes Nim.
##
## Switches are not lowered here, neither fall-through nor Go's tagless form:
## the shared passes turn them into if-chains but keep the arms' `break`s,
## which then leave the enclosing loop instead of the switch (and the tagless
## pass keeps only two labels of a `case a, b, c:`). The emitter merges
## fall-through bodies itself and knows which `break`s are the switch's.
##
## `??` is not lowered either: the shared pass tests `!= nil`, but Tuck
## values are never absent, and the emitter reads `null` as a type's zero
## value, so `a ?? b` becomes `if a == zero: b else: a` there.
##
## Kinds left un-lowered (lambdas, comprehensions, async, events, ...) reach
## the emitter, which reports them and stands a typed `pending` stub in for
## any value it cannot produce.

import types
import ../core/xlangtypes

# Source-specific kinds no pass lowers for Tuck: the emitter (or the model)
# translates them itself, so reaching it is not a gap.
# reporters/transform_reporter counts any other `xnkExternal_*` left.
const tuckEmitterKinds* = {
  xnkExternal_Destructure, xnkExternal_GoDefer, xnkExternal_GoTaglessSwitch,
  xnkExternal_GoTypeSwitch, xnkExternal_GoTypeCase, xnkExternal_GoVariadic,
  xnkExternal_NullCoalesce, xnkExternal_SafeNavigation, xnkExternal_Ternary,
  xnkExternal_Pass, xnkExternal_Property, xnkExternal_Interface,
  xnkExternal_Record, xnkExternal_Comprehension, xnkExternal_ThrowExpr}

const tuckDefaultPassIDs* = @[
  tpNormalizeOperators,     # `??` → xnkExternal_NullCoalesce
  tpNormalizeSimple,        # pass/unless/until → common kinds

  tpTuckLabels,             # labeled break/continue → flags (before the for lowering)
  tpTuckForLoop,            # C-style for → range loop, or while with a continue-safe step
  tpTuckDoWhile,            # do-while → flagged while (continue-safe)
  tpTernaryToIf,            # ?: → if-expression (Tuck's value `if`)

  tpTuckInterface,          # → xnkInterfaceDecl (Tuck has interfaces)
  tpTuckProperty,           # auto → field, computed → getter/setter members

  tpStringInterpolation,    # → concatenation with `$` stringify calls
]
