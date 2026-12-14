# The six remaining front ends: status and plan

Scala, TypeScript, Nim, Crystal, D and Haxe each have a parser here, and
none of them reaches running code today. This file is the plan for bringing
them up, and the record of where each one stands. Update the table as a
stage lands; the commit that finishes a stage changes its cell.

## Where each one stood at the start (2026-12-08)

The starting point, kept as the record of what each needed; the status
table at the end of this file is where each one stands now. Measured by
running each pipeline on its probe (a ~40-line program using
classes, loops, a list, a map and string building):

| Lang | Pipeline | First break | Cause |
|---|---|---|---|
| Scala | `ScalaToXLangParser.scala` (scalameta) → XLang | schema: 16 violations | old enum spellings (`opAdd`, not `add`), old field names (`mbody`, `blockBody`), `xnkExternal_ScalaForComp` |
| TypeScript | `typescript_to_xlang.ts` (tsx) → JSON → `typescript_json_to_xlang.nim` | converter does not compile | `convertTypeParameter` used before it is declared; past that, the two halves disagreed on kinds and fields, and TypeScript 7's npm package has no `createProgram` (pinned to 6.0.2) |
| Nim | `nim_to_xlang.nim` (compiler's own parser) | does not compile | `strVal` returns string where the code expects `BinaryOp`; past that, it was built on `macros.NimNode`, which exists only at compile time, so it could never run on a file |
| Crystal | `crystal_to_xlang.cr` → JSON → `crystal_json_to_xlang.nim` | front end does not compile | Crystal 1.11 cannot infer a block's type; past that, the same two-hop drift as TypeScript (a dialect of XLang, re-mapped by a converter) |
| D | `d_to_xlang.d` (libdparse) → JSON → `d_json_to_xlang.nim` | neither half compiles | libdparse API drift (`Type2`, `baseInterfaceList`, `ExpressionNode`); a type mismatch in the converter |
| Haxe | `HaxeToXLang.hx` (macro API) → JSON → `haxe_json_to_xlang.nim` | neither half compiles | Haxe 4.3 macro API drift (`ExprDef` vs `Expr`, `TypeParameter.constraints`); converter syntax error |

The duplicates (`nim/nimtoXlang.nim`, `haxe/HaxeParser.hx`,
`haxe/haxe_to_xlang.hx`) and the JSON converters of TypeScript, Crystal,
Haxe and D are retired: every front end writes XLang itself.

Toolchains here: Scala 2.11.12, Node 22.23, Nim 2.2.4, Crystal 1.11.2,
LDC 1.36.0, Haxe 4.3.3.

## Method

One pipeline, worked one stage at a time per language. A stage is done
when its exit check passes, and nothing later is attempted before it:
a bad parse makes every later failure noise.

| Stage | Work | Exit check |
|---|---|---|
| **A. Build** | Both halves compile against the toolchains above. Pick the canonical file where there are several; retire the rest. | the front end turns the probe into JSON without error |
| **B. Schema** | The XLang output conforms to `src/core/xlangtypes.nim`. Fix the parser to the schema, never the schema to the parser. A construct the schema cannot say (Scala's for-comprehension) is lowered by the parser into core kinds; a new kind is added only for a construct with real meaning of its own, as sum types were. | `reporters/validate_xljs` reports 0 violations on the probe |
| **C. Probe runs** | The probe goes through the Tuck backend, `tuck ch`, `tuck b`, and runs. The expected output is what the language's own compiler or interpreter prints (`run.sh --reference`), never written by hand. A std call the backend does not map yet is a pending stub here, recorded below for stage D, not mapped now. | the probe is a case in `tests/tuck/run.sh`; it checks and builds, and its output matches once stage D has mapped its std calls |
| **D. Library mapping** | Done for all six together, after every front end passes C: what their std calls share is written once (in `xlcore`, or a module the six import) and each `<lang>compat.tuck` holds only its own spelling and semantics, found by `kindNames`/`freeHome` as the other languages' are. Scala borrows `javacompat` as Kotlin does. | no "external call left pending" note for a std call any probe makes |
| **E. A library** | A small, permissively licensed library from the language's awesome list (a few hundred lines, its own tests, no I/O). Its code and tests are transpiled until the tests pass. Semantics Tuck cannot express are listed at the top of the generated file, not papered over. | the library's tests pass as a harness case, its output matching the original's run |

Practices carried over from the seven languages already done:

- Fix by class, not by instance: a schema violation is fixed where the
  parser builds that node kind, for every use of it.
- Every fix is proved by a case: the probe, then the library, then a
  targeted case for anything subtle. A golden is blessed only after its
  diff is read.
- The harness runs the real parser. A language whose toolchain is absent
  SKIPs, it does not fail.
- Commit and push at the end of every stage of every language, with the
  suite green.

## Order

The front ends first (stages A to C), all six; then the library mapping
(D) for all six at once, so what they share is written once; then a real
library each (E). Within the front ends, closest to working first, so the
shared infrastructure is proved on an easy case before the hard ones:

0. **Shared infrastructure** (once): `tests/tuck/run.sh` learns `.scala`,
   `.ts`, `.nim`, `.cr`, `.d`, `.hx`, running the same commands the
   reporters' corpus is built with (one script, not two copies). The
   reporters' corpus is regenerated from the current parsers (its Python
   and PHP probes were stale).
1. **Scala**: builds and emits.
2. **TypeScript**: front end works, one compile error in the converter.
3. **Nim**: one parser, toolchain already used to build the transpiler.
4. **Crystal**
5. **Haxe**
6. **D**: the largest API drift (libdparse).
7. **Library mapping for all six** (stage D), shared code first.
8. **A library each** (stage E).

Then: re-run the reporters over the whole corpus, and write the final
report of what Tuck is missing.

## Stage 0: done (2026-12-08)

- `tests/tuck/run.sh` parses `.scala`, `.ts`, `.nim`, `.cr`, `.d`, `.hx`
  (each SKIPs when its toolchain is absent). Scala's jars come from
  `scala/fetch-libs.sh` (Maven Central, no sbt); TypeScript's packages from
  `typescript/package.json` and its lockfile (typescript 7.0.2, tsx 4.23.15).
- `run.sh --reference NAME` writes `expected/NAME.out` by running the case
  with its own toolchain (all thirteen source languages, C# through a
  throwaway console project); `--verify-reference` compares. Every existing
  expected output was verified this way. `--bless` no longer writes an
  `.out` that exists.
- The reporters' corpus is the harness's (`KEEP=DIR tests/tuck/run.sh`), no
  hand-assembled probes. Baseline on it: validate, transform, transpile and
  compile all 100% (42 files). Two kinds the Tuck emitter translates itself
  (`Comprehension`, `ThrowExpr`) were missing from `tuckEmitterKinds`.

## Std calls the probes need (input to stage D)

Filled in at stage C, per language: the std calls left pending.

- **Scala**: Option's methods on a Tuck `T?` (`isEmpty`, `isDefined`,
  `nonEmpty`, `getOrElse`, and `get`, which fails as Scala's does) are now
  mapped; `map` and the other ones taking a lambda wait on closures. Collection construction (`List(..)`,
  `ArrayBuffer(..)`, `Map(k -> v)`, `.empty`) and `buf += x` are already the
  emitter's, as Kotlin's `listOf` is. Not a library gap but Tuck's: a
  mutable static (`object O { var n = 0 }`) has no translation, Tuck's only
  module state being an actor's.

- **TypeScript**: none yet in the probes beyond what the backend already
  maps (`console.log`, `push`, `length`). Language-level parts written at
  stage C: JavaScript's number text (`tscompat.jsNumStr`, `floatLayout`
  style 5), `??` on a `T | null`, `2 ** 10` as an int. Tuck's gaps met: a
  mutable static, and a closure that captures a local (Tuck has none).

- **Nim**: none yet in the probes beyond what the backend already maps
  (`echo`, `add`, `len`). Language-level parts written at stage C: method
  call syntax (`x.f(a)` is `f(x, a)`, `r.area` is `area(r)`) and its
  write-back through `var` parameters, `ref object` types passed by
  reference, true division for `/`, an enum member named bare, an enum's
  text its member's name, `let (a, b) = t` declaring.

- **Crystal**: `to_s` is the emitter's (as Nim's `$` and Java's
  `toString` are), and `xs << v` appends; everything else in the probes is
  mapped. Language-level parts written at stage C: uniform access (as
  Scala's), floored `//` and `%` (shared with Python, whose `//` and `%`
  were truncating before), true `/`, `super(...)` in `initialize` as the
  base call and `super` in a method as the parent's method. Tuck's gap
  met: exceptions (`raise` cannot reach a `rescue`).

- **Haxe**: `Sys.println`, `trace` and `Std.int` are the front end's;
  nothing else in the probes is pending. A Float's text is JavaScript's
  (`haxecompat.hxFloatStr`), as Haxe's interpreter and JS target print it.
  Language-level parts written at stage C: an enum switch rebuilt from the
  typer's `index` tests and `TEnumParameter` reads, `return switch`/`return
  if` distributed over the arms, true `/`, `Std.int` (and the JS target's
  inlined `(cast x) | 0`) as truncation, an abstract typed as the type it
  wraps, `static inline var` as a constant, a structure literal named after
  the typedef it matches, the typer's temporaries (all named `` ` ``) told
  apart, `Std.string(x)` as `"" + x`. JavaScript's typed arrays
  (`Uint8Array`, `Int16Array`, `Float64Array`, ..., for TypeScript too) are
  Seqs whose elements keep their width: `new Uint8Array(n)` is n zeros and a
  store wraps (a `Float32Array` store is not rounded to 32 bits).
  Haxe's std is read through `src/parsers/haxe/neutral_std` first, so that a
  program typed for js converts as one typed for no target. `Bytes`, the
  maps, `Std`, `StringTools` and `FPHelper` are externs whose Tuck is
  haxecompat's (`Bytes_*`, `HxMap_*`, `StringTools_*`, `FPHelper_*`; a
  String method is `String_*`). `haxe.io`'s readers and writers are Haxe
  source over `Bytes`' API, converted with the program (HxBytes, HxMaps,
  HxStr and the hxproject case run as Haxe does). `for (k => v in m)` is a
  foreach of the pair. The inliner's `_this` stands for the place it was
  read from. A Haxe class is passed by reference (a method that changes a
  parameter's object hands it back).

- **Every language**: a float `%` is `xlcore.floatRem`, std.math's
  `fmod` (Tuck's project stdlib, `--stdlib:stdlib-project`), exact as C's
  (Java's, C#'s, JavaScript's, Haxe's, D's and Go's `math.Mod`);
  Python's and Crystal's float `%` and `//` are floored (`floatFloorMod`,
  `floatFloorDiv`, as CPython computes them). Tuck's own `%` takes
  integers only. libm's `trunc`, `exp`, `tan`, the inverse and hyperbolic
  trig fns, `atan2`, `hypot` and `cbrt` (and `round` where a half rounds
  away from zero: Go, Rust, D, Nim) are std.math's too.

- **D**: `writeln`/`write` (one printed concatenation) and std.conv's
  `to!T` (a cast) are the front end's; nothing else in the probes is
  pending. Language-level parts written at stage C: a double's text,
  `%g` (`dcompat.dFloatStr`, checked against ldc2 on 28 values, ties
  included); UFCS (`x.f(a)`, `6.twice`) as Nim's; `ref` parameters written
  back, assignment to the name included (Nim's `var` likewise now); `~` and
  `~=` on arrays (append an element, or concatenate); `foreach` over a
  range, with an index, and `foreach_reverse`; `case a: .. case b:` ranges
  (libdparse nests the next case inside a range's statements); `case
  Color.red` as the enum member's pattern; a struct literal without a
  constructor by field; `super(...)` as the base constructor; `$` inside an
  index; `assert` as a thrown AssertError.

## Haxe on a real library: Heaps (2026-12-08)

[Heaps](https://github.com/HeapsIO/heaps) (542 modules under `h2d`, `h3d`,
`hxd`, `hxsl`, typed for the JS target with `format`, `hxbit` and `castle`)
in one typing pass: 542/542 modules converted, 0 schema violations, 0
unknown nodes; all 542 transpile, each under 1.2 s. Each module checked on
its own with `tuck ch`: 178/542 pass. Compiled one module at a time, a type
from another module is an `int` stub, so most failures are that and not the
module's code. What is Tuck's, not the method's:

- Haxe's `Dynamic` has no Tuck type: every hxsl shader's generated
  `getParamValue(index):Dynamic` fails (64 modules).
- A class that holds itself (a scene-graph node's `parent`): Tuck has no
  references, so a recursive object type is refused.
- Mutable statics, as for the other languages.

Bugs Heaps found and fixed at the class: the converter's statement/expression
cycle (stack overflow), an enum switch with one case left as raw index tests,
an exponential default value for a type that contains itself, a
comment-only fn body, a promoted static taking a field's name, the typer's
temporaries all sharing one name.

## Stress tests: a useful library per language, each a different domain

Stage E proves a small library. These test at scale, on libraries people
use, chosen so the thirteen languages between them exercise different
parts of the translation rather than one kind of program: a web server,
audio, a game engine, physics, image processing, I/O buffers, simulation,
spreadsheets, actors, reactive streams, graphics, binary serialization,
numerics. Each is run as Heaps was:
1. The front end converts it in directory mode (`src/parsers/README.md`).
2. The XLang is validated.
3. The XLang is transpiled as one project (`--project`), so modules import
   each other.
4. Each module goes through `tuck ch`.

Failures are classified, the front end's and the emitter's bugs are fixed
by class with a harness case each, and what Tuck cannot say is recorded in
GAPS.md; a Tuck defect gets a reproduction in `tests/tuck/defects/` and an
issue.

| Lang | Library | Domain | What it stresses | License | Result |
|---|---|---|---|---|---|
| Go | gin | web server | `net/http`, handler and middleware closures, interfaces, goroutines | MIT | 99/99 files; 3 project modules (one import cycle), 0 check: `Engine` and its router groups point at each other (GAPS.md 1, 2) |
| C# | NAudio | audio | WAV/MP3 formats, DSP over sample buffers, streams, structs | MIT | NAudio.Core, 237/237 files; 133 modules, 67 check; next: a value typed int where a list is indexed (18), an enum field assigned an int (12) |
| Haxe | Heaps | game engine | abstracts, shaders, a scene graph, `Dynamic` | MIT | 639 modules (Heaps and the std it reaches) converted; 342 project modules, 102 check; 238 stop at an object holding its own type (GAPS.md 2), 228 of them through hxsl's `AllocatedVar.parent`; 2 others (a field named like a fn, a Tuck-made variant id collision) |
| Rust | rapier | physics | vector maths, arenas of handles, traits, `f32` | Apache-2.0 | 239/239 files; 129 modules, 45 check; 51 stop at one iterator chain (`extend` of a range) |
| Java | ZXing (core) | barcodes, imaging | bit matrices, binarization, Reed-Solomon | Apache-2.0 | 239/239 files; 133 modules, 57 check; 38 stop at `ReaderException` overriding `Throwable.fillInStackTrace` (GAPS.md 4) |
| Kotlin | Okio | I/O | segmented byte buffers, `ByteString`, extension functions | Apache-2.0 | commonMain + jvmMain, 67/67 files; 33 modules, 16 check; 10 meet tuck#247 (an interface across modules) |
| Python | SimPy | simulation | generators as processes, an event queue | MIT | 4.1.2 from PyPI, 11/11 files; 10 modules, 1 checks; 9 stop at `Interrupt` reading `BaseException.args` (GAPS.md 4) |
| PHP | PhpSpreadsheet | spreadsheets | a formula engine, cell graphs, XLSX (zip, XML) | MIT | 552/552 files; 381 modules, 38 check; 222 stop where a PHP `array` used as a map is typed as a list (next: decide list or map by its uses) |
| Scala | Apache Pekko (actor) | concurrency | actors, mailboxes, supervision | Apache-2.0 | 197/197 files; 88 modules, 33 check; 18 meet tuck#247 |
| TypeScript | RxJS | reactive streams | observables, operators, schedulers, closures | Apache-2.0 | 7.8.1 (`src/internal`; main patches `Observable.prototype` at run time), 245/245 files; 194 modules, 23 check; 124 stop at `isInteropObservable`, an object indexed by a JavaScript symbol (GAPS.md 7) |
| Nim | pixie | 2D graphics | `uint8` buffers, fixed-width integers, object variants | MIT | 27/27 files; 18 modules, 2 check; 15 stop at `fillPath(path: SomePath)`, a type class (`Path \| string`) read as int (next: a type class as a type parameter) |
| Crystal | msgpack-crystal | binary serialization | byte-level encoding, IO, unions, macros | MIT | 17/17 files; 8 modules, 3 check; 4 stop at `MessagePack::Any` holding itself (GAPS.md 2) |
| D | mir-algorithm | numerics | ndslices, templates, ranges | Apache-2.0 | 83/83 files; 58 modules, 19 check; 20 stop at an ndslice iterated with no known element type |

## The reporters over everything (2026-12-09)

`reporters/report.sh --target-lang:tuck` over two corpora:

| Corpus | validate | transform | transpile | `tuck ch` (and run) |
|---|---|---|---|---|
| the harness cases, all thirteen languages (68 files, `KEEP=DIR tests/tuck/run.sh`) | 68/68 | 67/68 (Go's channel type, `gap_concurrency`) | 68/68 | 62 of 78 checks; the 16 failures are exactly the known gaps (GAPS.md and the three `.gap` cases) |
| Heaps (542 modules) and libdparse (11 files) | 553/553 | 553/553 | 553/553 | 186 of 555, each module alone |

The translation-gap tally over the second corpus is led by what one
module cannot see of another: an external call (477 files), a write to a
name defined elsewhere (377), an unresolved name (326), and members read
off a type stubbed as `int` (`x`, `y`, `length`, ...). Translating a
directory as modules that import each other comes before the stress tests
for that reason. Then the Tuck gaps: `null` (302 `untranslated null`, 441
null comparisons folded), exceptions (207 throws), constructor chaining to
a class in another module (253).

## How a known gap is kept honest

`expected/NAME.gap` holds what a translation prints while a gap is open;
`tests/tuck/run.sh` reports GAP while the output is exactly that, and fails
on any other output, the reference included, so a gap file is deleted the
moment its gap closes. `expected/NAME.out` is always the source language's
own output.

## Status

| Lang | A Build | B Schema | C Probe | D Library mapping | E Library |
|---|---|---|---|---|---|
| Scala | done | done: 0 violations, 0 dropped fields, 0 unknown nodes (probe, constructs case, TestComprehensive, TestSimple) | done: `scprobe` matches Scala's output; `scconstructs` checks, builds, and differs by two known gaps (`.gap`) | | |
| TypeScript | done: the front end writes XLang itself (the JSON converter is retired) | done: 0 violations, 0 dropped fields, 0 unknown nodes (probe, constructs case); on the front end's own source, unknown nodes only for regex literals and call spreads | done: `tsprobe` matches tsx's output; `tsconstructs` differs only by the mutable static (`.gap`) | | |
| Nim | done: the compiler's runtime parser (the old file used `macros`, which only exists at compile time) | done: 0 violations, 0 dropped fields, 0 unknown nodes (probe, constructs case, `tuck_names.nim`); on its own source, only proc types as values | done: `nimprobe` and `nimconstructs` match Nim's output | | |
| Crystal | done: the front end writes XLang itself (the JSON converter is retired) | done: 0 violations, 0 dropped fields, 0 unknown nodes (probe, constructs case); on its own source and std's `levenshtein.cr`, `base64.cr`, unknown nodes only for `yield` and raw pointers | done: `crprobe` matches Crystal's output; `crconstructs` differs only where a `raise` meets a `rescue` (`.gap`) | | |
| Haxe | done: a typing macro (`Context.onAfterTyping`) converts the typed AST and writes XLang itself (the JSON converter is retired); `runAll` converts a whole library in one typing pass | done: 0 violations, 0 unknown nodes (probe, constructs case); Heaps, 542 modules: all converted, 0 violations, 0 unknown nodes | done: `HxProbe` and `HxConstructs` match Haxe's output (`haxe --interp`) | | |
| D | done: rewritten on libdparse 0.25.1 (`d/fetch-libdparse.sh`, pinned) to write XLang itself; the JSON converter is retired | done: 0 violations, 0 unknown nodes (probe, constructs case); on libdparse's own source, 11/11 files valid, unknown nodes for compile-time code (`mixin`, `static if`), `with` and `goto` | done: `dprobe` and `dconstructs` match ldc2's output | | |
