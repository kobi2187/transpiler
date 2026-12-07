## The Tuck modules a translated file imports: `compat_libs/tuck/*.tuck`.
##
## The Tuck backend maps a source language's standard library the way the
## Nim backend does (gocompat, csharp_compat): by importing a module, written
## in the target language, that mimics the source library. `xlcore` holds
## what every source language needs (byte and rune text, the `Map` type,
## sequence helpers, wrapping integers, float layout); `<lang>compat` holds
## one source language's std on top of it (`pycompat` is Python's builtins and
## str/list/dict methods, `ktcompat` Kotlin's stdlib, and so on).
##
## The modules are real Tuck, checked on their own (`tuck ch`). Their text is
## compiled into the transpiler, which reads each fn's signature line for what
## a call needs (parameter names and types, the result type, `[io]`) and
## copies the modules a translation imports beside the file it writes. So
## what a language's std covers is whatever its module declares: adding a fn
## there is all it takes to map a library call (see `CompatConvention`).

import std/[strutils, tables, os]

type
  LibParam* = tuple[name, typ: string]
  LibFn* = object
    module*: string            ## the compat module that declares it
    isType*: bool              ## a type (`Map`), not a fn
    generics*: seq[string]     ## `fn f[T, U]`
    params*: seq[LibParam]     ## in order
    ret*: string               ## "" for none
    io*: bool                  ## `[io]`: a caller does I/O
    head*: string              ## the signature line
    order*: int                ## its place among all compat declarations
    tags*: seq[string]         ## `#: set` on the line above: what the result
                               ## is beyond its Tuck type: `set` (each value
                               ## once), `sortedset`, `char` (a str that is a
                               ## source char), `chars` (a list of them)

const
  CompatDir = currentSourcePath().parentDir / ".." / ".." / ".." / "compat_libs" / "tuck"
  CompatModules* = ["xlcore", "gocompat", "cscompat", "rscompat", "javacompat",
                    "ktcompat", "pycompat"]
  CompatSources: array[CompatModules.len, string] = [
    staticRead(CompatDir / "xlcore.tuck"),
    staticRead(CompatDir / "gocompat.tuck"),
    staticRead(CompatDir / "cscompat.tuck"),
    staticRead(CompatDir / "rscompat.tuck"),
    staticRead(CompatDir / "javacompat.tuck"),
    staticRead(CompatDir / "ktcompat.tuck"),
    staticRead(CompatDir / "pycompat.tuck"),
  ]

proc compatSource*(module: string): string =
  ## The text of compat module `module`, as compiled in.
  for i, m in CompatModules:
    if m == module: return CompatSources[i]

proc splitTop(s: string): seq[string] =
  ## `s` split at the commas outside brackets: `m: Map[K, V], key: K`.
  var depth = 0
  var cur = ""
  for c in s & ",":
    case c
    of '[', '{', '(': inc depth; cur.add c
    of ']', '}', ')': dec depth; cur.add c
    of ',':
      if depth == 0:
        if cur.strip.len > 0: result.add cur.strip
        cur = ""
      else: cur.add c
    else: cur.add c

proc parseHead(module, head: string): (string, LibFn) =
  ## `fn name[T]({a: A, b: B}) -> R [io]`
  var f = LibFn(module: module, head: head)
  var rest = head["fn ".len .. ^1]
  var i = 0
  while i < rest.len and rest[i] in IdentChars: inc i
  let name = rest[0 ..< i]
  rest = rest[i .. ^1]
  if rest.startsWith("["):
    let j = rest.find(']')
    for g in rest[1 ..< j].split(','): f.generics.add g.strip
    rest = rest[j + 1 .. ^1]
  # the payload: from `({` to its matching `})`
  if rest.startsWith("({"):
    var depth = 0
    var j = 1
    while j < rest.len:
      if rest[j] in {'[', '{', '('}: inc depth
      elif rest[j] in {']', '}', ')'}:
        dec depth
        if depth == 0: break
      inc j
    for p in splitTop(rest[2 ..< j]):
      let c = p.find(':')
      f.params.add (name: p[0 ..< c].strip, typ: p[c + 1 .. ^1].strip)
    rest = rest[j + 2 .. ^1]   # past `})`
  elif rest.startsWith("()"):
    rest = rest[2 .. ^1]
  rest = rest.strip
  if rest.endsWith(":"): rest = rest[0 .. ^2].strip
  if rest.endsWith("]") and rest.rfind(" [") >= 0:
    let eff = rest[rest.rfind(" [") + 2 .. ^2]
    for x in eff.split(','):
      if x.strip.startsWith("io"): f.io = true
    rest = rest[0 ..< rest.rfind(" [")].strip
  if rest.startsWith("->"): f.ret = rest[2 .. ^1].strip
  (name, f)

proc buildLib(): Table[string, LibFn] =
  var order = 0
  var nimKeys: Table[string, string]
  for i, m in CompatModules:
    var tags: seq[string]
    for line in CompatSources[i].splitLines:
      if line.startsWith("#:"):
        for t in line[2 .. ^1].split(','): tags.add t.strip
        continue
      if line.startsWith("fn "):
        var (name, f) = parseHead(m, line)
        f.order = order
        f.tags = tags
        inc order
        doAssert name notin result, "compat fn `" & name & "` declared twice"
        # Tuck's Nim backend keeps names as written, and Nim compares them
        # with case (but the first letter's) and underscores ignored
        let key = name[0] & name[1 .. ^1].replace("_", "").toLowerAscii
        doAssert key notin nimKeys, "compat fns `" & name & "` and `" &
          nimKeys.getOrDefault(key) & "` are one name to Nim"
        nimKeys[key] = name
        result[name] = f
      elif line.startsWith("type "):
        var j = 5
        while j < line.len and line[j] in IdentChars: inc j
        result[line[5 ..< j]] = LibFn(module: m, isType: true, head: line)
      if not line.startsWith("#"): tags = @[]

let LibFns*: Table[string, LibFn] = buildLib()

proc libNames*(): seq[string] =
  for k in LibFns.keys: result.add k

proc libFieldNames*(): seq[string] =
  ## Every name a compat module reads as a field (`f.neg`). Tuck fields and
  ## fns share one call namespace, so no fn may take one of these names.
  result.add "runeAt"   # read by emitted code only (Go's `range` over a string)
  for src in CompatSources:
    var i = 0
    while i < src.len:
      if src[i] == '#':
        while i < src.len and src[i] != '\n': inc i
        continue
      if src[i] == '"':   # a literal's text is no field
        inc i
        while i < src.len and src[i] != '"':
          if src[i] == '\\': inc i
          inc i
        inc i
        continue
      if src[i] == '.' and i + 1 < src.len and src[i + 1] in {'a'..'z'} and
         i > 0 and src[i - 1] in IdentChars:
        var j = i + 1
        while j < src.len and src[j] in IdentChars: inc j
        let name = src[i + 1 ..< j]
        if name notin result: result.add name
        i = j
      else: inc i

proc paramNames*(name: string): seq[string] =
  ## The parameter names of compat fn `name`, in order.
  for p in LibFns[name].params: result.add p.name

proc compatClosure*(code: string): seq[string] =
  ## The compat modules `code` imports, and those they import in turn.
  var todo: seq[string]
  for line in code.splitLines:
    if line.startsWith("import ") and line[7 .. ^1].strip in CompatModules:
      todo.add line[7 .. ^1].strip
  while todo.len > 0:
    let m = todo.pop()
    if m in result: continue
    result.add m
    for line in compatSource(m).splitLines:
      if line.startsWith("import ") and line[7 .. ^1].strip in CompatModules:
        todo.add line[7 .. ^1].strip

proc writeCompatModules*(code, dir: string) =
  ## The compat modules `code` needs, written into `dir` beside it: Tuck
  ## resolves an import in the importer's directory first.
  for m in compatClosure(code):
    writeFile(dir / (m & ".tuck"), compatSource(m))
