## Tuck identifier rules: what a name may not be, and how a source name is
## shaped into one Tuck accepts.
##
## Tuck refuses — it never renames — a name that is one of its keywords, one of
## its attribute words, or a keyword of any of its three host languages (Nim,
## Odin, D). The lists below are copied from the Tuck compiler (`lexer.nim`
## `keywords`, `compiler/host_keywords.nim` `HostKeywords`); when Tuck grows a
## keyword, add it here.
##
## Tuck also refuses two names in one scope that fold together the way Nim
## folds identifiers (TK-TY50): the first character is significant, the rest is
## compared case-insensitively with underscores removed. `fold` computes that
## key so callers can keep names in a scope distinct.

import std/[strutils, sets, tables]

const TuckKeywords* = [
  # lexer.nim `keywords`: the language's own words
  "fn", "let", "var", "const", "if", "elif", "else", "for", "in", "match",
  "loop", "break", "continue", "return", "type", "discard", "object", "mixin",
  "interface", "group", "public", "actor", "task", "fnsig", "on", "select",
  "registry", "decision", "pending", "when", "distinct", "bake", "import",
  "and", "or", "xor", "not", "true", "false", "none", "static_assert",
  # attribute words, reserved globally (TK-PA08)
  "saturating", "wrapping", "trapping", "sealed", "packed", "volatile",
  "big_endian", "little_endian", "invariant", "io", "unsafe", "may_block",
  "no_alloc", "irq_safe", "error", "stack", "no_recursion", "recursion",
  "align", "priority", "urgent", "pure",
  # names the compiler gives a meaning of its own
  "self", "err", "satisfies", "tuckTag",
  # `input` is the whole payload of the fn it is in (typecheck bindInput): a
  # parameter of that name is accepted, and never reachable
  "input"]

const TuckHostKeywords* = [
  "__gshared", "__parameters", "__traits", "__vector", "abstract",
  "addr", "alias", "align", "and", "as", "asm", "assert", "auto",
  "auto_cast", "bind", "bit_set", "block", "bool", "break", "byte",
  "case", "cast", "catch", "cent", "char", "class", "concept", "const",
  "context", "continue", "converter", "dchar", "debug", "default",
  "defer", "delegate", "deprecated", "discard", "distinct", "div", "do",
  "double", "dynamic", "elif", "else", "end", "enum", "except", "export",
  "extern", "fallthrough", "false", "final", "finally", "float", "for",
  "foreach", "foreach_reverse", "foreign", "from", "func", "function",
  "goto", "idouble", "if", "ifloat", "immutable", "import", "in",
  "include", "inout", "int", "interface", "invariant", "ireal", "is",
  "isnot", "iterator", "lazy", "let", "long", "macro", "map", "matrix",
  "method", "mixin", "mod", "module", "new", "nil", "not", "not_in",
  "nothrow", "notin", "null", "object", "of", "or", "or_break",
  "or_continue", "or_else", "or_return", "out", "override", "package",
  "pragma", "private", "proc", "protected", "ptr", "public", "pure",
  "raise", "real", "ref", "return", "scope", "shared", "shl", "short",
  "shr", "static", "struct", "super", "switch", "synchronized",
  "template", "this", "throw", "transmute", "true", "try", "tuple",
  "type", "typeid", "typeof", "ubyte", "ucent", "uint", "ulong", "union",
  "unittest", "ushort", "using", "var", "version", "void", "wchar",
  "when", "where", "while", "with", "xor", "yield",
  # Nim's implicit `result` and the primitive type names Tuck spells itself
  "result", "str", "f32", "f64", "i8", "i16", "i32", "i64", "u8", "u16",
  "u32", "u64"]

const TuckReservedTypeNames* = [
  # type names Tuck or its standard library already own
  "Self", "Seq", "Array", "Map", "Set", "Option", "Result", "IoError",
  "Unknown", "Any"]

const TuckStdFnNames* = [
  # fns exported by the std modules the emitter imports (console, str, seq,
  # math, bits, sys), plus the helpers it generates. A field, and so a local,
  # shares the call namespace with every fn in scope: `count: int` in an
  # object is refused once `import seq` brings `count` in.
  "andInt", "argAt", "argCount", "at", "bitAnd", "bitNot", "bitOr", "bitXor",
  "byteAt", "byteCount", "byteSwap", "captureCommand", "changeDir", "charAt",
  "clearBit", "containsChar", "cos", "count", "cpuCount", "currentDir",
  "exePath", "exit", "fdClose", "fdRead", "fdReadWithin", "fdWrite",
  "fromBytes", "getEnv", "hostName", "joinStr", "killProcess", "leadingZeros",
  "len", "ln", "lowMask", "nextSignal", "notInt", "orInt", "ord", "osName",
  "parseFloat", "pollProcess", "popCount", "pow", "print", "printError",
  "printLine", "push", "raiseSignal", "readConsoleLine", "readLine",
  "rotateLeft", "rotateRight", "runCommand", "setAt", "setBit", "setEnv",
  "shiftLeft", "shiftLeftInt", "shiftRight", "shiftRightInt",
  "shiftRightLogicalInt", "sin", "spawnProcess", "splitLines", "sqrt",
  "testBit", "toStr", "trailingZeros", "unsetEnv", "waitProcess",
  "watchSignal", "xorInt",
  "absInt", "absF64", "minInt", "maxInt", "minF64", "maxF64"]

proc isReservedValueName*(name: string): bool =
  ## Is `name` refused as a value (fn, field, param, local, const) name?
  name in TuckKeywords or name in TuckHostKeywords

proc fold*(name: string): string =
  ## The key Tuck's TK-TY50 compares names by: first character exact, the rest
  ## lower-cased with underscores dropped.
  if name.len == 0: return ""
  result = $name[0]
  for i in 1 ..< name.len:
    if name[i] != '_': result.add name[i].toLowerAscii

proc isAllCaps(s: string): bool =
  ## SCREAMING_CASE: at least one letter and no lower-case letter.
  var letters = 0
  for c in s:
    if c in {'a'..'z'}: return false
    if c in {'A'..'Z'}: inc letters
  letters > 0

proc words(s: string): seq[string] =
  ## Split a source identifier into words on underscores, non-identifier
  ## characters and lower→upper case boundaries. `HTTPServer_url2` →
  ## `HTTP`, `Server`, `url2`.
  var cur = ""
  for i, c in s:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9'}:
      if cur.len > 0: result.add cur
      cur = ""
      continue
    if c in {'A'..'Z'} and cur.len > 0:
      let prevLower = cur[^1] in {'a'..'z', '0'..'9'}
      let nextLower = i + 1 < s.len and s[i + 1] in {'a'..'z'}
      if prevLower or (cur[^1] in {'A'..'Z'} and nextLower):
        result.add cur
        cur = ""
    cur.add c
  if cur.len > 0: result.add cur

proc camel*(s: string, upperFirstWord: bool): string =
  ## Join `words(s)` as camelCase (or PascalCase), lower-casing all-caps words
  ## except a leading run that the caller wants upper.
  let ws = words(s)
  for i, w in ws:
    var piece = w
    if w.isAllCaps and w.len > 1:
      piece = w.toLowerAscii
    if i == 0 and not upperFirstWord:
      piece = piece[0].toLowerAscii & piece[1 .. ^1]
    else:
      piece = piece[0].toUpperAscii & piece[1 .. ^1]
    result.add piece

proc valueName*(src: string): string =
  ## A source name as a Tuck value name: camelCase, never reserved, never
  ## starting with a digit. `MAX_SIZE` → `maxSize`, `my_val` → `myVal`,
  ## `type` → `xType`, `_x` → `x`.
  result = camel(src, upperFirstWord = false)
  if result.len == 0: result = "x"
  if result[0] in {'0'..'9'}: result = "n" & result
  if result.isReservedValueName or result.startsWith("tuck"):
    result = "x" & result[0].toUpperAscii & result[1 .. ^1]

proc typeName*(src: string): string =
  ## A source name as a Tuck type name: PascalCase (Tuck requires the capital),
  ## never one Tuck already owns. `my_point` → `MyPoint`, `Map` → `XMap`.
  result = camel(src, upperFirstWord = true)
  if result.len == 0: result = "X"
  if result[0] in {'0'..'9'}: result = "T" & result
  if result in TuckReservedTypeNames: result = "X" & result

proc memberName*(src: string): string =
  ## A source method or property name as a Tuck member fn name.
  ## C#'s `ToString` → `toString`.
  valueName(src)

proc enumMemberName*(src: string): string =
  ## Enum variants are written as given, but capitalized: `red` → `Red`,
  ## `RED_LIGHT` → `RedLight`.
  typeName(src)

type
  NameSet* = object
    ## Names taken in one Tuck scope, compared the way TK-TY50 compares them.
    folded: HashSet[string]
    next: Table[string, int]   ## per base: every `baseK` below it is taken

proc contains*(s: NameSet, name: string): bool = fold(name) in s.folded
proc incl*(s: var NameSet, name: string) = s.folded.incl fold(name)
proc excl*(s: var NameSet, name: string) =
  s.folded.excl fold(name)
  s.next.clear()   # a freed name may be below a base's mark

proc fresh*(s: var NameSet, base: string): string =
  ## `base`, or `base2`, `base3`, ... — the first one not yet in `s`; taken.
  ## The search for a base resumes where its last one stopped: a fn with
  ## thousands of temporaries does not count up from 2 for each.
  result = base
  var n = 2
  if result in s:
    n = max(2, s.next.getOrDefault(base, 2))
    result = base & $n
    while result in s:
      inc n
      result = base & $n
    s.next[base] = n + 1
  s.incl result

const TuckStdModules* = ["bits", "console", "fs", "hash", "math", "net", "random",
                         "scheduler", "seq", "str", "sys", "time"]
  ## Tuck's std modules: a project module takes none of these names
