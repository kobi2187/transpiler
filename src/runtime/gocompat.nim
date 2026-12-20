## Go compatibility layer for transpiled Go code
##
## Multi-backend implementation selected at compile time:
##   -d:gocompat=libdill   Use libdill (structured concurrency)
##   -d:gocompat=golib     Use golib-nim (real Go channels via gccgo)
##   -d:gocompat=stub      Use stub (default, for testing)
##
## Usage:
##   nim c -d:gocompat=libdill --passL:-ldill yourfile.nim
##   nim c -d:gocompat=golib --gc:go yourfile.nim

const GocompatBackend* {.strdefine.} = "stub"

when GocompatBackend == "libdill":
  # ==========================================================================
  # libdill Backend - Real structured concurrency
  # ==========================================================================
  import std/[os, posix]

  const libdillPath = getEnv("HOME") & "/prog/libdill_nim/libdill"

  when fileExists(libdillPath & ".nim"):
    include libdillPath
  else:
    {.error: "libdill binding not found at: " & libdillPath & ".nim".}

  type
    GoChan*[T] = tuple[send: Handle, recv: Handle]
      ## Go channel - maps to libdill bidirectional channel pair

  proc newGoChan*[T](size: int = 0): GoChan[T] =
    ## Create a Go-style channel
    ## Note: libdill channels are unbuffered, size parameter ignored
    var chv: array[2, cint]
    if chmake(chv) != 0:
      raise newException(IOError, "Failed to create channel")
    result = (send: chv[0], recv: chv[1])

  proc goSend*[T](ch: GoChan[T], value: T) =
    ## Send a value on a channel (blocking)
    var val = value
    if chsend(ch.send, addr val, csize_t(sizeof(T)), DillForever) != 0:
      raise newException(IOError, "Channel send failed")

  proc goRecv*[T](ch: GoChan[T]): T =
    ## Receive a value from a channel (blocking)
    if chrecv(ch.recv, addr result, csize_t(sizeof(T)), DillForever) != 0:
      raise newException(IOError, "Channel receive failed")

  proc goClose*[T](ch: GoChan[T]) =
    ## Close a channel
    discard chdone(ch.send)
    discard chdone(ch.recv)

  # Select using libdill's choose()
  template goSelect*(body: untyped): untyped =
    ## Go select statement using libdill
    ## Stub: executes cases sequentially (TODO: implement with choose())
    body

  template goCase*(op: untyped, body: untyped): untyped =
    ## Select case without variable binding
    discard op
    body

  template goCase*(op: untyped, varName: untyped, body: untyped): untyped =
    ## Select case with variable binding
    let varName = op
    body

  template goDefault*(body: untyped): untyped =
    ## Select default case
    body

elif GocompatBackend == "golib":
  # ==========================================================================
  # golib-nim Backend - Real Go channels via gccgo
  # ==========================================================================
  import golib

  # Re-export golib's channel type as GoChan
  type GoChan*[T] = chan[T]

  # Channel creation - maps to make_chan
  template newGoChan*[T](size: int = 0): GoChan[T] =
    make_chan(T, cint(size))

  # Channel operations - use golib's operators
  template goSend*[T](ch: GoChan[T], value: T) =
    ch <- value

  template goRecv*[T](ch: GoChan[T]): T =
    <-ch

  template goClose*[T](ch: GoChan[T]) =
    close(ch)

  # Select - use golib's select/scase macros
  template goSelect*(body: untyped): untyped =
    select:
      body

  # Transform goCase to scase - this is tricky because we need to unwrap the call
  # For now, use template overloading
  template goCase*(op: untyped, body: untyped): untyped =
    scase op:
      body

  template goCase*(op: untyped, varName: untyped, body: untyped): untyped =
    scase (varName = op):
      body

  template goDefault*(body: untyped): untyped =
    default:
      body

else:
  # ==========================================================================
  # Stub Backend (default) - For compilation testing
  # ==========================================================================
  type
    GoChan*[T] = ref object
      ## Go channel type - placeholder implementation
      data: seq[T]
      closed: bool

  proc newGoChan*[T](size: int = 0): GoChan[T] =
    ## Create a new Go-style channel
    ## size = 0 for unbuffered, > 0 for buffered
    new(result)
    result.data = @[]
    result.closed = false

  proc goSend*[T](ch: GoChan[T], value: T) =
    ## Send a value to a channel (blocking)
    ## Stub: just appends to internal buffer
    if ch.closed:
      raise newException(IOError, "send on closed channel")
    ch.data.add(value)

  proc goRecv*[T](ch: GoChan[T]): T =
    ## Receive a value from a channel (blocking)
    ## Stub: returns default value if empty
    if ch.data.len > 0:
      result = ch.data[0]
      ch.data.delete(0)
    else:
      result = default(T)

  proc goTryRecv*[T](ch: GoChan[T]): tuple[value: T, ok: bool] =
    ## Try to receive without blocking
    ## Returns (value, true) if successful, (default, false) if channel empty
    if ch.data.len > 0:
      result = (ch.data[0], true)
      ch.data.delete(0)
    else:
      result = (default(T), false)

  proc goTrySend*[T](ch: GoChan[T], value: T): bool =
    ## Try to send without blocking
    ## Returns true if successful
    if ch.closed:
      return false
    ch.data.add(value)
    return true

  proc goClose*[T](ch: GoChan[T]) =
    ## Close a channel
    ch.closed = true

  proc goClosed*[T](ch: GoChan[T]): bool =
    ## Check if channel is closed
    ch.closed

  proc goLen*[T](ch: GoChan[T]): int =
    ## Get number of elements in channel buffer
    ch.data.len

  # Select statement support - macro-based API
  #
  # Usage:
  #   goSelect:
  #     goCase ch.goRecv() as msg:
  #       echo "received: ", msg
  #     goCase ch2.goSend(value):
  #       echo "sent"
  #     goDefault:
  #       echo "no communication"

  template goSelect*(body: untyped): untyped =
    ## Go select statement - executes one ready case
    ## Stub: executes all cases sequentially (not true select semantics)
    body

  template goCase*(op: untyped, body: untyped): untyped =
    ## Select case without variable binding
    discard op
    body

  template goCase*(op: untyped, varName: untyped, body: untyped): untyped =
    ## Select case with variable binding (msg := <-ch pattern)
    let varName = op
    body

  template goDefault*(body: untyped): untyped =
    ## Select default case
    body

# =============================================================================
# Common API (available in all backends)
# =============================================================================

# Goroutine support
template go*(body: untyped): untyped =
  ## Launch a goroutine
  ## Stub: runs synchronously (TODO: implement with spawn/async)
  body

# Defer support (Go defer has LIFO semantics, same as Nim)
template goDefer*(body: untyped): untyped =
  ## Go defer statement
  defer: body

# =============================================================================
# Go's standard library, as far as a translated Go program needs it.
#
# A Go package is a value here: `fmt.Println(x)` reads, in Nim, as a call on
# the object `fmt`; the converter keeps Go's spelling of a package member.
# Semantics are Go's: byte offsets, -1 for absent, `%v` formats.
# =============================================================================

import std/[strutils, tables, algorithm, bitops]
from std/math as nmath import nil
from std/unicode as nuni import Rune, runes, `$`, runeLen
export tables

type
  GoFmt* = object
  GoStrings* = object
  GoStrconv* = object
  GoMath* = object
  GoSort* = object
  GoErrors* = object
  GoBits* = object

const
  fmt* = GoFmt()
  strconv* = GoStrconv()
  strings* = GoStrings()
  math* = GoMath()
  sort* = GoSort()
  errors* = GoErrors()
  bits* = GoBits()

# --- %v -----------------------------------------------------------------------

proc goFloatStr*(x: float64): string =
  ## Go's `%v` / `%g` of a float64: the shortest digits that round-trip,
  ## in exponent form when the exponent is < -4 or >= 6 (strconv 'g', -1).
  if nmath.isNaN(x): return "NaN"
  if x == Inf: return "+Inf"
  if x == NegInf: return "-Inf"
  if x == 0.0: return (if 1.0 / x < 0: "-0" else: "0")
  var s = $abs(x)                       # shortest round-trip, Nim's spelling
  var mant = s
  var exp10 = 0
  let e = s.find({'e', 'E'})
  if e >= 0:
    mant = s[0 ..< e]
    exp10 = parseInt(s[e + 1 .. ^1])
  let dot = mant.find('.')
  var intPart = if dot >= 0: mant[0 ..< dot] else: mant
  var frac = if dot >= 0: mant[dot + 1 .. ^1] else: ""
  var digits = intPart & frac
  var dp = intPart.len + exp10          # decimal point position in `digits`
  var lead = 0
  while lead < digits.len - 1 and digits[lead] == '0':
    inc lead
    dec dp
  digits = digits[lead .. ^1]
  digits = digits.strip(leading = false, chars = {'0'})
  if digits.len == 0: digits = "0"
  let sign = if x < 0: "-" else: ""
  let ex = dp - 1
  if ex < -4 or ex >= 6:
    result = sign & digits[0 .. 0]
    if digits.len > 1: result.add "." & digits[1 .. ^1]
    result.add (if ex < 0: "e-" else: "e+")
    let ae = abs(ex)
    result.add (if ae < 10: "0" & $ae else: $ae)
  elif dp <= 0:
    result = sign & "0." & repeat('0', -dp) & digits
  elif dp >= digits.len:
    result = sign & digits & repeat('0', dp - digits.len)
  else:
    result = sign & digits[0 ..< dp] & "." & digits[dp .. ^1]

proc goStr*[T](x: T): string

proc goStrField[T](x: T): string =
  goStr(x)

proc goStr*[T](x: T): string =
  ## Go's `%v`.
  when T is string: x
  elif T is char: $int(x)
  elif T is bool: $x
  elif T is SomeFloat: goFloatStr(float64(x))
  elif T is SomeInteger: $x
  elif T is enum: $ord(x)
  elif T is seq or T is array or T is openArray:
    var r = "["
    for i, v in x:
      if i > 0: r.add ' '
      r.add goStrField(v)
    r & "]"
  elif T is Table or T is OrderedTable:
    var ks: seq[string]
    var kv: seq[(string, string)]
    for k, v in x: kv.add (goStrField(k), goStrField(v))
    kv.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))
    var r = "map["
    for i, p in kv:
      if i > 0: r.add ' '
      r.add p[0] & ":" & p[1]
    discard ks
    r & "]"
  elif T is ref:
    if x.isNil: return "<nil>"
    when compiles(x.error()): x.error()
    elif compiles($x): $x          # Go's String(), spelled `$`
    else:
      var r = "&{"
      var first = true
      for v in x[].fields:
        if not first: r.add ' '
        first = false
        r.add goStrField(v)
      r & "}"
  elif T is ptr:
    if x.isNil: "<nil>" else: "0x" & toHex(cast[int](x)).toLowerAscii
  elif T is tuple or T is object:
    when compiles(x.error()): x.error()
    else:
     # Go's String(), spelled `$`: a user's `$` wins over system's generic one
     let own = $x
     if own != system.`$`(x): own
     else:
      var r = "{"
      var first = true
      for v in x.fields:
        if not first: r.add ' '
        first = false
        r.add goStrField(v)
      r & "}"
  else: $x

# --- fmt ----------------------------------------------------------------------

type GoArg* = object
  ## one operand of a Printf-style call, kept typed for the verb
  case kind*: range[0 .. 4]          # 0 int, 1 uint, 2 float, 3 string, 4 other
  of 0: i*: int64
  of 1: u*: uint64
  of 2: f*: float64
  of 3, 4: s*: string
  v*: string                          # its %v

proc toGoArg*[T](x: T): GoArg =
  when T is string: GoArg(kind: 3, s: x, v: x)
  elif T is SomeFloat: GoArg(kind: 2, f: float64(x), v: goStr(x))
  elif T is SomeUnsignedInt: GoArg(kind: 1, u: uint64(x), v: goStr(x))
  elif T is SomeSignedInt or T is char: GoArg(kind: 0, i: int64(x), v: goStr(x))
  else: GoArg(kind: 4, s: goStr(x), v: goStr(x))

proc goFormat*(f: string, args: openArray[GoArg]): string =
  ## Go's fmt verbs: %v %d %s %q %f %e %g %x %X %c %t %T %% with flags, width
  ## and precision; a missing operand prints `%!v(MISSING)` as Go does.
  var ai = 0
  var i = 0
  while i < f.len:
    let c = f[i]
    if c != '%':
      result.add c
      inc i
      continue
    inc i
    if i < f.len and f[i] == '%':
      result.add '%'
      inc i
      continue
    var minus, plus, zero, space, sharp = false
    while i < f.len and f[i] in {'-', '+', '0', ' ', '#'}:
      case f[i]
      of '-': minus = true
      of '+': plus = true
      of '0': zero = true
      of ' ': space = true
      else: sharp = true
      inc i
    var width = -1
    if i < f.len and f[i] == '*':
      if ai < args.len: width = int(args[ai].i)
      inc ai; inc i
    else:
      while i < f.len and f[i].isDigit:
        width = max(width, 0) * 10 + (ord(f[i]) - ord('0'))
        inc i
    var prec = -1
    if i < f.len and f[i] == '.':
      inc i
      prec = 0
      while i < f.len and f[i].isDigit:
        prec = prec * 10 + (ord(f[i]) - ord('0'))
        inc i
    if i >= f.len:
      result.add "%!(NOVERB)"
      break
    let verb = f[i]
    inc i
    if ai >= args.len:
      result.add "%!" & verb & "(MISSING)"
      continue
    let a = args[ai]
    inc ai
    var body: string
    var numeric = false
    case verb
    of 'v':
      body = a.v
      numeric = a.kind in {0, 1, 2}
      if plus and a.kind == 0 and a.i >= 0: body = "+" & body
    of 'd':
      numeric = true
      case a.kind
      of 0: body = $a.i
      of 1: body = $a.u
      else: body = "%!d(" & a.v & ")"
      if plus and a.kind in {0, 1} and not body.startsWith("-"): body = "+" & body
      elif space and a.kind in {0, 1} and not body.startsWith("-"): body = " " & body
    of 's': body = (if a.kind == 3: a.s else: a.v)
    of 'q': body = (if a.kind == 3: escape(a.s) else: "'" & $Rune(int(a.i)) & "'")
    of 'c': body = $Rune(int(if a.kind == 1: int64(a.u) else: a.i))
    of 't': body = a.v
    of 'x', 'X':
      case a.kind
      of 0:
        body = toHex(abs(a.i)).strip(trailing = false, chars = {'0'})
        if body.len == 0: body = "0"
        if a.i < 0: body = "-" & body
      of 1:
        body = toHex(a.u).strip(trailing = false, chars = {'0'})
        if body.len == 0: body = "0"
      of 3:
        for ch in a.s: body.add toHex(ord(ch), 2)
      else: body = a.v
      body = if verb == 'x': body.toLowerAscii else: body.toUpperAscii
      if sharp and a.kind in {0, 1}: body = (if verb == 'x': "0x" else: "0X") & body
      numeric = a.kind in {0, 1}
    of 'b':
      numeric = true
      let n = if a.kind == 1: a.u else: uint64(abs(a.i))
      body = if n == 0: "0" else: toBin(int64(n), 64).strip(trailing = false, chars = {'0'})
      if a.kind == 0 and a.i < 0: body = "-" & body
    of 'o':
      numeric = true
      let n = if a.kind == 1: a.u else: uint64(abs(a.i))
      body = if n == 0: "0" else: toOct(int64(n), 22).strip(trailing = false, chars = {'0'})
      if a.kind == 0 and a.i < 0: body = "-" & body
    of 'f', 'F', 'e', 'E', 'g', 'G':
      numeric = true
      let x = case a.kind
              of 2: a.f
              of 0: float64(a.i)
              of 1: float64(a.u)
              else: 0.0
      if a.kind notin {0, 1, 2}:
        body = "%!" & verb & "(" & a.v & ")"
      elif nmath.isNaN(x): body = "NaN"
      elif x == Inf: body = "+Inf"
      elif x == NegInf: body = "-Inf"
      else:
        case verb
        of 'f', 'F': body = formatFloat(x, ffDecimal, if prec < 0: 6 else: prec)
        of 'e', 'E':
          body = formatFloat(x, ffScientific, if prec < 0: 6 else: prec)
          # Nim spells e+06 like Go when the exponent has two digits
          if verb == 'E': body = body.toUpperAscii
        else:
          body = if prec < 0: goFloatStr(x) else: formatFloat(x, ffDefault, max(prec, 1))
          if verb == 'G': body = body.toUpperAscii
        if plus and x >= 0: body = "+" & body
        elif space and x >= 0: body = " " & body
    of 'T':
      body = case a.kind
             of 0: "int"
             of 1: "uint"
             of 2: "float64"
             of 3: "string"
             else: "?"
    else:
      body = "%!" & verb & "(" & a.v & ")"
    if width > body.len:
      let pad = width - body.len
      if minus: body = body & repeat(' ', pad)
      elif zero and numeric:
        let neg = body.len > 0 and body[0] in {'-', '+'}
        if neg: body = body[0] & repeat('0', pad) & body[1 .. ^1]
        else: body = repeat('0', pad) & body
      else: body = repeat(' ', pad) & body
    result.add body
  if ai < args.len:
    result.add "%!(EXTRA "
    for j in ai ..< args.len:
      if j > ai: result.add ", "
      result.add args[j].v
    result.add ")"

proc Println*(_: GoFmt, args: varargs[GoArg, toGoArg]) =
  ## GoArg rather than string: a `seq[string]` operand would otherwise be
  ## taken as the whole varargs list
  var s = ""
  for i, a in args:
    if i > 0: s.add ' '
    s.add a.v
  stdout.write s & "\n"

proc Print*(_: GoFmt, args: varargs[GoArg, toGoArg]) =
  ## Go's Print: a space only between operands when neither is a string
  var s = ""
  for i, a in args:
    if i > 0 and a.kind != 3 and args[i - 1].kind != 3: s.add ' '
    s.add a.v
  stdout.write s

proc Sprint*(_: GoFmt, args: varargs[GoArg, toGoArg]): string =
  for i, a in args:
    if i > 0 and a.kind != 3 and args[i - 1].kind != 3: result.add ' '
    result.add a.v

proc Sprintln*(_: GoFmt, args: varargs[GoArg, toGoArg]): string =
  for i, a in args:
    if i > 0: result.add ' '
    result.add a.v
  result.add "\n"

proc Printf*(_: GoFmt, f: string, args: varargs[GoArg, toGoArg]) =
  stdout.write goFormat(f, args)

proc Sprintf*(_: GoFmt, f: string, args: varargs[GoArg, toGoArg]): string =
  goFormat(f, args)

# --- errors -------------------------------------------------------------------

type
  GoErrorObj* = object of RootObj
    msg*: string
  GoError* = ref GoErrorObj
    ## Go's `error`: nil, or a value with an `error()` (Go's `Error()`).

method error*(e: GoError): string {.base.} = e.msg

proc New*(_: GoErrors, text: string): GoError = GoError(msg: text)
proc Errorf*(_: GoFmt, f: string, args: varargs[GoArg, toGoArg]): GoError =
  GoError(msg: goFormat(f, args))
proc Is*(_: GoErrors, err, target: GoError): bool = err == target

# --- strings ------------------------------------------------------------------

proc Contains*(_: GoStrings, s, substr: string): bool = s.contains(substr)
proc ContainsRune*(_: GoStrings, s: string, r: int32): bool = s.contains($Rune(r))
proc ContainsAny*(_: GoStrings, s, chars: string): bool =
  for r in chars.runes:
    if s.contains($r): return true
proc Index*(_: GoStrings, s, substr: string): int = s.find(substr)
proc LastIndex*(_: GoStrings, s, substr: string): int = s.rfind(substr)
proc IndexByte*(_: GoStrings, s: string, c: uint8): int = s.find(char(c))
proc LastIndexByte*(_: GoStrings, s: string, c: uint8): int = s.rfind(char(c))
proc IndexRune*(_: GoStrings, s: string, r: int32): int = s.find($Rune(r))
proc IndexAny*(_: GoStrings, s, chars: string): int =
  for i, r in s:
    for c in chars:
      if r == c: return i
  -1
proc HasPrefix*(_: GoStrings, s, prefix: string): bool = s.startsWith(prefix)
proc HasSuffix*(_: GoStrings, s, suffix: string): bool = s.endsWith(suffix)
proc ToLower*(_: GoStrings, s: string): string = nuni.toLower(s)
proc ToUpper*(_: GoStrings, s: string): string = nuni.toUpper(s)
proc Title*(_: GoStrings, s: string): string = nuni.title(s)
proc TrimSpace*(_: GoStrings, s: string): string = s.strip()
proc Trim*(_: GoStrings, s, cutset: string): string =
  var cs: set[char]
  for c in cutset: cs.incl c
  s.strip(chars = cs)
proc TrimLeft*(_: GoStrings, s, cutset: string): string =
  var cs: set[char]
  for c in cutset: cs.incl c
  s.strip(trailing = false, chars = cs)
proc TrimRight*(_: GoStrings, s, cutset: string): string =
  var cs: set[char]
  for c in cutset: cs.incl c
  s.strip(leading = false, chars = cs)
proc TrimPrefix*(_: GoStrings, s, prefix: string): string =
  if s.startsWith(prefix): s[prefix.len .. ^1] else: s
proc TrimSuffix*(_: GoStrings, s, suffix: string): string =
  if s.endsWith(suffix): s[0 ..< s.len - suffix.len] else: s
proc Fields*(_: GoStrings, s: string): seq[string] = nuni.splitWhitespace(s)
proc Split*(_: GoStrings, s, sep: string): seq[string] =
  if sep.len == 0:
    for r in s.runes: result.add $r
  else: result = s.split(sep)
proc SplitN*(_: GoStrings, s, sep: string, n: int): seq[string] =
  if n == 0: return @[]
  if n < 0: return s.split(sep)
  s.split(sep, n - 1)
proc ReplaceAll*(_: GoStrings, s, old, repl: string): string = s.replace(old, repl)
proc Replace*(_: GoStrings, s, old, repl: string, n: int): string =
  if n < 0: return s.replace(old, repl)
  var rest = s
  var count = 0
  while count < n:
    let at = rest.find(old)
    if at < 0: break
    result.add rest[0 ..< at] & repl
    rest = rest[at + old.len .. ^1]
    inc count
  result.add rest
proc Repeat*(_: GoStrings, s: string, count: int): string = s.repeat(count)
proc Join*(_: GoStrings, elems: openArray[string], sep: string): string = elems.join(sep)
proc Count*(_: GoStrings, s, substr: string): int =
  if substr.len == 0: nuni.runeLen(s) + 1 else: s.count(substr)
proc EqualFold*(_: GoStrings, a, b: string): bool = nuni.toLower(a) == nuni.toLower(b)

type Builder* = object
  ## strings.Builder
  buf: string
proc writeString*(b: var Builder, s: string): (int, GoError) =
  b.buf.add s
  (s.len, nil)
proc writeByte*(b: var Builder, c: uint8): GoError =
  b.buf.add char(c)
proc writeRune*(b: var Builder, r: int32): (int, GoError) =
  let s = $Rune(r)
  b.buf.add s
  (s.len, nil)
proc `$`*(b: Builder): string = b.buf   ## Go's String()
proc len*(b: Builder): int = b.buf.len
proc reset*(b: var Builder) = b.buf = ""

# --- strconv ------------------------------------------------------------------

proc Itoa*(_: GoStrconv, i: int): string = $i
proc Atoi*(_: GoStrconv, s: string): (int, GoError) =
  try: (parseInt(s), GoError(nil))
  except ValueError:
    (0, GoError(msg: "strconv.Atoi: parsing " & escape(s) & ": invalid syntax"))
proc FormatInt*(_: GoStrconv, i: int64, base: int): string =
  if base == 10: return $i
  const digs = "0123456789abcdefghijklmnopqrstuvwxyz"
  var n = abs(i)
  if n == 0: return "0"
  while n > 0:
    result.insert($digs[int(n mod int64(base))], 0)
    n = n div int64(base)
  if i < 0: result.insert("-", 0)
proc Quote*(_: GoStrconv, s: string): string = escape(s)
proc FormatFloat*(_: GoStrconv, f: float64, fmtc: char, prec, bitSize: int): string =
  case fmtc
  of 'f': formatFloat(f, ffDecimal, if prec < 0: 6 else: prec)
  of 'e': formatFloat(f, ffScientific, if prec < 0: 6 else: prec)
  else: goFloatStr(f)

# --- math ---------------------------------------------------------------------

template Pi*(_: GoMath): float64 = nmath.PI
template E*(_: GoMath): float64 = nmath.E
template MaxInt*(_: GoMath): int = high(int)
template MinInt*(_: GoMath): int = low(int)
template MaxInt64*(_: GoMath): int64 = high(int64)
template MinInt64*(_: GoMath): int64 = low(int64)
template MaxInt32*(_: GoMath): int32 = high(int32)
template MinInt32*(_: GoMath): int32 = low(int32)
template MaxUint32*(_: GoMath): uint32 = high(uint32)
template MaxFloat64*(_: GoMath): float64 = 1.7976931348623157e308
proc Nan*(_: GoMath): float64 = NaN
proc Inf*(_: GoMath, sign: int): float64 = (if sign >= 0: Inf else: NegInf)
proc IsNaN*(_: GoMath, x: float64): bool = nmath.isNaN(x)
proc IsInf*(_: GoMath, x: float64, sign: int): bool =
  (sign >= 0 and x == Inf) or (sign <= 0 and x == NegInf)
proc Abs*(_: GoMath, x: float64): float64 = abs(x)
proc Sqrt*(_: GoMath, x: float64): float64 = nmath.sqrt(x)
proc Cbrt*(_: GoMath, x: float64): float64 = nmath.cbrt(x)
proc Pow*(_: GoMath, x, y: float64): float64 = nmath.pow(x, y)
proc Exp*(_: GoMath, x: float64): float64 = nmath.exp(x)
proc Log*(_: GoMath, x: float64): float64 = nmath.ln(x)
proc Log2*(_: GoMath, x: float64): float64 = nmath.log2(x)
proc Log10*(_: GoMath, x: float64): float64 = nmath.log10(x)
proc Floor*(_: GoMath, x: float64): float64 = nmath.floor(x)
proc Ceil*(_: GoMath, x: float64): float64 = nmath.ceil(x)
proc Trunc*(_: GoMath, x: float64): float64 = nmath.trunc(x)
proc Round*(_: GoMath, x: float64): float64 =
  ## half away from zero, as Go's
  if x < 0: -nmath.floor(-x + 0.5) else: nmath.floor(x + 0.5)
proc Mod*(_: GoMath, x, y: float64): float64 = nmath.`mod`(x, y)
proc Hypot*(_: GoMath, x, y: float64): float64 = nmath.hypot(x, y)
proc Sin*(_: GoMath, x: float64): float64 = nmath.sin(x)
proc Cos*(_: GoMath, x: float64): float64 = nmath.cos(x)
proc Tan*(_: GoMath, x: float64): float64 = nmath.tan(x)
proc Atan*(_: GoMath, x: float64): float64 = nmath.arctan(x)
proc Atan2*(_: GoMath, y, x: float64): float64 = nmath.arctan2(y, x)
proc Max*(_: GoMath, x, y: float64): float64 = max(x, y)
proc Min*(_: GoMath, x, y: float64): float64 = min(x, y)

# --- math/bits ----------------------------------------------------------------

proc TrailingZeros*(_: GoBits, x: uint): int = (if x == 0: 64 else: countTrailingZeroBits(x))
proc TrailingZeros64*(_: GoBits, x: uint64): int = (if x == 0: 64 else: countTrailingZeroBits(x))
proc TrailingZeros32*(_: GoBits, x: uint32): int = (if x == 0: 32 else: countTrailingZeroBits(x))
proc LeadingZeros*(_: GoBits, x: uint): int = (if x == 0: 64 else: countLeadingZeroBits(x))
proc LeadingZeros64*(_: GoBits, x: uint64): int = (if x == 0: 64 else: countLeadingZeroBits(x))
proc LeadingZeros32*(_: GoBits, x: uint32): int = (if x == 0: 32 else: countLeadingZeroBits(x))
proc OnesCount*(_: GoBits, x: uint): int = countSetBits(x)
proc OnesCount64*(_: GoBits, x: uint64): int = countSetBits(x)
proc OnesCount32*(_: GoBits, x: uint32): int = countSetBits(x)
proc Len*(_: GoBits, x: uint): int = 64 - (if x == 0: 64 else: countLeadingZeroBits(x))
proc Len64*(_: GoBits, x: uint64): int = 64 - (if x == 0: 64 else: countLeadingZeroBits(x))
proc Len32*(_: GoBits, x: uint32): int = 32 - (if x == 0: 32 else: countLeadingZeroBits(x))
proc RotateLeft*(_: GoBits, x: uint, k: int): uint =
  if k >= 0: rotateLeftBits(x, k mod 64) else: rotateRightBits(x, (-k) mod 64)
proc RotateLeft64*(_: GoBits, x: uint64, k: int): uint64 =
  if k >= 0: rotateLeftBits(x, k mod 64) else: rotateRightBits(x, (-k) mod 64)
proc RotateLeft32*(_: GoBits, x: uint32, k: int): uint32 =
  if k >= 0: rotateLeftBits(x, k mod 32) else: rotateRightBits(x, (-k) mod 32)
proc ReverseBytes64*(_: GoBits, x: uint64): uint64 =
  for i in 0 ..< 8: result = (result shl 8) or ((x shr (8 * i)) and 0xff)
proc ReverseBytes32*(_: GoBits, x: uint32): uint32 =
  for i in 0 ..< 4: result = (result shl 8) or ((x shr (8 * i)) and 0xff)

# --- sort ---------------------------------------------------------------------

proc Ints*(_: GoSort, x: var seq[int]) = x.sort()
proc Strings*(_: GoSort, x: var seq[string]) = x.sort()
proc Float64s*(_: GoSort, x: var seq[float64]) = x.sort()
proc Slice*[T](_: GoSort, x: var seq[T], less: proc (i, j: int): bool) =
  ## sort.Slice calls `less` with indices into the slice being sorted, so the
  ## sort permutes `x` in place: an insertion sort, which keeps the indices
  ## `less` sees in step with `x` (and makes it stable, as SliceStable is).
  for i in 1 ..< x.len:
    var j = i
    while j > 0 and less(j, j - 1):
      swap(x[j], x[j - 1])
      dec j
proc SliceStable*[T](_: GoSort, x: var seq[T], less: proc (i, j: int): bool) =
  Slice(sort, x, less)

# --- builtins -----------------------------------------------------------------

proc make*[T](t: typedesc[seq[T]], n: int, capacity = 0): seq[T] =
  result = newSeqOfCap[T](max(n, capacity))
  result.setLen(n)
proc make*[K, V](t: typedesc[Table[K, V]], n = 0): Table[K, V] = initTable[K, V]()
proc append*[T](s: seq[T], xs: varargs[T]): seq[T] =
  result = s
  for x in xs: result.add x
proc append*(s: seq[uint8], str: string): seq[uint8] =
  ## append(b, s...) with a string: its bytes
  result = s
  for c in str: result.add uint8(c)
proc copy*[T](dst: var seq[T], src: openArray[T]): int =
  result = min(dst.len, src.len)
  for i in 0 ..< result: dst[i] = src[i]
proc copy*(dst: var seq[uint8], src: string): int =
  result = min(dst.len, src.len)
  for i in 0 ..< result: dst[i] = uint8(src[i])
proc delete*[K, V](m: var Table[K, V], key: K) = m.del(key)
proc cap*[T](s: seq[T]): int = s.len
proc goBytes*(s: string): seq[uint8] =
  ## []byte(s)
  for c in s: result.add uint8(c)
proc goRunes*(s: string): seq[int32] =
  ## []rune(s)
  for r in s.runes: result.add int32(r)
proc goString*(b: openArray[uint8]): string =
  ## string(b)
  for c in b: result.add char(c)
proc goString*(r: openArray[int32]): string =
  ## string(runes)
  for c in r: result.add $Rune(c)
proc goString*(r: int32): string = $Rune(r)
proc goString*(s: string): string = s

# --- operators Go spells differently ------------------------------------------

proc `+`*(a, b: string): string = a & b          ## Go concatenates with +
proc `+=`*(a: var string, b: string) = a.add b
proc `==`*[T](s: seq[T], n: typeof(nil)): bool = s.len == 0
  ## a nil slice; Nim's seq has no nil, so nil and empty read the same
proc `==`*[K, V](m: Table[K, V], n: typeof(nil)): bool = m.len == 0

# --- methods ------------------------------------------------------------------

import std/macros

macro goMethod*(p: untyped): untyped =
  ## A Go method, `proc m(r: var T, ...)` or `proc m(r: T, ...)`: Go calls it
  ## on a `*T` as well (it dereferences), so this adds the `ref T` overload.
  result = newStmtList(p)
  let params = p.params
  if params.len < 2: return
  let recv = params[1]
  var t = recv[^2]
  if t.kind == nnkVarTy: t = t[0]
  if t.kind in {nnkRefTy, nnkPtrTy}: return
  var w = copyNimTree(p)
  w.pragma = newEmptyNode()
  let r = ident"goRecv"
  var fp = newNimNode(nnkFormalParams)
  fp.add params[0]
  fp.add newIdentDefs(r, nnkRefTy.newTree(t))
  var call = newCall(p.name.basename)
  call.add nnkBracketExpr.newTree(r)
  for i in 2 ..< params.len:
    let d = params[i]
    for j in 0 ..< d.len - 2:
      fp.add newIdentDefs(d[j], d[^2], d[^1])
      call.add d[j]
  w.params = fp
  w.body = newStmtList(call)
  result.add w
