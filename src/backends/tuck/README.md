# The Tuck backend

`--target-lang:tuck` writes [Tuck](https://github.com/kobi2187/tuck) source
instead of Nim. Tuck is a systems language that itself compiles to Nim, Odin
and D. The output is meant to be read and finished by a person: everything the
backend cannot translate is reported at the top of the file and, where a value
is needed, stood in for by a typed `pending` fn, so the file still checks,
builds and runs.

The backend emits the subset of Tuck that XLang can express: objects,
interfaces, enums, fns, members, `match`, loops. It does not emit Tuck's own
features (actors, tasks, `select`, decision tables, registries). It does meet
the rules Tuck enforces on ordinary code: payload calls, hoisting, `[io]`
effects, `discard`, immutable parameters, initialised variables.

```sh
transpiler prog.xljs --target-lang:tuck            # transpiler_output/prog.tuck
transpiler prog.xljs --target-lang:tuck --stdout   # print it
transpiler prog.xljs --target-lang:tuck --xlang    # also write the lowered tree
tuck ch prog.tuck && tuck b prog.tuck && ./prog
```

`--target-lang` needs the `:` (or `=`) form: `-t tuck` with a space does not
parse.

## Pipeline

```
.xljs ─ load ─ analyzeProgram ─ tuckDefaultPassIDs (fixed point) ─ tuck_model ─ tuck_emit ─ .tuck
```

| Module | Role |
|---|---|
| `src/transforms/tuck_passes.nim` | The pass list, the Tuck counterpart of `nim_passes.nim`. |
| `src/transforms/passes/to_tuck/` | Lowerings whose shared versions assume Nim: C-style `for`, do-while, `External_Interface`, `External_Property`. |
| `tuck_names.nim` | Tuck's reserved words (its own, its attributes, and its three host languages'), the std fn names that share the call namespace, and the name shaping (`MAX_SIZE` → `maxSize`, `type` → `xType`). |
| `tuck_model.nim` | One pass over the lowered tree: every type, member, fn and const, with Tuck types and Tuck names. It flattens inheritance, resolves which interfaces each class really satisfies, and reserves every name, so the emitter never invents one that collides. |
| `tuck_lib.nim` | Helpers written in Tuck for what a source's standard library has and Tuck's std does not (`strings.Index`, `strconv.Atoi`, slicing, UTF-8 runes...). A file gets only those it calls, so it builds with nothing but Tuck's std. |
| `tuck_emit.nim` | Statements and expressions, each expression carried as an `Ex` (code, type, syntactic form), so that the place it lands in can hoist or parenthesise it. |
| `tuck_backend.nim` | `generateTuck` and the output path. |

The Nim-only steps of the Nim pipeline (enum normalisation, sanitisation,
generic fix-up, primitive mapping) do not run.

### Passes

| Pass | Does |
|---|---|
| `tpNormalizeOperators`, `tpNormalizeSimple` | shared |
| `tpTuckForLoop` | `for (i = a; i < b; i++)` with a stable bound → `for i in a .. (b - 1)`; any other C `for` → `while`, its step copied before each `continue` |
| `tpTuckDoWhile` | `do body while (c)` → `var doFirst = true; for doFirst or c: doFirst = false; body` (a `continue` still tests `c`) |
| `tpTernaryToIf` | shared: `c ? a : b` → if node, emitted as Tuck's value `if` |
| `tpTuckInterface` | `External_Interface` → `InterfaceDecl` |
| `tpTuckProperty` | auto property → field; computed property → getter fn of the same name plus `setX(value)` |
| `tpStringInterpolation` | shared: `$"..."` → concatenation |

Not in the list, on purpose:

- `tpSwitchFallthrough` and `tpGoTaglessSwitchToIf` turn switches into
  if-chains but keep each arm's `break`, which in an if-chain leaves the
  enclosing loop instead of the switch. The emitter does both itself.
- `tpNullCoalesce` tests `!= nil`, which means nothing for Tuck values (see
  Null below). The emitter lowers `??` itself.

## What the emitter guarantees

- **Payload calls.** Every call is postfix: `{x: 1, y: 2} f`, `p.move {dx: 1}`,
  and `p.norm` for no arguments. Positional source arguments are named from
  the callee's parameters; defaults are filled in.
- **Hoisting.** A call that cannot sit where it appears (as another call's
  payload or receiver, TK-PA13) is bound to a `let` first. An expression that
  needs statements (an `if` with statements in a branch, a short-circuit whose
  right side needs them, `i++` as a value) becomes a temp variable assigned
  ahead of the statement. A `while` whose condition needs statements becomes
  `loop:` + the statements + `if not (c): break`.
- **Effects.** A fn that prints, exits, or calls a pending stub is `[io]`, and
  so is every fn that calls one (fixpoint). An interface member is `[io]` when
  any implementation is, and the implementations follow it.
- **`discard`.** A call whose value is unused gets ` discard`; a void call
  never does.
- **Parameters** are immutable: one that the body assigns is copied into
  `var pVar = p` first.
- **Variables** are always initialised: a declaration without one gets its
  type's zero value (an object's is a construction naming every field).
  `let` vs `var` follows whether the fn assigns it.
- **Names.** Every value name is camelCase and every type name PascalCase. A
  name is never a Tuck keyword or a host-language keyword, and never folds
  (TK-TY50) onto another name in its scope. A field, which shares the call
  namespace with fns, never takes a std fn's name (`count` → `countValue`).
- **Numbers.** All integer widths are `int` and all floats `f64`. Division is
  `/i` or `/f` by operand type; Python, JavaScript and TypeScript `/` is true
  division. Mixed arithmetic converts with `~f64`.
- **Members.** Methods take an explicit `{self: T, ...}`. Base-class fields
  and inherited methods are copied into each object, since Tuck has no
  inheritance. An object `satisfies` an interface only when it implements
  every member, so the conformance Tuck checks holds. A concrete value enters
  a `Seq[Iface]` through a typed `let`.
- **Switch.** It becomes `match` when the subject is an int, string or enum
  and every label is a literal or variant, with one arm per value and `_:`
  unless an enum is covered. Otherwise it becomes an if-chain on a subject
  evaluated once. Stacked labels share a body (except in Go, where an empty
  case does nothing). A case marked `caseFallthrough`, or for C-family sources
  one not ending in a jump, runs the following bodies too. A `break` nested
  inside an arm still leaves only the switch: the arm runs inside a one-pass
  `loop:`.

## Where the output differs from the source

The header of each file lists the ones it hit.

| Source | Tuck output |
|---|---|
| object references, aliasing | Tuck objects are values. Outside Go's pointer, slice and map parameters (below), a callee that mutates an object it was passed changes its own copy; the caller does not see it (`tests/tuck/cases/zoo.xlang` shows this). Two variables never alias one object. |
| `null`, `x == null`, `a ?? b` | Values are never absent. `null` is read as the expected type's zero value, so for an int, string, float or bool, `x == null` tests for that zero value and `a ?? b` is `if a == zero: b else: a`. For an object, a comparison folds to `false`/`true` and `a ?? b` is `a`. `a?.b` is `a.b`. |
| exceptions | `throw` → `printError` + `{code: 1} exit`. `try` runs its body inline; `catch` blocks are dropped; `finally` runs after. |
| constructor chaining (`base(...)`, `this(...)`) | not translated (reported) |
| module-level variables | one that nothing writes is not state: with a literal value it becomes a `const`, with any other a fn of no parameters returning the value (`var primes = []int{2, 3}` → `fn primes() -> Seq[int]`, read as `{} primes`). One that is written is not translated: Tuck has no global mutable state. Static class variables likewise. |
| labelled `break` / `continue` | treated as plain |
| several results, tuples | an inline record: `func divmod(a, b int) (int, int)` → `fn divmod(...) -> {v0: int, v1: int}`, fields named after named results when there are any. `q, r := divmod(a, b)` binds the record to a temp and reads each field; `a, b = b, a` reads every value into a temp first when a target is also read. `_` binds nothing. |
| `break` and `continue` in one switch arm | the `break` leaves the enclosing loop (reported) |
| integer widths, unsigned types | all `int`. From Go, the type keeps its width and the arithmetic wraps as Go's does: `+ - * <<` on `uint8/16/32` and `* <<` on `int8/16/32` are masked (rune `+ -` are not: code points stay far from the edge), unary `-` and `^` on an unsigned wrap, `uint32(x)` and the other conversions wrap or sign-extend. A `uint64` (or `uint`) is its bit pattern in an `int`: `+ - *` go through wrapping helpers, `/ %` and `< <= > >=` are unsigned, `>>` is logical, and it prints unsigned. Signed `int`/`int64` overflow is a runtime error in Tuck where Go wraps. |
| Go constants | evaluated at translation time when Go could (integer, string and bool operators, conversions, `len` of a constant string), so `runeErrorByte0 = t3 \| (RuneError >> 12)` is a plain `const`. An untyped float constant beside an int (`u >= 1e9`) is an int constant. |
| Go fixed-size arrays | `[N]T` is a Seq of N zero values; a keyed literal (`[16]T{0: a, 4: b}`) is dense and padded to N. |
| `math/bits` | `TrailingZeros`, `LeadingZeros`, `OnesCount`, `Len`, `ReverseBytes`, `RotateLeft` (64-bit forms) through Tuck's `std/bits`. |
| Go rune literals, `rune` | `int` code points (`'a'` → `97`), as in Go |
| float printing | `12.0`, where Go prints `12` |
| library calls | console printing, `Math`, string and list basics are mapped to Tuck's std. Any other external call becomes a typed `pending` fn. |
| Go `error` | a `str`, its message; `nil` is `""`, so `err != nil` is `err != ""`, `errors.New(m)` is `m`, `fmt.Errorf` formats one, `err.Error()` is `err`, and a value of a type with an `Error()` method becomes its message where an `error` is wanted. A nil error prints `<nil>`. `errors.Is` compares messages. |
| Go `fmt`, `strings`, `strconv` | `Sprintf`/`Errorf`/`Printf` with a literal format become concatenation (widths and precisions dropped, reported; floats print as Tuck prints them); `strings.Contains`, `Index`, `LastIndex`, `HasPrefix`, `HasSuffix`, `Repeat`, `ToLower`/`ToUpper` (ASCII), `TrimSpace`, `Fields`, `Split`, `ReplaceAll`, `Join`, and `strconv.Atoi`/`Itoa` call helpers with Go's semantics (byte offsets, -1, Atoi's error text). A `strings.Builder` is a `str`: `sb.WriteString(x)` is `sb = sb + x`. |
| Go pointer, slice and map parameters | a fn that writes through one (`p.X = 1`, `*p = v`, `xs[i] = v`, `m[k] = v`, a mutating method, or passing it on to a fn that does) returns it after its own results, and every call whose argument is a variable or field assigns it back: `scale(&p, 2)` → `let ret = {p: p, k: 2} scale` / `p = ret`. Rebinding the parameter itself (`xs = append(xs, v)`) stays local, as in Go. A value receiver (`func (p Point)`) that the method writes is a local copy. |
| Go maps | the generic record `Map[K, V]` (two parallel Seqs) and helpers: `m[k]` reads the zero value when absent, `v, ok := m[k]`, `m[k] = v`, `m[k] += v`, `delete`, `len`, `range` (in insertion order, one of the orders Go allows) and literals. Lookups are linear. A Map is a value, so a callee that writes to a map it was passed changes its own copy (as with objects). `sort.Strings`/`Ints` sort in place by assigning a sorted copy. |
| Go slices, `make`, `string(r)`, `range s` | `xs[lo:hi]` and `s[lo:hi]` are copies (`seqSlice`, `strSlice`): a Tuck Seq is a value, so a write through a slice does not reach the array it came from. `make([]T, n)` is `n` zero values. `string(r)` is the UTF-8 text of `r`. `range` over a string yields byte offsets and code points, as in Go. `s[i]` is the byte at offset `i` (an `int`). |
| Go `[]byte`, `[]rune`, `copy`, `append` | both are `Seq[int]`; the element type remembers which, so `string(bs)` decodes bytes and `string(rs)` encodes code points, and `[]byte(s)` / `[]rune(s)` go the other way. `copy(dst, src)` assigns `dst` its updated copy (a string source is its bytes) and is the count copied. `append(xs, a, b)` pushes each; `append(xs, ys...)` and `append(bs, s...)` concatenate. |
| Go variadic parameters | `...T` is a `Seq[T]`: a call's trailing arguments become one list (`[]` for none), and `f(xs...)` passes `xs`. |
| Go `nil` slices and maps | `xs == nil` is `xs.len == 0` (reported): an empty slice and a nil one are the same here. |
| function types and values | a `fnsig` per shape (`func(int) int` → `fnsig FnIntToInt = {v0: int} -> int`, `[io]` when a fn stored in one does I/O); a fn named as a value is `:name`, a call through one `{v0: x} f`. A lambda that captures nothing is lifted to a fn of its own (`mainFn`). Tuck has no closures, so one that captures locals is converted where it can be: a local closure (`mul := func(x int) int { return x * k }`) that is only ever called and never writes what it captures is lifted with its captures as extra parameters (`{x: x, k: k} scaleMul`), each call passing their values as they stand; `sort.Slice` / `sort.SliceStable` lift the less fn the same way and sort a permutation of indices (stable). Any other capturing lambda is a `pending` stub. |
| `fmt.Print`, `fmt.Sprint` | a space between two operands only when neither is a string, as Go writes them. |
| C# text of a `double`, a `bool` | as .NET writes them: the same shortest round-trip digits Tuck prints, laid out as `7`, `0.0001`, `1E-05`, `1E+17`, `-0`, `NaN`, `Infinity`, and `True`/`False` (`csFloatStr`, `csBoolStr`). |
| C# `string` methods | `Contains`, `StartsWith`, `EndsWith`, `IndexOf`, `LastIndexOf`, `Substring`, `ToUpper`/`ToLower` (ASCII), `Trim` (ASCII space), `Replace`, `Split`, `string.Join`, `string.IsNullOrEmpty`/`IsNullOrWhiteSpace`. Offsets are byte offsets, which agree with C#'s UTF-16 offsets on ASCII text; comparisons are ordinal. |
| C# `StringBuilder` | a `str`, its text so far: `new StringBuilder(s)` is `s`, `Append(x)` is `sb = sb + x`, `AppendLine`, `Clear`, `ToString()` and `Length`. |
| C# `List<T>`, `Dictionary<K, V>` | a `Seq` and a `Map`: `new List<T>()` is `[]` and a collection initializer a list literal. `Add`, `Insert`, `RemoveAt`, `Remove`, `AddRange`, `Clear`, `Sort`, `Reverse` assign the receiver its new value; `Contains`, `IndexOf`, `Count`. On a dictionary: `ContainsKey`, `Add`, `Remove`, `Clear`, `Count`, `Keys`, `Values`, `d[k]`. `Sort` on strings is ordinal where .NET's default compares by culture. |
| C# interface properties | `string Name { get; }` in an interface is a getter fn the implementing objects define (`fn name`), as a computed property in an object is; a setter adds `setName`. An object that implements one with an auto-property (a field) does not satisfy the interface (reported). |
| generics, async, LINQ, comprehensions, events, ... | not lowered: each value becomes a `pending` stub (`untranslatedX`) and the construct is reported |

A `pending` fn checks and builds. `tuck ch` lists every one. When a stub is
reached, the Nim build prints `TUCK PENDING: name invoked (not implemented)`
to stderr and returns the Nim default of its type.

## Tests

`tests/tuck/run.sh` runs each case in `tests/tuck/cases/` through the pipeline
end to end:

1. transpile, compared with `expected/NAME.tuck`
2. `tuck ch`
3. `tuck b`
4. run, comparing stdout and the exit code with `expected/NAME.out`

The cases come in four forms: XLang text (`.xlang`), Go (`.go`), C# (`.cs`,
through the Roslyn parser, built from a copy of its sources so its tracked
`obj/` is untouched), and raw `.xljs` for source-specific kinds no parser
produces.
`make_lowering_xljs.py` writes the raw one. `--bless` rewrites the expected
files, and their diff is the review of an emitter change.

The script needs `nim` on PATH. For stages 2-4 it uses the Tuck compiler from
`$TUCK`, else `tuck` on PATH, else `../tuck/tuck`; without one those stages
SKIP. Go cases need `go`, C# cases `dotnet`. The expected output of every Go
and C# case is the source program's own output, byte for byte.

## Tuck compiler defects worked around

Found while testing; each is avoided in what the emitter writes, and each
reproduces with a few lines of hand-written Tuck.

- A call inside an operator in a `push` payload (`xs.push {value: {s: a} f + b}`)
  makes the Nim lowering fail `assertTreeIds` ("id ... is held by two
  nodes"). The emitter binds a pushed value to a `let` unless it is a name or
  a field read.
- The same failure follows a list literal anywhere in a method call's payload
  (`st.peek {vs: [5]}`), for any method; a free fn's payload is fine. The
  emitter binds a method argument to a `let` unless it is a name or a field
  read.
- A generic record literal with an annotation but no constructor
  (`let m: Map[str, int] = {keys: [], values: []}`) checks but fails the Nim
  build; the emitter always writes the constructor (`... Map`).
- The `.push {key}` field shorthand fails when the element type is a type
  parameter; the emitter always writes `{value: v}`.
- A zero-parameter call through an interface used as the receiver of another
  call (`s.area.toStr`, `s: Shape`) reaches the Nim emitter unlowered and
  trips its assertion ("an interface call reached the emitter unlowered").
  The emitter binds such a call to a `let` before calling on it.

## Parser defects seen while testing

These limit what reaches the backend from real sources; none is the backend's.

- Go: fixed alongside this backend: tuple assignment and `x, err := f()`
  kept only their first name, `for k, v := range` lost `v`, composite literals
  arrived as untyped arrays of assignments, named results, grouped
  declarations and `iota` were lost, literals arrived undecoded, `+=` and
  `fallthrough` were dropped, the init statement of `if init; c` and
  `switch init; x` was dropped, `nil`/`true`/`false` arrived as identifiers,
  and the `...` of a call `f(xs...)` was lost (it is now a `spread` unary).
- C#: fixed alongside this backend: numeric literals arrived as strings,
  compound assignments (`+=`) lost their operator, `new T(...)` and its
  initializers were untyped, `var` locals had no type (the semantic model now
  supplies one), and return, parameter, foreach, cast and other written types
  were raw text (`"List<string>"`) rather than type nodes.
- Python: function bodies arrive empty.
- TypeScript: `typescript_json_to_xlang.nim` does not compile
  (`convertTypeParameter` is undeclared).
- XLang text format: there is no `+=`, and a prefix operator applies only to
  an atom. (Annotation lists dropping every class member after the first was
  fixed alongside this backend.)
- Not a parser defect, but found the same way: `tpNormalizeOperators` and
  `tpNormalizeSimple` are registered with no node kinds, and the fixed-point
  driver applies a pass only to the kinds it registers. So neither ever runs,
  for either backend. This is why the emitter handles the `??` operator
  itself.
