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
tuck ch prog.tuck --stdlib:stdlib-project && tuck b prog.tuck --stdlib:stdlib-project && ./prog
```

The output is built against Tuck's project stdlib (`--stdlib:stdlib-project`,
`tuck/stdlib-project/modules`), which shadows `std/` and adds what `std/`
lacks; the compat modules use its `math` (libm's `fmod`, `floor`, ...). The
test harness passes the flag itself (`TUCK_STDLIB=` builds against `std/`).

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
| `tuck_lib.nim` | The compat modules (below), compiled in: each fn's signature read for what a call needs, and the modules a translation imports written beside it. |
| `tuck_emit.nim` | Statements and expressions, each expression carried as an `Ex` (code, type, syntactic form), so that the place it lands in can hoist or parenthesise it. |
| `tuck_backend.nim` | `generateTuck` and the output path. |
| `tuck_project.nim` | Project mode (`--project`): a directory as modules that import each other. |

The Nim-only steps of the Nim pipeline (enum normalisation, sanitisation,
generic fix-up, primitive mapping) do not run.

### Project mode

```sh
transpiler DIR --target-lang:tuck --project --out:OUT
```

Translated one file at a time, a type, fn or constant another file declares
can only be a `pending` stub. With `--project`, every `.xljs` under `DIR`
(a front end's directory output) is lowered first, and the set is
translated as Tuck modules, one `.tuck` each in `OUT`, that import each
other:

- **What refers to what.** Each file's top-level names are indexed, and
  each name a file uses that another declares is resolved to that file:
  the one it imports (a front end's `xnkImport`: Haxe writes the modules
  whose types a module uses), else one in its own directory, else the only
  one. A Go package (a directory) is one unit, since a type's methods may
  be in its other files.
- **Unique type names.** A type name two files declare (`h2d.Object`,
  `h3d.scene.Object`) keeps its name in the first file by path, and in each
  other takes the shortest qualified name that is free (`SceneObject`,
  `PbrLight`, `ScenePbrLight`, ...). Every reference is renamed as the
  declaration it resolves to, so a cycle merging both, or a module
  importing both, still tells them apart.
- **Cycles.** Tuck refuses an import cycle, so the files of each cycle (a
  strongly connected component) become one module, named after the first
  (`app.Counter` and `app.Pair` → `appCounter`). An interface and the
  classes satisfying it share a module too, while Tuck's own module for
  interface variants trips std's error policy
  (`tests/tuck/defects/interface_across_modules`).
- **Building a module.** Its own declarations, plus the type declarations
  it needs from the modules it imports (the type mapper must know them),
  marked foreign: a class this module's classes inherit from whole (its
  methods are copied into the subclasses), any other as its shape (fields
  and signatures, bodies emptied). After the build, each foreign type takes its home
  model's names and members, and each foreign fn and constant is the home
  model's own: modules are built in dependency order, so names, `[io]` and
  write-backs are settled where they are declared. Only the module's own
  declarations are written, after an `import` of each module it uses.

`tests/tuck/projects/NAME/` holds project cases: the sources, how they run
in their own language (`run`), and its output (`expected.out`, by
`run.sh --reference`).

### The source language's library: compat modules

As the Nim backend imports `gocompat` and `csharp_compat`, a translated Tuck
file imports Tuck modules that mimic its source language's library. They are
`compat_libs/tuck/*.tuck`, real Tuck, each checked on its own (`tuck ch`):

| Module | Holds |
|---|---|
| `xlcore` | what every source language needs and Tuck's std does not have: byte and rune text, Go-style string functions (`strIndex`, `strSplitAll`, ...), the `Map` type, sequence helpers, wrapping integers, float layout |
| `pycompat` | Python's builtins (`builtins_sorted`, `builtins_int_Str`, ...) and str/list/dict methods (`str_startswith`, `dict_get_Or`, ...) |
| `ktcompat` | Kotlin's stdlib: collection conversions and set operations, `joinToString`, `first`/`last`, number and Char conversions, `String.toInt` |
| `javacompat` | Java's String, StringBuilder, List/Deque/Stack, Set/SortedSet, Collection and Map methods, and `Math`/`Integer`/`Long`/`Double`/`Character` statics; Kotlin reaches it after its own |
| `gocompat` | Go's `strings`, `strconv`, `errors`, `math/bits` and `sort`, and `strings.Builder`'s methods |
| `cscompat` | C#'s string, StringBuilder, List and Dictionary methods, `string.Join`/`IsNullOrEmpty` |
| `phpcompat` | PHP's string and array functions (`php_explode`, `php_substr_Len`, `php_sort`, ...); a result that is `false` when there is none (`strpos`) is a `T?` |
| `rscompat` | Rust's str/String, char, Vec/slice, HashSet/BTreeSet, HashMap and integer methods (an `Option` result is a `T?`), and its `{}`/`{:?}` text |

The emitter finds a library call in the language's module by name, so what a
module declares is what is covered:

| Source | Compat fn |
|---|---|
| `x.m(args)` | `<Kind>_m({recv: x, ...})`, Kind the receiver's type as the source spells it, most specific first (`str`, `list`, `dict` in Python; `String`/`StringBuilder`, `List`/`Collection`, `SortedSet`/`Set`, `Map` in Java; `String`/`str`, `char`, `Vec`/`slice`, `HashMap`, `i64` in Rust; `MutableList`/`List`/`Collection`/`Iterable`, `Char`, `Int` in Kotlin; `string`, `List`, `Dictionary` in C#) |
| `Owner.f(args)` | `<Owner>_f` (`dict.fromkeys` → `dict_fromkeys`) |
| `f(args)` | `builtins_f` (Python), `kotlin_f` (Kotlin), `php_f` (PHP) |

Two modules may declare one name (Python's `str_split`, Rust's): no program
imports both. What one program can import must not be one name to Nim, which
Tuck builds through and which ignores underscores and the case of all but the
first letter: `tuck_lib` checks this when the transpiler starts.

Tuck has no overloading: a name's variants are `<name>_<Tag>`, and the first
in the module whose parameter types take the arguments' types is called
(`builtins_max_Ints({xs: Seq[int]})` before `builtins_max_Floats`). A str goes
where a Python fn takes a list as its characters, a dict as its keys; a
tuple literal goes as a list. An argument is read as the type the receiver
implies (`m.put(k, newMap())` with `m` a `Map[str, Map[A, B]]` takes a
`Map[A, B]`). A `#:` line above a fn says what its result is beyond its Tuck
type (`set`, `sortedset`, `char`, `chars`) and how it is called:

- `mutates`: the fn returns the receiver's new value, which is assigned back
  to the receiver's place (`xs = {recv: xs, e: v} List_add`), including a
  receiver read out of a collection (`m.get(k).add(v)` stores into `m`). A
  free or qualified fn changes its first argument this way (PHP's
  `sort($xs)`, Go's `sort.Ints(xs)`).
- `chains`: as a value, the call is the receiver (`sb.append(a).append(b)`).
  A `mutates` fn without it matches only as a statement.
- `note: text`: what a reader of the translation is told where it is used.

A fn that raises in the source ends the program as an uncaught exception
does: the message on stderr, exit 1.

What stays in the emitter is what a library fn cannot do in Tuck, or what is
the language rather than its library: comprehensions, Kotlin's lambda
operations (`map`, `filter`, `any`...; Tuck has no closures), a value
`if`/`when`, truthiness, varargs (`String.join(sep, a, b)`), a method that
changes its receiver and returns something else (an iterator's `next`, a
Stack's `pop`), an element read or store (`xs.get(i)` is `xs[i]`), `equals` as
`==`, `length()`/`size()` as `.len`, an enum's methods, and a conversion that
is the value's own text (`String.valueOf`, which knows the program's types).

The transpiler writes the modules a file imports beside it (`--stdout`
leaves that to the caller; `tests/tuck/run.sh` copies them). Two names Nim
would read as one (it ignores case past the first letter, and underscores)
fail the transpiler's build: Tuck keeps names as written.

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
| exceptions | `throw` → `printError` + `{code: 1} exit`. `try` runs its body inline; `catch` blocks are dropped; `finally` runs after it, and before a `return` inside it. (GAPS.md 4) |
| constructor chaining (`base(...)`, `this(...)`) | not translated (reported) |
| module-level variables | one that nothing writes is not state: with a literal value it becomes a `const`, with any other a fn of no parameters returning the value (`var primes = []int{2, 3}` → `fn primes() -> Seq[int]`, read as `{} primes`). One that is written is not translated: Tuck has no global mutable state. Static class variables likewise. |
| labelled `break` / `continue` (Go, Rust) | Tuck loops take no labels. The `tuck-labels` pass lowers a jump that names an enclosing loop or switch from inside a nested one: it sets a flag (`leave_Outer` / `again_Outer`) and leaves the innermost level, and each level out checks the flag after the statement it left, until the labelled body, which does what the jump asked. A jump straight in the labelled body is plain. A label only a `goto` names is not translated. |
| several results, tuples | an inline record: `func divmod(a, b int) (int, int)` → `fn divmod(...) -> {v0: int, v1: int}`, fields named after named results when there are any. `q, r := divmod(a, b)` binds the record to a temp and reads each field; `a, b = b, a` reads every value into a temp first when a target is also read. `_` binds nothing. |
| `break` and `continue` in one switch arm | the `break` leaves the enclosing loop (reported) |
| integer widths, unsigned types | all `int`. From Go, the type keeps its width and the arithmetic wraps as Go's does: `+ - * <<` on `uint8/16/32` and `* <<` on `int8/16/32` are masked (rune `+ -` are not: code points stay far from the edge), unary `-` and `^` on an unsigned wrap, `uint32(x)` and the other conversions wrap or sign-extend. A `uint64` (or `uint`) is its bit pattern in an `int`: `+ - *` go through wrapping helpers, `/ %` and `< <= > >=` are unsigned, `>>` is logical, and it prints unsigned. Signed `int`/`int64` overflow is a runtime error in Tuck where Go wraps. |
| Go constants | evaluated at translation time when Go could (integer, string and bool operators, conversions, `len` of a constant string), so `runeErrorByte0 = t3 \| (RuneError >> 12)` is a plain `const`. An untyped float constant beside an int (`u >= 1e9`) is an int constant. |
| Go fixed-size arrays | `[N]T` is a Seq of N zero values; a keyed literal (`[16]T{0: a, 4: b}`) is dense and padded to N. |
| `math/bits` | `TrailingZeros`, `LeadingZeros`, `OnesCount`, `Len`, `ReverseBytes`, `RotateLeft` (64-bit forms) through Tuck's `std/bits`. |
| Go rune literals, `rune` | `int` code points (`'a'` → `97`), as in Go |
| Go text of a `float64` | as `Println` and `%v` write it (`goFloatStr`): the shortest round-trip digits, with an exponent when the leading digit's is below -4 or at least 6 (`12`, `0.0001`, `1.5e-05`, `123456`, `1.234567e+06`, `1e+21`), `+Inf`, `-Inf`, `NaN`. `math.Inf(sign)` and `math.NaN()` are computed (`f64Inf`, `f64Nan`). The constant `-0.0` is `0.0`, as Go folds it; a negative zero computed at run time prints `-0`. |
| library calls | console printing, `Math`, string and list basics are mapped to Tuck's std. Any other external call becomes a typed `pending` fn. |
| Go `error` | a `str`, its message; `nil` is `""`, so `err != nil` is `err != ""`, `errors.New(m)` is `m`, `fmt.Errorf` formats one, `err.Error()` is `err`, and a value of a type with an `Error()` method becomes its message where an `error` is wanted. A nil error prints `<nil>`. `errors.Is` compares messages. |
| Go `fmt`, `strings`, `strconv` | `Sprintf`/`Errorf`/`Printf` with a literal format become concatenation (widths and precisions dropped, reported; floats print as Tuck prints them); `strings.Contains`, `Index`, `LastIndex`, `HasPrefix`, `HasSuffix`, `Repeat`, `ToLower`/`ToUpper` (ASCII), `TrimSpace`, `Fields`, `Split`, `ReplaceAll`, `Join`, and `strconv.Atoi`/`Itoa` call helpers with Go's semantics (byte offsets, -1, Atoi's error text). A `strings.Builder` is a `str`: `sb.WriteString(x)` is `sb = sb + x`. |
| Go pointer, slice and map parameters | a fn that writes through one (`p.X = 1`, `*p = v`, `xs[i] = v`, `m[k] = v`, a mutating method, or passing it on to a fn that does) returns it after its own results, and every call whose argument is a variable or field assigns it back: `scale(&p, 2)` → `let ret = {p: p, k: 2} scale` / `p = ret`. Rebinding the parameter itself (`xs = append(xs, v)`) stays local, as in Go. A value receiver (`func (p Point)`) that the method writes is a local copy. |
| Go maps | the generic record `Map[K, V]` (two parallel Seqs) and helpers: `m[k]` reads the zero value when absent, `v, ok := m[k]`, `m[k] = v`, `m[k] += v`, `delete`, `len`, `range` (in insertion order, one of the orders Go allows) and literals. Lookups are linear. A Map is a value, so a callee that writes to a map it was passed changes its own copy (as with objects). `sort.Strings`/`Ints` sort in place by assigning a sorted copy. |
| Go slices, `make`, `string(r)`, `range s` | `xs[lo:hi]` and `s[lo:hi]` are copies (`seqSlice`, `strSlice`): a Tuck Seq is a value, so a write through a slice does not reach the array it came from. `make([]T, n)` is `n` zero values. `string(r)` is the UTF-8 text of `r`. `range` over a string yields byte offsets and code points, as in Go. `s[i]` is the byte at offset `i` (an `int`). |
| Go `[]byte`, `[]rune`, `copy`, `append` | both are `Seq[int]`; the element type remembers which, so `string(bs)` decodes bytes and `string(rs)` encodes code points, and `[]byte(s)` / `[]rune(s)` go the other way. `copy(dst, src)` assigns `dst` its updated copy (a string source is its bytes) and is the count copied. `append(xs, a, b)` pushes each; `append(xs, ys...)` and `append(bs, s...)` concatenate. |
| Go variadic parameters | `...T` is a `Seq[T]`: a call's trailing arguments become one list (`[]` for none), and `f(xs...)` passes `xs`. |
| Go `defer` | at a fn's top level, `defer f(a, b)` evaluates its arguments where it stands, as Go does (each non-literal one is bound to a `let`), and the call runs in a Tuck `defer:`, at scope exit in reverse order, after the return value is taken. `defer func() { ... }()` with no parameters inlines the body. A `defer` inside a loop or a block is not translated (reported): Go runs it at fn return, Tuck's at the block's end. A deferred fn that writes a named result (`recover` idioms) is not seen. |
| Go type switch | a `match` over the interface: `case Circle:` is `\| Circle v -> ...` with `v` the bound name, a case listing several types binds `v` as the interface (`\| Circle _ ->` arms sharing a body), `default` and a case naming an interface are `_`, and a match that does not cover every implementing object ends in `\| _ -> discard`. A `case nil` and a case naming a type that does not implement the interface are dropped (reported). |
| `fmt.Println(f())`, `f` with several results | each result printed, space-separated, as Go spreads them. |
| Go `nil` slices and maps | `xs == nil` is `xs.len == 0` (reported): an empty slice and a nil one are the same here. |
| function types and values | a `fnsig` per shape (`func(int) int` → `fnsig FnIntToInt = {v0: int} -> int`, `[io]` when a fn stored in one does I/O); a fn named as a value is `:name`, a call through one `{v0: x} f`. A lambda that captures nothing is lifted to a fn of its own (`mainFn`). Tuck has no closures, so one that captures locals is converted where it can be: a local closure (`mul := func(x int) int { return x * k }`) that is only ever called and never writes what it captures is lifted with its captures as extra parameters (`{x: x, k: k} scaleMul`), each call passing their values as they stand; `sort.Slice` / `sort.SliceStable` lift the less fn the same way and sort a permutation of indices (stable). Any other capturing lambda is a `pending` stub. |
| `fmt.Print`, `fmt.Sprint` | a space between two operands only when neither is a string, as Go writes them. |
| C# text of a `double`, a `bool` | as .NET writes them: the same shortest round-trip digits Tuck prints, laid out as `7`, `0.0001`, `1E-05`, `1E+17`, `-0`, `NaN`, `Infinity`, and `True`/`False` (`csFloatStr`, `csBoolStr`). |
| C# `string` methods | `Contains`, `StartsWith`, `EndsWith`, `IndexOf`, `LastIndexOf`, `Substring`, `ToUpper`/`ToLower` (ASCII), `Trim` (ASCII space), `Replace`, `Split`, `string.Join`, `string.IsNullOrEmpty`/`IsNullOrWhiteSpace`. Offsets are byte offsets, which agree with C#'s UTF-16 offsets on ASCII text; comparisons are ordinal. |
| C# `StringBuilder` | a `str`, its text so far: `new StringBuilder(s)` is `s`, `Append(x)` is `sb = sb + x`, `AppendLine`, `Clear`, `ToString()` and `Length`. |
| C# `List<T>`, `Dictionary<K, V>` | a `Seq` and a `Map`: `new List<T>()` is `[]` and a collection initializer a list literal. `Add`, `Insert`, `RemoveAt`, `Remove`, `AddRange`, `Clear`, `Sort`, `Reverse` assign the receiver its new value; `Contains`, `IndexOf`, `Count`. On a dictionary: `ContainsKey`, `Add`, `Remove`, `Clear`, `Count`, `Keys`, `Values`, `d[k]`. `Sort` on strings is ordinal where .NET's default compares by culture. |
| C# interface properties | `string Name { get; }` in an interface is a getter fn the implementing objects define (`fn name`), as a computed property in an object is; a setter adds `setName`. An object that implements one with an auto-property (a field) does not satisfy the interface (reported). |
| Rust `println!`, `print!`, `eprintln!`, `format!` | the format string is read at emit time into a concatenation: `{}`, `{0}`, `{name}` (a captured local or a `name = v` argument), `{{`/`}}`, and the spec `[[fill]align][+][#][0][width][.prec][type]`. Numbers align right and text left by default; `^` puts the odd space on the right; `{:05}` pads after the sign; `{:x}`, `{:X}`, `{:b}`, `{:o}`, `{:#x}`, `{:+}`; a precision on a `str` keeps that many chars. `eprint!` writes a newline after its text. |
| Rust text of an `f64` | `{}` never uses an exponent and drops `.0` (`7`, `0.00001`, `1000…0`), `{:?}` switches to `1e16` / `1.25e-5` and keeps `7.0`, both from the shortest round-trip digits; `inf`, `NaN`, `-0`. `{:.N}` rounds the exact binary value half to even, as Rust does (`{:.2}` of 0.125 is `0.12`, of 2.675 `2.67`; `{:.0}` of 2.5 is `2`, and of 1e300 every digit of the double): the value is expanded to its exact decimal digits first (`floatExact`). |
| Rust `{:?}` | a `str` quoted with Rust's escapes, a char literal single-quoted, a list `[1, 2]` / `["x", "y"]`, floats as above. A `str`'s and a char's Debug ignore width, as Rust's do. A `char` that is not a literal is a one-char `str` by then, so it prints double-quoted; a padded list (`{:5?}`, which Rust pads per element) is a `pending` stub. |
| Rust `String`, `Vec`, `HashMap` methods | `String::from`/`new`, `push_str`, `push`, `len`, `is_empty`, `contains`, `starts_with`, `ends_with`, `to_uppercase`/`to_lowercase` (ASCII), `trim`, `replace`, `split`, `split_whitespace`, `chars`, `bytes`, `lines`, `repeat`; `Vec::new`/`with_capacity`, `vec![x; n]`, `push`, `pop`, `insert`, `remove`, `truncate`, `clear`, `sort`, `reverse`, `extend`, `contains`, `join`, `iter().sum()`; `HashMap`/`BTreeMap::new`, `insert`, `remove`, `contains_key`, `get`, `m[k]`, `keys`, `values`, and `*m.entry(k).or_insert(v) += x`. `iter`, `into_iter`, `collect`, `clone`, `cloned` are their collection. `v.pop()`, `v.first()`, `v.last()`, `v.get(i)` and `m.get(k)` give an `Option` (below). Keys iterate in insertion order, where a `HashMap`'s order is unspecified and a `BTreeMap`'s sorted. |
| Rust `enum` with data | a Tuck sum: `type Shape:` / `  \| Circle({v0: f64})` / `  \| Rect({w: f64, h: f64})`. A positional field `.0` is `v0`. A field name that one variant gives a recursive type and another a plain one is renamed with its type (`v0Expr`): see the Tuck defects below. A generic enum (Tuck has no generic sums) is a template: each use with known arguments declares its own sum, its parameters replaced (`Tree<i64>` is `TreeInt`), and a variant built where nothing says which instance it is (`let t = Tree::Leaf;` with no type) is a `pending` stub. A bare variant (`use Shape::*`, then `Circle(r)`) is the expected sum's, else the one sum that has it. An enum without data stays a Tuck `enum`. A file's own type wins over a library name (`enum List` is not a `Seq`). |
| Rust `match`, `if let`, `while let`, `let ... else`, `let Point { x, y } = p` | XLang's `match` (below). A Tuck `match` when every arm names one variant, member or literal and only binds its payload; otherwise each arm is tried in turn under a `matched` flag, with its guard tested inside the pattern's tests. Patterns: `_`, a name, `name @ p`, a variant with positional or named sub-patterns and `..`, an enum member, a constant, a literal, a range `a..=b`, a tuple, a struct, and `p \| q` (whose arm body is written once per alternative, since each binds its own names). A slice pattern is a `pending` stub. |
| Rust `Option<T>` | a Tuck `T?`. `Some(x)` is `x` where a `T?` is wanted, `None` is `none`; a `Some(p)` pattern tests `.ok` on a local and matches `p` against `.value`. `is_some`, `is_none`; `unwrap` and `expect` panic as Rust does (message to stderr, exit 101); `unwrap_or(d)`, `unwrap_or_default()`; `{:?}` writes `Some(...)` / `None`. `x?` returns `none` early from a fn returning an `Option`. Closures (`map`, `and_then`, `unwrap_or_else`) are not translated. Every other source's nullable types are still read as `T`. |
| Rust `Result<T, E>` | Rust's `enum Result<T, E> { Ok(T), Err(E) }` as a generic enum (above): `Result<i64, String>` is `ResultIntStr` with `Ok({v0: int})` and `Err({v0Str: str})`; `Ok(())` has no payload. `Ok(x)` and `Err(e)` take their instance from the type expected there (a return, a typed `let`, an argument). Generic aliases (`type Res<T> = Result<T, MyError>`) are expanded. `x?` matches: Ok's value, or `return` of the Err as the fn's own Result (the same error type only; Rust's `From` conversion is a `pending` stub). `is_ok`, `is_err`, `ok`, `err`, `unwrap`, `expect`, `unwrap_err`, `expect_err` (panicking with Rust's message and the other payload's Debug), `unwrap_or`, `unwrap_or_default`. |
| Rust `#[derive(Debug)]` (`{:?}` of a user type) | a helper fn per type, `debugShape`, writing what Rust's derived Debug writes: `Circle { center: Point { x: 1, y: -2 }, radius: 1.0 }`, `Poly([...])`, `Label("a", 'b')`, `Nil`, nested and recursive types, lists of them, `Some(...)`. A field declared `char` is single-quoted. `{:#?}` (pretty) is not. A unit struct (`struct Unit;`) is an object with no fields, its value `{} Unit`. |
| Rust `&mut T` parameters | as Go's pointer parameters: a fn that writes through one returns it, and each call assigns it back (`take_last(&mut v)`). |
| Rust `panic!`, `assert!`, `assert_eq!` | the message to stderr and exit 101, Rust's panic status; `unreachable!`, `todo!`, `unimplemented!` the same. |
| numeric limits and IEEE values | `f64::NAN`, `f64::INFINITY`, `i32::MAX`, `u8::MAX`, ... (Rust), `double.NaN`, `int.MaxValue`, `double.Epsilon` (C#), `Integer.MAX_VALUE`, `Double.MIN_VALUE` (Java), `math.MaxInt64`, `math.SmallestNonzeroFloat64` (Go): literals, each with its own language's meaning (Rust's `f64::MIN` is the most negative double, Java's `MIN_VALUE` the smallest positive one; Rust's `EPSILON` is the gap above 1, C#'s the smallest subnormal). NaN and infinity have no Tuck literal and are computed (`f64Nan`, `f64Inf`). `u64::MAX` does not fit Tuck's `int` and stays a stub. |
| casts to and from a char | where a char is a one-char `str` (every source but Go), `65 as char` / `(char)65` is the char with that code and `c as u32` the code of `c`. |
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

The cases come in five forms: XLang text (`.xlang`), Go (`.go`), C# (`.cs`,
through the Roslyn parser, built from a copy of its sources so its tracked
`obj/` is untouched), Rust (`.rs`, through the `syn` parser, built into
`$CARGO_TARGET_DIR` when set and the work directory otherwise, never into the
tracked `target/`), and raw `.xljs` for source-specific kinds no parser
produces.
`make_lowering_xljs.py` writes the raw one. `--bless` rewrites the expected
files, and their diff is the review of an emitter change.

The script needs `nim` on PATH. For stages 2-4 it uses the Tuck compiler from
`$TUCK`, else `tuck` on PATH, else `../tuck/tuck`; without one those stages
SKIP. Go cases need `go`, C# cases `dotnet`, Rust cases `cargo`. The expected
output of every Go, C# and Rust case is the source program's own output
(`go run`, `dotnet run`, a `rustc` build), byte for byte; `--bless` writes
what the Tuck build prints, so a blessed `.out` is checked against the source
program's before it is committed. `rsformat.rs` holds the float layouts and
roundings above; the `{:.N}` rounding was also compared with rustc on 310
lines of random doubles (random bit patterns, binary ties, precisions 0 to
20), all identical.

## Tuck compiler defects worked around

Found while testing; each is avoided in what the emitter writes, and each
reproduces with a few lines of hand-written Tuck, kept in
`tests/tuck/defects/` and listed in `GAPS.md` part 2 (`tests/tuck/run.sh
--defects` says which still reproduce). What Tuck handles differently by
design (references, exceptions, closures, ...) is `GAPS.md` part 1, each
with a runnable sample.

- A call inside an operator in a `push` payload (`xs.push {value: {s: a} f + b}`)
  made the Nim lowering fail `assertTreeIds` ("id ... is held by two
  nodes"). Fixed in Tuck since; the emitter still binds a pushed value to a
  `let` unless it is a name or a field read, which is harmless.
- The same failure follows a list literal anywhere in a method call's payload
  (`st.peek {vs: [5]}`), for any method; a free fn's payload is fine. The
  emitter binds a method argument to a `let` unless it is a name or a field
  read.
- A generic record literal with an annotation but no constructor
  (`let m: Map[str, int] = {keys: [], values: []}`) checks but fails the Nim
  build; the emitter always writes the constructor (`... Map`).
- The `.push {key}` field shorthand fails when the element type is a type
  parameter; the emitter always writes `{value: v}`.
- A sum whose field name holds the sum itself in one variant and a plain
  type in another (`| Num({v0: int})` / `| Neg({v0: Expr})`) checks but
  fails the Nim build (a type mismatch in the emitted Nim). The emitter keeps
  one type per field name within a sum, appending the type to the others
  (`v0Expr`).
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
  the `...` of a call `f(xs...)` was lost (it is now a `spread` unary), the
  label of `break L` / `continue L` was dropped, and a type switch lost the
  name it binds (`switch v := x.(type)`) and its init statement.
- C#: fixed alongside this backend: numeric literals arrived as strings,
  compound assignments (`+=`) lost their operator, `new T(...)` and its
  initializers were untyped, `var` locals had no type (the semantic model now
  supplies one), and return, parameter, foreach, cast and other written types
  were raw text (`"List<string>"`) rather than type nodes.
- Rust: rewritten alongside this backend to write the schema (see its
  README). Since then, `self` inside a method folded into its struct arrives
  as `xnkThisExpr`, the receiver, rather than as a name: it read as an
  unknown module (`self.items.len()` became an external call).
- Python: function bodies arrived empty from the original parser; the
  canonical one (`python_to_xlang_canonical.py`) replaced it, and the older
  variants are retired.
- TypeScript, Crystal, Haxe, D: each fed a JSON dialect to a Nim converter
  that no longer compiled; each front end now writes XLang itself
  (`src/parsers/STATUS.md`).
- XLang text format: there is no `+=`, and a prefix operator applies only to
  an atom. (Annotation lists dropping every class member after the first was
  fixed alongside this backend.)
- Not a parser defect, but found the same way: `tpNormalizeOperators` and
  `tpNormalizeSimple` are registered with no node kinds, and the fixed-point
  driver applies a pass only to the kinds it registers. So neither ever runs,
  for either backend. This is why the emitter handles the `??` operator
  itself.
