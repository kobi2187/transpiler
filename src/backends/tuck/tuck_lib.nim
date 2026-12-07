## Helpers the Tuck backend writes into a translated file: the parts of a
## source language's standard library that Tuck's std does not have, written
## in Tuck. A file gets only the helpers it calls (and theirs), so its output
## stays self-contained: no package beyond Tuck's own std is needed to build
## it.
##
## Each helper is real Tuck source. Its first line is its signature, which the
## emitter reads for the parameter names a call payload needs (`paramNames`).
## The semantics are the source library's: `strIndex` is Go's
## `strings.Index`, byte offsets and -1 included.

import std/[strutils, tables]

type
  LibFn* = object
    src*: string           ## the fn, as Tuck source
    deps*: seq[string]     ## other helpers it calls
    imports*: seq[string]  ## std modules it needs

proc lib(src: string, deps: openArray[string] = [],
         imports: openArray[string] = ["str", "seq"]): LibFn =
  LibFn(src: src.strip(leading = true, trailing = true).unindent(0),
        deps: @deps, imports: @imports)

let LibFns*: Table[string, LibFn] = {
  # --- bytes and runes ------------------------------------------------------
  "strMatchAt": lib("""
fn strMatchAt({s: str, sub: str, pos: int}) -> bool:
  if pos < 0 or pos + sub.len > s.len:
    return false
  for j in 0 .. (sub.len - 1):
    let a = {t: s, index: pos + j} byteAt
    let b = {t: sub, index: j} byteAt
    if a != b:
      return false
  return true"""),
  "strSlice": lib("""
fn strSlice({s: str, lo: int, hi: int}) -> str:
  var bytes: Seq[u8] = []
  for i in lo .. (hi - 1):
    let b = {t: s, index: i} byteAt
    bytes = bytes.push {value: b}
  return {bytes: bytes} fromBytes"""),
  "strFromRune": lib("""
fn strFromRune({code: int}) -> str:
  var bytes: Seq[u8] = []
  var code = code
  if code < 0 or code > 1114111 or (code >= 55296 and code <= 57343):
    code = 65533
  if code < 128:
    bytes = bytes.push {value: code ~u8}
  elif code < 2048:
    bytes = bytes.push {value: (192 + code /i 64) ~u8}
    bytes = bytes.push {value: (128 + code % 64) ~u8}
  elif code < 65536:
    bytes = bytes.push {value: (224 + code /i 4096) ~u8}
    bytes = bytes.push {value: (128 + (code /i 64) % 64) ~u8}
    bytes = bytes.push {value: (128 + code % 64) ~u8}
  else:
    bytes = bytes.push {value: (240 + code /i 262144) ~u8}
    bytes = bytes.push {value: (128 + (code /i 4096) % 64) ~u8}
    bytes = bytes.push {value: (128 + (code /i 64) % 64) ~u8}
    bytes = bytes.push {value: (128 + code % 64) ~u8}
  return {bytes: bytes} fromBytes"""),
  "strDecodeRune": lib("""
fn strDecodeRune({s: str, at: int}) -> {runeCode: int, runeLen: int}:
  let n = s.len - at
  let b0 = {t: s, index: at} byteAt ^int
  if b0 < 128:
    return {runeCode: b0, runeLen: 1}
  if b0 < 194 or b0 > 244:
    return {runeCode: 65533, runeLen: 1}
  var lo = 128
  var hi = 191
  if b0 == 224:
    lo = 160
  elif b0 == 237:
    hi = 159
  elif b0 == 240:
    lo = 144
  elif b0 == 244:
    hi = 143
  if n < 2:
    return {runeCode: 65533, runeLen: 1}
  let b1 = {t: s, index: at + 1} byteAt ^int
  if b1 < lo or b1 > hi:
    return {runeCode: 65533, runeLen: 1}
  if b0 < 224:
    return {runeCode: (b0 % 32) * 64 + b1 % 64, runeLen: 2}
  if n < 3:
    return {runeCode: 65533, runeLen: 1}
  let b2 = {t: s, index: at + 2} byteAt ^int
  if b2 < 128 or b2 > 191:
    return {runeCode: 65533, runeLen: 1}
  if b0 < 240:
    return {runeCode: (b0 % 16) * 4096 + (b1 % 64) * 64 + b2 % 64, runeLen: 3}
  if n < 4:
    return {runeCode: 65533, runeLen: 1}
  let b3 = {t: s, index: at + 3} byteAt ^int
  if b3 < 128 or b3 > 191:
    return {runeCode: 65533, runeLen: 1}
  return {runeCode: (b0 % 8) * 262144 + (b1 % 64) * 4096 + (b2 % 64) * 64 + b3 % 64, runeLen: 4}"""),
  "strRunes": lib("""
fn strRunes({s: str}) -> Seq[{runeAt: int, runeCode: int}]:
  var out: Seq[{runeAt: int, runeCode: int}] = []
  var i = 0
  for i < s.len:
    let r = {s: s, at: i} strDecodeRune
    out = out.push {value: {runeAt: i, runeCode: r.runeCode}}
    i += r.runeLen
  return out""", ["strDecodeRune"]),
  "strBytes": lib("""
fn strBytes({s: str}) -> Seq[int]:
  var out: Seq[int] = []
  for i in 0 .. (s.len - 1):
    let b = {t: s, index: i} byteAt ^int
    out = out.push {value: b}
  return out"""),
  "strFromBytes": lib("""
fn strFromBytes({codes: Seq[int]}) -> str:
  var bytes: Seq[u8] = []
  for c in codes:
    bytes = bytes.push {value: (c % 256) ~u8}
  return {bytes: bytes} fromBytes"""),
  "strRuneCodes": lib("""
fn strRuneCodes({s: str}) -> Seq[int]:
  var out: Seq[int] = []
  let runes = {s: s} strRunes
  for r in runes:
    out = out.push {value: r.runeCode}
  return out""", ["strRunes"]),
  "strFromRunes": lib("""
fn strFromRunes({codes: Seq[int]}) -> str:
  var parts: Seq[str] = []
  for c in codes:
    let piece = {code: c} strFromRune
    parts = parts.push {value: piece}
  return {parts: parts, sep: ""} joinStr""", ["strFromRune"]),
  # --- Go strings ---------------------------------------------------------------
  "strIndexByte": lib("""
fn strIndexByte({s: str, b: int}) -> int:
  for i in 0 .. (s.len - 1):
    let c = {t: s, index: i} byteAt ^int
    if c == b:
      return i
  return -1"""),
  "strLastIndexByte": lib("""
fn strLastIndexByte({s: str, b: int}) -> int:
  var i = s.len - 1
  for i >= 0:
    let c = {t: s, index: i} byteAt ^int
    if c == b:
      return i
    i -= 1
  return -1"""),
  "strIndex": lib("""
fn strIndex({s: str, sub: str}) -> int:
  for i in 0 .. (s.len - sub.len):
    let found = {s: s, sub: sub, pos: i} strMatchAt
    if found:
      return i
  return -1""", ["strMatchAt"]),
  "strLastIndex": lib("""
fn strLastIndex({s: str, sub: str}) -> int:
  var i = s.len - sub.len
  for i >= 0:
    let found = {s: s, sub: sub, pos: i} strMatchAt
    if found:
      return i
    i -= 1
  return -1""", ["strMatchAt"]),
  "strContains": lib("""
fn strContains({s: str, sub: str}) -> bool:
  let i = {s: s, sub: sub} strIndex
  return i >= 0""", ["strIndex"]),
  "strHasPrefix": lib("""
fn strHasPrefix({s: str, prefix: str}) -> bool:
  return {s: s, sub: prefix, pos: 0} strMatchAt""", ["strMatchAt"]),
  "strHasSuffix": lib("""
fn strHasSuffix({s: str, suffix: str}) -> bool:
  return {s: s, sub: suffix, pos: s.len - suffix.len} strMatchAt""", ["strMatchAt"]),
  "strRepeat": lib("""
fn strRepeat({s: str, count: int}) -> str:
  var parts: Seq[str] = []
  for i in 1 .. count:
    parts = parts.push {value: s}
  return {parts: parts, sep: ""} joinStr"""),
  "strToLower": lib("""
fn strToLower({s: str}) -> str:
  var bytes: Seq[u8] = []
  for i in 0 .. (s.len - 1):
    var b = {t: s, index: i} byteAt
    if b >= 65 and b <= 90:
      b = b + 32
    bytes = bytes.push {value: b}
  return {bytes: bytes} fromBytes"""),
  "strToUpper": lib("""
fn strToUpper({s: str}) -> str:
  var bytes: Seq[u8] = []
  for i in 0 .. (s.len - 1):
    var b = {t: s, index: i} byteAt
    if b >= 97 and b <= 122:
      b = b - 32
    bytes = bytes.push {value: b}
  return {bytes: bytes} fromBytes"""),
  "strIsSpace": lib("""
fn strIsSpace({s: str, index: int}) -> bool:
  let b = {t: s, index: index} byteAt
  return b == 32 or b == 9 or b == 10 or b == 13 or b == 11 or b == 12"""),
  "strTrimSpace": lib("""
fn strTrimSpace({s: str}) -> str:
  var lo = 0
  var hi = s.len
  for lo < hi and {s: s, index: lo} strIsSpace:
    lo += 1
  for hi > lo and {s: s, index: hi - 1} strIsSpace:
    hi -= 1
  return {s: s, lo: lo, hi: hi} strSlice""", ["strIsSpace", "strSlice"]),
  "strFields": lib("""
fn strFields({s: str}) -> Seq[str]:
  var out: Seq[str] = []
  var start = -1
  for i in 0 .. (s.len - 1):
    let space = {s: s, index: i} strIsSpace
    if space and start >= 0:
      let word = {s: s, lo: start, hi: i} strSlice
      out = out.push {value: word}
      start = -1
    elif not space and start < 0:
      start = i
  if start >= 0:
    let word = {s: s, lo: start, hi: s.len} strSlice
    out = out.push {value: word}
  return out""", ["strIsSpace", "strSlice"]),
  "strSplit": lib("""
fn strSplit({s: str, sep: str}) -> Seq[str]:
  var out: Seq[str] = []
  if sep.len == 0:
    for i in 0 .. (s.len - 1):
      let one = {s: s, lo: i, hi: i + 1} strSlice
      out = out.push {value: one}
    return out
  var start = 0
  var i = 0
  for i + sep.len <= s.len:
    let found = {s: s, sub: sep, pos: i} strMatchAt
    if found:
      let part = {s: s, lo: start, hi: i} strSlice
      out = out.push {value: part}
      i += sep.len
      start = i
    else:
      i += 1
  let last = {s: s, lo: start, hi: s.len} strSlice
  out = out.push {value: last}
  return out""", ["strMatchAt", "strSlice"]),
  "strReplaceAll": lib("""
fn strReplaceAll({s: str, find: str, repl: str}) -> str:
  if find.len == 0:
    return s
  var parts: Seq[str] = []
  var start = 0
  var i = 0
  for i + find.len <= s.len:
    let found = {s: s, sub: find, pos: i} strMatchAt
    if found:
      let part = {s: s, lo: start, hi: i} strSlice
      parts = parts.push {value: part}
      i += find.len
      start = i
    else:
      i += 1
  let last = {s: s, lo: start, hi: s.len} strSlice
  parts = parts.push {value: last}
  return {parts: parts, sep: repl} joinStr""", ["strMatchAt", "strSlice"]),
  "errText": lib("""
fn errText({err: str}) -> str:
  if err == "":
    return "<nil>"
  return err""", [], []),
  "fmtSeq": lib("""
fn fmtSeq[T]({items: Seq[T]}) -> str:
  var parts: Seq[str] = []
  for x in items:
    let text = x.toStr
    parts = parts.push {value: text}
  let inner = {parts: parts, sep: " "} joinStr
  return "[" + inner + "]""""),
  # --- Go strconv -------------------------------------------------------------
  "strAtoi": lib("""
fn strAtoi({s: str}) -> {v0: int, v1: str}:
  let bad = {v0: 0, v1: "strconv.Atoi: parsing \"" + s + "\": invalid syntax"}
  var i = 0
  var sign = 1
  if s.len > 0 and ({t: s, index: 0} byteAt == 45 or {t: s, index: 0} byteAt == 43):
    if {t: s, index: 0} byteAt == 45:
      sign = -1
    i = 1
  if i >= s.len:
    return bad
  var n = 0
  for i < s.len:
    let b = {t: s, index: i} byteAt ^int
    if b < 48 or b > 57:
      return bad
    n = n * 10 + (b - 48)
    i += 1
  return {v0: sign * n, v1: ""}"""),
  "fmtHex": lib("""
fn fmtHex({n: int}) -> str:
  if n == 0:
    return "0"
  var parts: Seq[str] = []
  var v = n
  if v < 0:
    v = 0 - v
  for v > 0:
    let d = v % 16
    let digit = {s: "0123456789abcdef", index: d} charAt
    parts = parts.push {value: digit}
    v = v /i 16
  var out = ""
  if n < 0:
    out = "-"
  var k = parts.len - 1
  for k >= 0:
    out = out + parts[k]
    k -= 1
  return out"""),
  # --- maps ------------------------------------------------------------------------
  # A Go map as two parallel Seqs: lookups are linear, iteration is in
  # insertion order (Go's is unspecified, so that is one of its orders).
  "Map": lib("""
type Map[K, V] = {keys: Seq[K], values: Seq[V]}""", [], ["seq"]),
  "mapIndex": lib("""
fn mapIndex[K, V]({m: Map[K, V], key: K}) -> int:
  for i, k in m.keys:
    if k == key:
      return i
  return -1""", ["Map"], ["seq"]),
  "mapGet": lib("""
fn mapGet[K, V]({m: Map[K, V], key: K, zero: V}) -> V:
  let i = {m: m, key: key} mapIndex
  if i < 0:
    return zero
  return m.values[i]""", ["mapIndex"], ["seq"]),
  "mapLookup": lib("""
fn mapLookup[K, V]({m: Map[K, V], key: K, zero: V}) -> {v0: V, v1: bool}:
  let i = {m: m, key: key} mapIndex
  if i < 0:
    return {v0: zero, v1: false}
  return {v0: m.values[i], v1: true}""", ["mapIndex"], ["seq"]),
  "mapSet": lib("""
fn mapSet[K, V]({m: Map[K, V], key: K, value: V}) -> Map[K, V]:
  var out = m
  let i = {m: m, key: key} mapIndex
  if i >= 0:
    {items: out.values, index: i, value: value} setAt
    return out
  out.keys = out.keys.push {value: key}
  out.values = out.values.push {value: value}
  return out""", ["mapIndex"], ["seq"]),
  "mapDelete": lib("""
fn mapDelete[K, V]({m: Map[K, V], key: K}) -> Map[K, V]:
  let i = {m: m, key: key} mapIndex
  if i < 0:
    return m
  var keys: Seq[K] = []
  var values: Seq[V] = []
  for j, k in m.keys:
    if j != i:
      keys = keys.push {value: k}
      values = values.push {value: m.values[j]}
  return {keys: keys, values: values} Map""", ["mapIndex"], ["seq"]),
  # --- sequences ----------------------------------------------------------------
  "seqSlice": lib("""
fn seqSlice[T]({items: Seq[T], lo: int, hi: int}) -> Seq[T]:
  var out: Seq[T] = []
  for i in lo .. (hi - 1):
    out = out.push {value: items[i]}
  return out""", [], ["seq"]),
  "seqFilled": lib("""
fn seqFilled[T]({value: T, count: int}) -> Seq[T]:
  var out: Seq[T] = []
  for i in 1 .. count:
    out = out.push {value: value}
  return out""", [], ["seq"]),
  "seqSorted": lib("""
fn seqSorted[T]({items: Seq[T]}) -> Seq[T]:
  var out = items
  for i in 1 .. (out.len - 1):
    let x = out[i]
    var j = i - 1
    for j >= 0 and out[j] > x:
      {items: out, index: j + 1, value: out[j]} setAt
      j -= 1
    {items: out, index: j + 1, value: x} setAt
  return out""", [], ["seq"]),
  "seqIota": lib("""
fn seqIota({count: int}) -> Seq[int]:
  var out: Seq[int] = []
  for i in 0 .. (count - 1):
    out = out.push {value: i}
  return out""", [], ["seq"]),
  "seqPermute": lib("""
fn seqPermute[T]({items: Seq[T], order: Seq[int]}) -> Seq[T]:
  var out: Seq[T] = []
  for k in order:
    out = out.push {value: items[k]}
  return out""", [], ["seq"]),
  "seqContains": lib("""
fn seqContains[T]({items: Seq[T], value: T}) -> bool:
  for x in items:
    if x == value:
      return true
  return false""", [], ["seq"]),
  "seqIndexOf": lib("""
fn seqIndexOf[T]({items: Seq[T], value: T}) -> int:
  for i, x in items:
    if x == value:
      return i
  return -1""", [], ["seq"]),
  "seqInsert": lib("""
fn seqInsert[T]({items: Seq[T], index: int, value: T}) -> Seq[T]:
  var out: Seq[T] = []
  for i, x in items:
    if i == index:
      out = out.push {value: value}
    out = out.push {value: x}
  if index >= items.len:
    out = out.push {value: value}
  return out""", [], ["seq"]),
  "seqRemoveAt": lib("""
fn seqRemoveAt[T]({items: Seq[T], index: int}) -> Seq[T]:
  var out: Seq[T] = []
  for i, x in items:
    if i != index:
      out = out.push {value: x}
  return out""", [], ["seq"]),
  "seqRemove": lib("""
fn seqRemove[T]({items: Seq[T], value: T}) -> Seq[T]:
  var out: Seq[T] = []
  var found = false
  for x in items:
    if not found and x == value:
      found = true
    else:
      out = out.push {value: x}
  return out""", [], ["seq"]),
  "seqReversed": lib("""
fn seqReversed[T]({items: Seq[T]}) -> Seq[T]:
  var out: Seq[T] = []
  var i = items.len - 1
  for i >= 0:
    out = out.push {value: items[i]}
    i -= 1
  return out""", [], ["seq"]),
  "seqStrs": lib("""
fn seqStrs[T]({items: Seq[T]}) -> Seq[str]:
  var out: Seq[str] = []
  for x in items:
    out = out.push {value: x.toStr}
  return out"""),
  "seqConcat": lib("""
fn seqConcat[T]({a: Seq[T], b: Seq[T]}) -> Seq[T]:
  var out = a
  for x in b:
    out = out.push {value: x}
  return out""", [], ["seq"]),
  "seqCopy": lib("""
fn seqCopy[T]({dst: Seq[T], src: Seq[T]}) -> Seq[T]:
  var out = dst
  var i = 0
  for i < out.len and i < src.len:
    {items: out, index: i, value: src[i]} setAt
    i += 1
  return out""", [], ["seq"]),
  # --- Go's wrapping integers ----------------------------------------------------
  # A Go uint64 (and int64 bit pattern) lives in an `int`. Tuck's int and u64
  # arithmetic is overflow-checked, so the wrapping forms work on 32-bit
  # halves, where nothing can overflow; division, comparison and printing go
  # through `~u64`, which keeps every bit.
  "wrapAdd": lib("""
fn wrapAdd({a: int, b: int}) -> int:
  let alo = {a: a, b: 4294967295} andInt
  let blo = {a: b, b: 4294967295} andInt
  let ahi = {a: a, by: 32} shiftRightLogicalInt
  let bhi = {a: b, by: 32} shiftRightLogicalInt
  let lo = alo + blo
  let carry = {a: lo, by: 32} shiftRightLogicalInt
  let hi = {a: ahi + bhi + carry, b: 4294967295} andInt
  let top = {a: hi, by: 32} shiftLeftInt
  let low = {a: lo, b: 4294967295} andInt
  return {a: top, b: low} orInt""", [], ["bits"]),
  "wrapNeg": lib("""
fn wrapNeg({a: int}) -> int:
  let flipped = {a: a} notInt
  return {a: flipped, b: 1} wrapAdd""", ["wrapAdd"], ["bits"]),
  "wrapSub": lib("""
fn wrapSub({a: int, b: int}) -> int:
  let nb = {a: b} wrapNeg
  return {a: a, b: nb} wrapAdd""", ["wrapNeg", "wrapAdd"], []),
  "mulLo32": lib("""
fn mulLo32({x: int, y: int}) -> int:
  let p1 = (x /i 65536) * y
  let p0 = (x % 65536) * y
  let up = {a: p1, by: 16} shiftLeftInt
  return {a: up, b: p0} wrapAdd""", ["wrapAdd"], ["bits"]),
  "wrapMul": lib("""
fn wrapMul({a: int, b: int}) -> int:
  let alo = {a: a, b: 4294967295} andInt
  let blo = {a: b, b: 4294967295} andInt
  let ahi = {a: a, by: 32} shiftRightLogicalInt
  let bhi = {a: b, by: 32} shiftRightLogicalInt
  let low = {x: alo, y: blo} mulLo32
  let c1 = {x: ahi, y: blo} mulLo32
  let c2 = {x: alo, y: bhi} mulLo32
  let cross = {a: c1 + {a: c2, b: 4294967295} andInt, b: 4294967295} andInt
  let up = {a: cross, by: 32} shiftLeftInt
  return {a: low, b: up} wrapAdd""", ["mulLo32", "wrapAdd"], ["bits"]),
  "u64Div": lib("""
fn u64Div({a: int, b: int}) -> int:
  let q = (a ~u64) /i (b ~u64)
  return q ~int"""),
  "u64Mod": lib("""
fn u64Mod({a: int, b: int}) -> int:
  let r = (a ~u64) % (b ~u64)
  return r ~int"""),
  "u64Less": lib("""
fn u64Less({a: int, b: int}) -> bool:
  return (a ~u64) < (b ~u64)"""),
  "u64Str": lib("""
fn u64Str({a: int}) -> str:
  let u = a ~u64
  return u.toStr"""),
  "u64Float": lib("""
fn u64Float({a: int}) -> f64:
  let u = a ~u64
  return u ~f64"""),
  # --- float layout (C#, Rust) ---------------------------------------------
  # Tuck's toStr gives the shortest round-trip digits; these lay them out as
  # another language does. `floatParts` reads them: the digits without
  # leading or trailing zeros, and how many of them precede the point.
  "floatParts": lib("""
fn floatParts({x: f64}) -> {fpNeg: bool, fpDigits: str, fpPoint: int}:
  let s = x.toStr
  var neg = false
  var digits = ""
  var before = 0
  var point = false
  var exp = 0
  var expNeg = false
  var inExp = false
  for i in 0 .. (s.len - 1):
    let c = {t: s, index: i} charAt
    let b = {t: s, index: i} byteAt ^int
    if inExp:
      if c == "-":
        expNeg = true
      elif b >= 48 and b <= 57:
        exp = exp * 10 + (b - 48)
    elif c == "-":
      neg = true
    elif c == ".":
      point = true
    elif c == "e":
      inExp = true
    elif digits == "" and c == "0":
      if point:
        before -= 1
    else:
      digits = digits + c
      if not point:
        before += 1
  if expNeg:
    exp = 0 - exp
  var n = digits.len
  for n > 0 and ({t: digits, index: n - 1} charAt) == "0":
    n -= 1
  let ds = {s: digits, lo: 0, hi: n} strSlice
  return {fpNeg: neg, fpDigits: ds, fpPoint: before + exp}""", ["strSlice"]),
  "strZeros": lib("""
fn strZeros({n: int}) -> str:
  var z = ""
  for k in 0 .. (n - 1):
    z = z + "0"
  return z""", [], ["str"]),
  # Scientific when the leading digit's exponent is below `lo` or at least
  # `hi`. style 0 is .NET (`1E+17`, `1.25E-05`, `Infinity`), 1 Rust's Display
  # (`7`, `inf`), 2 Rust's Debug (`7.0`, `1e16`, `1.25e-5`).
  "floatLayout": lib("""
fn floatLayout({x: f64, lo: int, hi: int, style: int}) -> str:
  let s = x.toStr
  if s == "nan" or s == "-nan":
    return "NaN"
  if s == "inf" or s == "-inf":
    var word = "inf"
    if style == 0 or style == 4:
      word = "Infinity"
    if style == 3:
      word = "Inf"
    if s == "-inf":
      return "-" + word
    if style == 3:
      return "+" + word
    return word
  let f = {x: x} floatParts
  let sign = if f.fpNeg: "-" else: ""
  let ds = f.fpDigits
  let n = ds.len
  if n == 0:
    if style == 2 or style == 4:
      return sign + "0.0"
    return sign + "0"
  let e = f.fpPoint - 1
  if e < lo or e >= hi:
    var m = {t: ds, index: 0} charAt
    if n > 1:
      m = m + "." + ({s: ds, lo: 1, hi: n} strSlice)
    elif style == 4:
      m = m + ".0"
    if style == 4:
      return sign + m + "E" + e.toStr
    let ea = if e < 0: 0 - e else: e
    if style == 0 or style == 3:
      let pad = if ea < 10: "0" else: ""
      let es = if e < 0: "-" else: "+"
      let mark = if style == 0: "E" else: "e"
      return sign + m + mark + es + pad + ea.toStr
    return sign + m + "e" + e.toStr
  let p = f.fpPoint
  if p <= 0:
    return sign + "0." + ({n: 0 - p} strZeros) + ds
  if p >= n:
    if style == 2 or style == 4:
      return sign + ds + ({n: p - n} strZeros) + ".0"
    return sign + ds + ({n: p - n} strZeros)
  return sign + ({s: ds, lo: 0, hi: p} strSlice) + "." + ({s: ds, lo: p, hi: n} strSlice)""",
    ["floatParts", "strSlice", "strZeros"]),
  # C#'s `double.ToString()`
  "csFloatStr": lib("""
fn csFloatStr({x: f64}) -> str:
  return {x: x, lo: -4, hi: 17, style: 0} floatLayout""", ["floatLayout"], []),
  # Go's `%v` and `%g` of a float64 (and `fmt.Println`'s)
  "goFloatStr": lib("""
fn goFloatStr({x: f64}) -> str:
  return {x: x, lo: -4, hi: 6, style: 3} floatLayout""", ["floatLayout"], []),
  # Rust's `{}` and `{:?}` of an f64
  "rsFloatStr": lib("""
fn rsFloatStr({x: f64}) -> str:
  return {x: x, lo: -100000, hi: 100000, style: 1} floatLayout""", ["floatLayout"], []),
  "rsFloatDebug": lib("""
fn rsFloatDebug({x: f64}) -> str:
  return {x: x, lo: -4, hi: 16, style: 2} floatLayout""", ["floatLayout"], []),
  # Rust's `{:.N}`: x rounded to `prec` decimals, half to even on its exact
  # binary value. The exact value is read off the shortest digits: a cut at a
  # lone trailing 5 is a true tie only when that decimal is a dyadic rational
  # (5^(prec+1) divides its digits); otherwise x * 10^prec says which side of
  # the tie x lies on (2.675 is 2.67499..., so `2.67`).
  # little-endian decimal digits times a small factor (factor * 9 + carry
  # must fit an int)
  "digitsTimes": lib("""
fn digitsTimes({ds: Seq[int], k: int}) -> Seq[int]:
  var out: Seq[int] = []
  var carry = 0
  for d in ds:
    let v = d * k + carry
    out = out.push {value: v % 10}
    carry = v /i 10
  for carry > 0:
    out = out.push {value: carry % 10}
    carry = carry /i 10
  return out""", [], ["seq"]),
  # The exact decimal value of a finite `x >= 0`: x = m * 2^k with m an
  # integer below 2^53, so its digits are m * 2^k, or m * 5^-k with -k of
  # them after the point. Halving at or above 2^53 and doubling a fraction
  # are both exact.
  "floatExact": lib("""
fn floatExact({x: f64}) -> {fxDigits: str, fxPoint: int}:
  var m = x
  var k = 0
  for m >= 9007199254740992.0:
    m = m /f 2.0
    k += 1
  for ((m ~int) ~f64) != m:
    m = m * 2.0
    k -= 1
  var ds: Seq[int] = []
  var whole = m ~int
  if whole == 0:
    ds = ds.push {value: 0}
  for whole > 0:
    ds = ds.push {value: whole % 10}
    whole = whole /i 10
  var point = 0
  if k < 0:
    point = 0 - k
  # times 2^k or 5^-k, in factors of at most 2^30 / 5^13
  let base = if k > 0: 2 else: 5
  let most = if k > 0: 30 else: 13
  var left = if k < 0: 0 - k else: k
  for left > 0:
    let step = if left < most: left else: most
    var f = 1
    for j in 1 .. step:
      f = f * base
    ds = {ds: ds, k: f} digitsTimes
    left -= step
  var out = ""
  var i = ds.len - 1
  for i >= 0:
    out = out + ds[i].toStr
    i -= 1
  return {fxDigits: out, fxPoint: point}""", ["digitsTimes"], ["seq", "str"]),
  # Rust's `{:.N}`: the exact binary value, rounded half to even
  "rsFloatFixed": lib("""
fn rsFloatFixed({x: f64, prec: int}) -> str:
  let s = x.toStr
  if s == "nan" or s == "-nan":
    return "NaN"
  if s == "inf":
    return "inf"
  if s == "-inf":
    return "-inf"
  let sign = if ({t: s, index: 0} charAt) == "-": "-" else: ""
  let y = if x < 0.0: 0.0 - x else: x
  var scaled = y
  for j in 1 .. prec:
    scaled = scaled * 10.0
  if scaled < 0.01:
    # far below half a unit of the last place
    if prec == 0:
      return sign + "0"
    return sign + "0." + ({n: prec} strZeros)
  let v = {x: y} floatExact
  var ds = v.fxDigits
  var point = v.fxPoint
  if ds.len <= point:
    ds = ({n: point - ds.len + 1} strZeros) + ds
  if point < prec:
    ds = ds + ({n: prec - point} strZeros)
    point = prec
  let cut = ds.len - (point - prec)
  var digits = {s: ds, lo: 0, hi: cut} strSlice
  var up = false
  if cut < ds.len:
    let first = ({t: ds, index: cut} byteAt ^int) - 48
    var rest = false
    for j in (cut + 1) .. (ds.len - 1):
      if ({t: ds, index: j} byteAt ^int) != 48:
        rest = true
    let last = ({t: digits, index: digits.len - 1} byteAt ^int) - 48
    up = first > 5 or (first == 5 and (rest or last % 2 == 1))
  if up:
    var out = ""
    var carry = true
    var k = digits.len - 1
    for k >= 0:
      var d = ({t: digits, index: k} byteAt ^int) - 48
      if carry:
        d += 1
        carry = d == 10
        if carry:
          d = 0
      out = d.toStr + out
      k -= 1
    if carry:
      out = "1" + out
    digits = out
  let il = digits.len - prec
  let ipart = {s: digits, lo: 0, hi: il} strSlice
  if prec == 0:
    return sign + ipart
  return sign + ipart + "." + ({s: digits, lo: il, hi: digits.len} strSlice)""",
    ["floatExact", "strSlice", "strZeros"], ["str"]),
  # Rust's `{:.N}` of a str: its first N chars
  "rsTruncate": lib("""
fn rsTruncate({s: str, n: int}) -> str:
  let codes = {s: s} strRuneCodes
  if codes.len <= n:
    return s
  let kept = {items: codes, lo: 0, hi: n} seqSlice
  return {codes: kept} strFromRunes""", ["strRuneCodes", "seqSlice", "strFromRunes"]),
  # Rust's width and alignment: `{:>8}`, `{:^9}`, `{:*<5}`; width counts chars
  "rsPad": lib("""
fn rsPad({s: str, width: int, fill: str, side: str}) -> str:
  let n = ({s: s} strRuneCodes).len
  if n >= width:
    return s
  var left = 0
  var right = width - n
  if side == ">":
    left = width - n
    right = 0
  elif side == "^":
    left = (width - n) /i 2
    right = width - n - left
  var out = ""
  for k in 0 .. (left - 1):
    out = out + fill
  out = out + s
  for k in 0 .. (right - 1):
    out = out + fill
  return out""", ["strRuneCodes"]),
  # `{:05}`: zeros after the sign
  "rsZeroPad": lib("""
fn rsZeroPad({s: str, width: int}) -> str:
  if s.len >= width:
    return s
  let c = if s.len > 0: {t: s, index: 0} charAt else: ""
  if c == "-" or c == "+":
    return c + ({n: width - s.len} strZeros) + ({s: s, lo: 1, hi: s.len} strSlice)
  return ({n: width - s.len} strZeros) + s""", ["strZeros", "strSlice"]),
  # `{:?}` of a str: quoted, with Rust's escapes
  "rsDebugStr": lib("""
fn rsDebugStr({s: str}) -> str:
  var out = "\""
  for i in 0 .. (s.len - 1):
    let c = {t: s, index: i} charAt
    if c == "\"":
      out = out + "\\\""
    elif c == "\\":
      out = out + "\\\\"
    elif c == "\n":
      out = out + "\\n"
    elif c == "\t":
      out = out + "\\t"
    elif c == "\r":
      out = out + "\\r"
    elif c == "\0":
      out = out + "\\0"
    else:
      out = out + c
  return out + "\"""""),
  # Rust's `{:?}` of a char: single-quoted, `'` and `\` escaped, `"` not
  "rsDebugCharText": lib("""
fn rsDebugCharText({s: str}) -> str:
  if s == "'":
    return "'\\''"
  elif s == "\\":
    return "'\\\\'"
  elif s == "\n":
    return "'\\n'"
  elif s == "\t":
    return "'\\t'"
  elif s == "\r":
    return "'\\r'"
  elif s == "\0":
    return "'\\0'"
  return "'" + s + "'""""),
  "rsDebugStrs": lib("""
fn rsDebugStrs({items: Seq[str]}) -> str:
  var parts: Seq[str] = []
  for x in items:
    let d = {s: x} rsDebugStr
    parts = parts.push {value: d}
  return "[" + ({parts: parts, sep: ", "} joinStr) + "]"""", ["rsDebugStr"]),
  "rsDebugFloats": lib("""
fn rsDebugFloats({items: Seq[f64]}) -> str:
  var parts: Seq[str] = []
  for x in items:
    let d = {x: x} rsFloatDebug
    parts = parts.push {value: d}
  return "[" + ({parts: parts, sep: ", "} joinStr) + "]"""", ["rsFloatDebug"]),
  "rsDebugInts": lib("""
fn rsDebugInts({items: Seq[int]}) -> str:
  let parts = {items: items} seqStrs
  return "[" + ({parts: parts, sep: ", "} joinStr) + "]"""", ["seqStrs"]),
  # `{:x}`, `{:X}`, `{:b}`, `{:o}` of a non-negative int
  "rsRadix": lib("""
fn rsRadix({n: int, base: int, upper: bool}) -> str:
  let lowerDigits = "0123456789abcdef"
  let upperDigits = "0123456789ABCDEF"
  if n == 0:
    return "0"
  var v = n
  var out = ""
  for v > 0:
    let d = v % base
    if upper:
      out = ({t: upperDigits, index: d} charAt) + out
    else:
      out = ({t: lowerDigits, index: d} charAt) + out
    v = v /i base
  return out"""),
  # --- Java -------------------------------------------------------------------
  # `Double.toString`: the shortest digits, an exponent below 1e-3 or from
  # 1e7 (`1.0E-5`, `1.234E7`), a fraction always (`45.0`)
  "jvFloatStr": lib("""
fn jvFloatStr({x: f64}) -> str:
  return {x: x, lo: -3, hi: 7, style: 4} floatLayout""", ["floatLayout"], []),
  # `AbstractCollection.toString`: `[a, b]`
  "jvSeqStr": lib("""
fn jvSeqStr({parts: Seq[str]}) -> str:
  return "[" + ({parts: parts, sep: ", "} joinStr) + "]"""", [], ["str"]),
  # `AbstractMap.toString`: `{k=v, k2=v2}`
  "jvMapStr": lib("""
fn jvMapStr({keys: Seq[str], vals: Seq[str]}) -> str:
  var parts: Seq[str] = []
  for i, k in keys:
    parts = parts.push {value: k + "=" + vals[i]}
  return "{" + ({parts: parts, sep: ", "} joinStr) + "}"""", [], ["str", "seq"]),
  # a HashSet's `add`: no duplicates
  "seqUnique": lib("""
fn seqUnique[T]({items: Seq[T]}) -> Seq[T]:
  var out: Seq[T] = []
  for x in items:
    var seen = false
    for y in out:
      if y == x:
        seen = true
    if not seen:
      out = out.push {value: x}
  return out""", [], ["seq"]),
  "seqAddUnique": lib("""
fn seqAddUnique[T]({items: Seq[T], value: T}) -> Seq[T]:
  for x in items:
    if x == value:
      return items
  return items.push {value: value}""", [], ["seq"]),
  # a TreeSet's `add`: sorted, no duplicates
  "seqAddSorted": lib("""
fn seqAddSorted[T]({items: Seq[T], value: T}) -> Seq[T]:
  var out: Seq[T] = []
  var placed = false
  for x in items:
    if x == value:
      return items
    if not placed and value < x:
      out = out.push {value: value}
      placed = true
    out = out.push {value: x}
  if not placed:
    out = out.push {value: value}
  return out""", [], ["seq"]),
  # `String.split(sep)` with a literal separator: trailing empty strings dropped
  "jvSplit": lib("""
fn jvSplit({s: str, sep: str}) -> Seq[str]:
  let parts = {s: s, sep: sep} strSplit
  var n = parts.len
  for n > 0 and parts[n - 1] == "":
    n -= 1
  if n == 0 and s == "":
    return [""]
  return {items: parts, lo: 0, hi: n} seqSlice""", ["strSplit", "seqSlice"]),
  # `String.compareTo`: the first differing char's difference, else the lengths'
  "jvStrCompare": lib("""
fn jvStrCompare({a: str, b: str}) -> int:
  let n = if a.len < b.len: a.len else: b.len
  for i in 0 .. (n - 1):
    let x = ({t: a, index: i} byteAt) ~int
    let y = ({t: b, index: i} byteAt) ~int
    if x != y:
      return x - y
  return a.len - b.len""", [], ["str"]),
  "strIndexFrom": lib("""
fn strIndexFrom({s: str, sub: str, start: int}) -> int:
  let from = if start < 0: 0 else: start
  for i in from .. (s.len - sub.len):
    let found = {s: s, sub: sub, pos: i} strMatchAt
    if found:
      return i
  return -1""", ["strMatchAt"]),
  "strReverse": lib("""
fn strReverse({s: str}) -> str:
  var out = ""
  for c in ({s: s} strChars):
    out = c + out
  return out""", ["strChars"]),
  "f64Floor": lib("""
fn f64Floor({x: f64}) -> f64:
  let t = (x ~int) ~f64
  if t > x:
    return t - 1.0
  return t""", [], []),
  "f64Ceil": lib("""
fn f64Ceil({x: f64}) -> f64:
  let t = (x ~int) ~f64
  if t < x:
    return t + 1.0
  return t""", [], []),
  # `System.arraycopy`: `dst` with `n` elements of `src` from `sp` written at `dp`
  "seqCopyInto": lib("""
fn seqCopyInto[T]({dst: Seq[T], dp: int, src: Seq[T], sp: int, n: int}) -> Seq[T]:
  var out = dst
  for i in 0 .. (n - 1):
    {items: out, index: dp + i, value: src[sp + i]} setAt
  return out""", [], ["seq"]),
  "csBoolStr": lib("""
fn csBoolStr({b: bool}) -> str:
  if b:
    return "True"
  return "False"""", [], []),
  # IEEE specials: Tuck has no literal for them, so they are computed
  "f64Nan": lib("""
fn f64Nan() -> f64:
  let z = 0.0
  return z /f z""", [], []),
  "f64Inf": lib("""
fn f64Inf() -> f64:
  let z = 0.0
  return 1.0 /f z""", [], []),
  "intMax": lib("""
fn intMax({a: int, b: int}) -> int:
  if a > b:
    return a
  return b""", [], []),
  "intPow": lib("""
fn intPow({a: int, n: int}) -> int:
  var r = 1
  for k in 1 .. n:
    r = r * a
  return r""", [], []),
  "seqSumInt": lib("""
fn seqSumInt({items: Seq[int]}) -> int:
  var t = 0
  for x in items:
    t += x
  return t""", [], ["seq"]),
  "seqSumF64": lib("""
fn seqSumF64({items: Seq[f64]}) -> f64:
  var t = 0.0
  for x in items:
    t += x
  return t""", [], ["seq"]),
  "strChars": lib("""
fn strChars({s: str}) -> Seq[str]:
  var out: Seq[str] = []
  let codes = {s: s} strRuneCodes
  for c in codes:
    let one = {code: c} strFromRune
    out = out.push {value: one}
  return out""", ["strRuneCodes", "strFromRune"]),
  "intMin": lib("""
fn intMin({a: int, b: int}) -> int:
  if a < b:
    return a
  return b""", [], []),
  # Python's `repr` of a list of strs: `['a', 'b']`
  "pyReprStrs": lib("""
fn pyReprStrs({items: Seq[str]}) -> str:
  var parts: Seq[str] = []
  for x in items:
    parts = parts.push {value: "'" + x + "'"}
  return "[" + ({parts: parts, sep: ", "} joinStr) + "]"""", [], ["str", "seq"]),
  # every character of `s` that is one of `chars` replaced by `repl`
  # (Kotlin's `s.replace("[$chars]".toRegex(), repl)`)
  "strReplaceAnyOf": lib("""
fn strReplaceAnyOf({s: str, chars: str, repl: str}) -> str:
  let set = {s: chars} strChars
  var out = ""
  for c in ({s: s} strChars):
    if {items: set, value: c} seqContains:
      out = out + repl
    else:
      out = out + c
  return out""", ["strChars", "seqContains"]),
}.toTable

proc libNames*(): seq[string] =
  for k in LibFns.keys: result.add k

proc libFieldNames*(): seq[string] =
  ## Every name a helper reads as a field (`f.neg`). Tuck fields and fns
  ## share one call namespace, so no fn may take one of these names.
  result.add "runeAt"   # read by emitted code only (Go's `range` over a string)
  for k in LibFns.keys:
    let src = LibFns[k].src
    var i = 0
    while i < src.len:
      if src[i] == '.' and i + 1 < src.len and src[i + 1] in {'a'..'z'} and
         i > 0 and src[i - 1] in IdentChars:
        var j = i + 1
        while j < src.len and src[j] in IdentChars: inc j
        let name = src[i + 1 ..< j]
        if name notin result: result.add name
        i = j
      else: inc i

proc paramNames*(name: string): seq[string] =
  ## The parameter names of helper `name`, read off its signature line.
  let head = LibFns[name].src.splitLines[0]
  let a = head.find("({")
  let b = head.find("})")
  if a < 0 or b < 0: return
  # split at the commas outside brackets: `m: Map[K, V], key: K`
  var depth = 0
  var cur = ""
  for c in head[a + 2 ..< b] & ",":
    case c
    of '[', '{', '(': inc depth; cur.add c
    of ']', '}', ')': dec depth; cur.add c
    of ',':
      if depth == 0:
        if cur.strip.len > 0: result.add cur.split(":")[0].strip
        cur = ""
      else: cur.add c
    else: cur.add c
