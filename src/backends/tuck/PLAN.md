# Plan: Tuck libraries from Go, Rust and C#

**Goal.** Seed the Tuck ecosystem with libraries that are *correct*: proven
against the source library's own tests. They should also be *useful*:
finished in Tuck's sense, idiomatic to call, and fitting `stdlib-project`'s
groups. They come from mature Go, Rust and C# code through XLang.

**The core problem.** The backend that exists today (README.md) translates the
*syntax* XLang shares with Tuck. It approximates everything else and reports
it. A library cannot ship with approximations. The work is mostly semantic
lowering: making each source language's meaning into Tuck's meaning, or
refusing the code when that cannot be done exactly. This plan says which
passes, in what order, proved how.

Everything below marked *measured* was run on 2026-12-06 against the tuck and
transpiler checkouts. The rest is design.

---

## 1. Where we stand

### The parsers

| Source | Parser | State (measured) | Types? |
|---|---|---|---|
| Go | `go/ast`, Go | Loads and runs end to end (tests/tuck, 16 cases). Tuple assignment, `x, err := f()`, `range` values, typed composite literals, named results, `iota`, `fallthrough`, `f(xs...)`, the labels of `break`/`continue` and the bound name of a type switch were fixed. | **No**: `go/ast` only; `go/types` is not used |
| Rust | `syn`, Rust | Rewritten to the schema; `xljs_check` passes on its whole test file. Impls fold into their struct, tail values become returns, `match` becomes `switch`, macros arrive as calls with parsed arguments. Not translated: `?`, `if let`, data-carrying enums, match guards (each an `xnkUnknown`). Three cases run end to end, output equal to rustc's. | **No**: syntax only; Rust has no cheap type oracle |
| C# | Roslyn, .NET 8 | Builds and runs here; written types are now type nodes, `var` gets its type from the semantic model. Three cases run end to end, output equal to `dotnet run`'s. | **Yes**: Roslyn's semantic model |

The loader fills a *missing* field with its zero value, so a *misspelled* one
would have read as empty; the strict schema check (`xlang_schema.nim`,
`xljs_check`) now runs first and refuses such a file.

### Tuck facts that decide the lowering

| Tuck | Consequence for translated code |
|---|---|
| Records and objects are **values**: a callee cannot write through a parameter (TK-TY15). Sharing, identity and cycles need a **slab** (`slab Nodes = Node`, `NodesRef`). | Every source reference has to be classified: value-safe, in-out, or shared (P2). |
| **`?T`** for absent, **`!T`** for fallible with error enums. Propagation is `err r.err`; there are no exceptions. **A fallible fn must be `[io]`.** | Go's `(T, error)`, Rust's `Result` and C# exceptions all become `!T`. As things stand, every fallible pure function (a decoder, a parser) must be marked `[io]` (decision D1). |
| **No closures**: `:fn` references and `fnsig` slots hold top-level fns only. A generic `fnsig` does not parse yet. | Lambdas must be inlined, lifted or defunctionalized (P6). |
| **No overloading** (ruling 2026-08-24). | Overloads get distinct names (already done by arity; needs type-based naming). |
| **No bitwise operators**: `std/bits` externs over `u64`, plus `andInt`/`orInt`/`xorInt`. | Every `&`, `|`, `^`, `<<` becomes a call. |
| Narrow ints trap on overflow by default. `[wrapping]` makes a *distinct* type. *Measured:* `int` overflow also traps on Nim (`OverflowDefect`), though LANGUAGE-OVERVIEW says `int` is unchecked. `u32` `3 - 5` traps; the ruling's `?T` result is not implemented. `shiftLeft` by 64 gives 0. `%` and `/i` truncate toward zero. | Go's silent wrap needs explicit lowering (P3). Rust's default (debug panics) already matches. |
| `str` is bytes (`byteAt`, `byteCount`, `fromBytes`). There is no char type: `charAt` returns `str`. | Go strings and Rust `&str` map directly. C# UTF-16 indexing does not (P4). |
| Sum types with payloads, recursive ones held by handle; exhaustive `match`. | Rust enums and closed Go interfaces map exactly (P7). |
| `object` + `mixin` + `+` composition (set union). | C# inheritance maps to composition, not copying (P7). |
| `..` calls "a mutator whose first param is the receiver; the result is reassigned". `with` copies and modifies. | The target form for in-out parameters (P2). |
| A *finished* library declares `errors [policy: strict]`, holds no `pending` stub (TK-PO02), and imports only finished ones. | This is the shipping bar. Today's `pending` holes are for drafts only. |
| `--release` rejects fns over the complexity and length budget (TK-CX01/02). | Translated fns are long (decision D2). |
| `stdlib-project/DIRECTION.md`: groups are the contract; satisfiers are shim, ffi or **pure Tuck**, and compete per group. | A translated library is a pure-Tuck satisfier of a group, or a new module. It does not compete with the vetted shims (crypto). |

---

## 2. Architecture: three layers between parser and printer

```
parser ─▶ [A] conformance + types ─▶ [B] source idioms ─▶ [C] Tuck semantics ─▶ emitter
          schema check, typed exprs   from_go / from_rust    to_tuck passes        legality + printing
                                      / from_csharp          (one per axis below)  (what exists now)
```

- **[A]** makes every parser emit valid, *typed* XLang. Every expression gets
  a resolved type and every call a resolved callee. Without types, P2, P3 and
  P5 are guesswork.
- **[B]** rewrites each language's idioms into one XLang form per *meaning*.
  Go's `(T, error)`, Rust's `Result` + `?` and C#'s `throw`/`catch` all become
  one "fallible function" form, so layer C handles each meaning once.
- **[C]** maps each meaning to Tuck, one pass per semantic axis (§3). A pass
  that cannot be exact *refuses*: it marks the declaration untranslatable,
  with a reason, and the library either drops that API or does not ship.
- The **emitter** keeps doing what it does now: payload calls, hoisting,
  effects, names. It stops being where semantics are decided.

XLang additions this needs (small, and all optional fields, so existing
parsers and the Nim backend are unaffected):

- `exprType` on expressions, `calleeRef` on calls
- an error set on function declarations
- payload fields on enum members (`enumMemberFields` exists; it needs to be
  first-class)
- a `refusal` note any pass can attach

---

## 3. The lowering passes (layer B → C), by semantic axis

Each axis lists the source forms, the Tuck form, and when the pass refuses.

### P1. Errors and failure

| Source | Tuck |
|---|---|
| Go `func f() (T, error)` + `if err != nil { return zero, err }` | `fn f() -> !T [io, error: PkgError]`; the check becomes `if not r.ok: err r.err` |
| Go sentinel errors (`var ErrX = errors.New(..)`), error types, `fmt.Errorf("..%w", e)` | one error enum per package, a variant per sentinel/type; wrapping keeps the variant, the message moves to a `describe` fn |
| Rust `Result<T, E>`, `E` an enum | `!T [error: E]`. `?` → hoisted guard + `err r.err`. `map_err`/`ok_or`/`and_then` → guards. |
| Rust `Option<T>`, `?` on Option | `?T`, `return none` |
| C# `throw` | exception-flow analysis (Roslyn: thrown types per method, transitively). A recoverable type (`FormatException`, `IOException`, custom) → error variant, and its methods become `!T`. `try`/`catch` → a guard on the result. |
| C# `ArgumentException`/`ArgumentOutOfRangeException` (precondition), Go `panic`, Rust `panic!`/`unwrap`/`expect`/`assert!`, index out of range | abort, like `seq::at`'s bounds rule: a precondition, not a result |
| refused | `recover()`; catch-all used for control flow; `finally` that resumes after an error |

### P2. References, aliasing and mutation (the largest)

An **alias and mutation analysis** over typed XLang classifies every
reference-typed value flow. Each case gets exactly one form:

1. **Value-safe.** Nothing shared is mutated after the copy point (immutable
   classes, Rust owned values, Go structs passed by value): a plain record or
   object. Exact.
2. **In-out.** A callee mutates its argument (Go `*T` params, Rust `&mut T`,
   C# methods mutating a passed object), and the caller holds no other alias
   whose reads observe it. The callee returns the updated value, and the call
   site becomes `x ..f {args}`; methods become `var` receivers. Exact under
   the no-other-alias condition the analysis proves.
3. **Shared.** Linked structures, parent pointers, graphs, objects reachable
   from two live places that are mutated (Go `container/list`, C# object
   graphs, Rust `Rc<RefCell<T>>`). The type gets a `slab`, references become
   `XRef`, and `r.field` reads and writes the cell. Exact. The API grows a
   slab, which the module owns.
4. **Refused.** Identity comparison of values that cannot be slabbed, and
   aliasing the analysis cannot bound. This is reported per declaration.

Rust is the best fit: ownership already *is* value semantics. `Box<T>` maps
to a recursive sum (Tuck handles recursion), and arena-index idioms
(`Vec<T>` + `usize`) carry over unchanged. Go is next. C# needs the analysis
most.

### P3. Integers and bit operations

- **Exact widths.** `u8..u64`, `i8..i64` are emitted as written (today
  everything is `int`). Go `int` is `int`; Go `uint`/`uintptr` are `u64`.
  C# `char` is `u16` when used as a number.
- **Wrapping source semantics** (Go: all fixed-width arithmetic wraps
  silently; C# in `unchecked` contexts, its default; Rust `wrapping_*`):
  - widths under 64: compute in `u64`/`int` and mask on store. This is the
    precedent `stdlib-project`'s pure SHA-256 already follows (`mask32`).
  - 64-bit: a `[wrapping]` local type, or a `std/bits` wrapping op family
    (decision D3).
  - Trapping source semantics (Rust default, C# `checked`) map to Tuck's
    default directly.
- **Unsigned subtraction** traps today *(measured)*. Go code that relies on
  underflow wrap goes through the mask rule. Where the source cannot
  underflow, emit it plain, and the trap is the proof.
- **Shifts.** Go: an amount ≥ width gives 0, which matches `shiftLeft`
  *(measured)*. C#: the amount is masked (`n & 31`/`& 63`) first. Rust:
  ≥ width panics, so emit a guard.
- **Bitwise operators.** Lowered to `std/bits` calls, with conversions to
  and from `u64`. Signed right shift needs its own helper. Division and `%`
  truncate in all three sources and in Tuck *(measured)*: no change.

### P4. Strings, bytes, characters

- Go `string`/`[]byte`, Rust `&str`/`String`/`&[u8]`: `str`/`Seq[u8]`. Byte
  indexing becomes `byteAt`. `for i, r := range s` (Go runes) and Rust
  `.chars()` become a UTF-8 decode loop over `std/str` helpers; a std `runes`
  helper would remove the noise.
- C# `string` is UTF-16: `s[i]` and `s.Length` count code units. ASCII-only
  code (proved by the analysis or declared) maps to bytes. Otherwise the
  pass refuses, or emits through a UTF-16 view (`Seq[u16]`).
- Formatting (`fmt.Sprintf`, `format!`, interpolation): per-verb lowering to
  `toStr` and padding helpers. Float text follows Tuck's repr rule, not the
  source's, so each source's layout is reproduced by a helper over the
  shortest digits (done: Go `%v`, Rust `{}`/`{:?}`, C# `ToString()`).

### P5. Collections

- Go slices, Rust `Vec`/slices, C# `List<T>`/arrays: `Seq[T]` (fixed `[N]T`:
  `Array[N, T]`). `append` → `push` (it returns the new seq, which matches
  `append`'s contract).
- **Slice aliasing** (Go `s[a:b]` writes visible through the parent, `copy`
  into a subslice, in-place sort of a range) is P2 applied to slices. A
  read-only subslice becomes a copy, or an `(items, lo, hi)` view where hot.
  A written subslice becomes an in-out `(items, lo, hi)` triple. Anything
  else is refused.
- Maps (`map[K]V`, `HashMap`, `Dictionary`) become `Table[K, V]`
  (`stdlib-project/modules/alloc/map`). `BTreeMap`/`SortedDictionary` need an
  ordered map module. Iteration order: the library must not depend on it.
  Translated tests that do get sorted keys.

### P6. Closures, iterators, higher-order code

In order of preference:
1. **Fuse.** Iterator chains (Rust `iter().map().filter().sum()`, C# LINQ,
   Go `slices.IndexFunc`) become one loop. The Nim pipeline's
   `linq_to_sequtils` is the wrong target, so a loop-producing pass is needed.
2. **Inline** a lambda passed to a known higher-order fn: a `sort.Slice`
   comparator becomes a comparator fn over the captured state.
3. **Lift** a non-capturing lambda to a top-level fn plus a `:ref`.
4. **Defunctionalize** capturing lambdas stored in fields or passed through
   unknown code: a sum type of closure cases carrying their captured values,
   plus an `apply` fn. Exact and whole-program; ugly but correct
   (decision D4).

Refused: closures mutating captured state shared with their creator (P2
case 3 again), and goroutines/async (out of scope for libraries).

### P7. Types and polymorphism

- Rust `enum` with payloads → a Tuck sum; `match` with bindings → `match` +
  payload field reads. Guards → nested `if`. Or-patterns, ranges and nested
  patterns → arm splitting and `if` chains.
- A Go interface whose implementers are all in the package and which is not
  exported for implementation → a sum (exact, faster). Otherwise →
  `interface`. A type switch → `match` or a tag test (done: an interface
  `match`, an arm per case type).
- Rust traits → `interface` (dynamic) or a generic bound (static `T: Trait`).
  `dyn Trait` → an interface value: Tuck interface values *own* their data,
  which is right for `Box<dyn Trait>`. Associated types are refused until
  needed.
- C# classes: fields → `type` or `object`; base classes → `+ Base` record
  composition, and base methods → a `mixin`. This replaces today's method
  copying. Virtual dispatch → an interface over the hierarchy. Structs and
  records → `type`.
- Generics (all three) → Tuck generics with group or interface bounds; they
  are monomorphized per instantiation, which matches Rust and Go. C#
  covariance and runtime type tests on `T` are refused.

### P8. Globals and initialisation

- Immutable tables computed at init (CRC tables, Go `init()`, Rust
  `const`/`static`/`lazy_static`, C# `static readonly`): a `const` when
  literal-foldable (fold in the pass). Otherwise a `fn memo` or a top-level
  fn computing it (the `crcTable` precedent).
- Mutable package state: threaded through as an explicit state record (an
  in-out parameter), or refused. A library that needs it is a poor candidate.

### P9. Effects, policy, surface

- `[io]` inference exists. Add the error set (`[io, error: E]`). Pure fns keep
  `[pure]` where the analysis proves it.
- Every emitted module gets `errors [policy: strict]` and a `public:` block:
  Go capitalised names, Rust `pub`, C# `public`. Internal helpers stay
  private.
- Module per source package or crate module. Imports follow the dependency
  graph. Dependencies on other translated libraries become imports. The rest
  is std shims or refusal.
- Doc comments carry over (Go doc, Rust `///`, C# XML docs → plain text).
  Each file keeps the source's license header and an "translated from X at
  version V" line.

### P10. API shape

- Payload names come from the source parameter names. Overloads are named by
  type (`parseInt`, `parseFloat`), not arity, using a rename table per
  library.
- The verbs `stdlib-project/PROTOCOLS.md` fixes (`count`, not `len`/`Count`)
  are applied through the same rename table.
- Fns over the length budget: decision D2, then possibly an automatic
  extract-function pass at loop and branch boundaries.

---

## 4. How correctness is proved

A translated library ships only when all of these hold:

1. **Its own tests pass in Tuck.** The source test suite is translated by the
   same pipeline:
   - Go `func TestX(t *testing.T)`, including table-driven tests: slices of
     struct literals, which needs the composite-literal parser fix.
   - Rust `#[test]` with `assert_eq!`/`assert!`.
   - C# xUnit `[Fact]`/`[Theory]`/`Assert.*`, and NUnit equivalents.
   - The output is a Tuck test program over `stdlib-project`'s `testing`
     module, run on **all three backends** (Nim, Odin, D).
2. **Differential testing.** A harness generates inputs per public fn
   (seeded, plus the source's own test inputs), runs the native source and
   the Tuck build, and compares serialized outputs, error variants included.
3. **Finished** in Tuck's terms: `errors [policy: strict]`, zero `pending`
   stubs, zero approximation notes, zero refusals in the shipped API.
4. **Reviewed**: the generated module is read once by a person for API
   shape. Its regeneration is pinned with goldens, as `tests/tuck` does now.

The translation is reproducible: a library is a manifest (source repo,
version, packages, rename table, refused APIs) plus the pipeline. An upstream
release is retranslated, not patched.

---

## 5. Choosing libraries

Each candidate is scored on:
- algorithmic and deterministic, with no I/O at its core
- little shared mutable state
- no reflection, `unsafe`, SIMD-only paths or concurrency in the core
- a strong test suite
- a permissive license (BSD, MIT, Apache-2.0); translations are derived
  works, and the notice travels with them
- fills a gap in `stdlib-project` or gives a group a pure-Tuck satisfier to
  compare

First candidates, by the axes they exercise (to be vetted against the score):

| Wave | Library (source) | Exercises |
|---|---|---|
| 1 | Go `hash/adler32`, `hash/fnv`, `hash/crc32` (generic path) | P3 wrap and bits, P8 tables |
| 1 | Go `encoding/hex`, `encoding/base64`, `encoding/base32` | P1 errors, P4/P5 bytes |
| 1 | Go `unicode/utf8` | P4, P3 |
| 2 | Go `strconv` (ints, quoting), `path`, `net/url` (parsing), `encoding/csv` | P1, P4 formatting, P5 |
| 2 | Go `sort`/`slices`, `container/heap` | P6 comparators, P7 generics and interfaces |
| 2 | Go `container/list` | P2 case 3 (slab) |
| 3 | Rust `semver`, `strsim`, `adler`, `hex` crates | P7 sums/match, P1 `Result`/`?`, P6 iterators |
| 3 | Rust: an arena-based tree or graph crate | P2 indices, P7 |
| 4 | C# numerics or text subsets (for example parts of a math library), a semver library | P1 exceptions, P2 class analysis, P6 LINQ |
| later | Go `compress/flate`, `regexp/syntax`; Rust parsers | everything, at scale |

`std/crypto` stays a shim over libcrypto; its own header explains why
(constant time, vetting). Translated hashes are for checks and differential
tests, never for security.

---

## 6. Phases, in order, with exit criteria

**Order: Go → Rust → C#.** Go's parser works today and Go's semantics are the
nearest. Rust fits Tuck's value model best but needs its parser rebuilt
against the schema. C# has the best parser (typed) but the widest semantic
gap: exceptions, references everywhere, and UTF-16.

**Phase 0: foundations.**
- An XLang schema validator: unknown kinds, *unknown fields*, wrong value
  types. The loader runs it and a CI check runs it on every parser's
  fixtures.
- The Go parser annotates types (`go/types`, `go/packages`) and fixes its
  five known losses: multi-assignment and multiple return, range value,
  typed composite literals, named results.
- The emitter emits exact integer widths.
- XLang additions: `exprType`, `calleeRef`, error set, refusal note.
- Install the .NET 8 SDK in the environment (setup script) so C# is
  testable.

*Exit:* every Go fixture validates. tests/tuck still passes. A Go file with
`uint32` hashing and `(T, error)` returns transpiles with exact types.

**Phase 1: Go wave 1** (P1, P3, P4, P5 bytes, P8; test-suite translation for
Go; the differential harness).
*Exit:* the wave-1 packages pass their own Go tests on Nim, Odin and D,
finished and strict, with goldens committed. One of them is benchmarked
against a hand-written `stdlib-project` module (checksum) in
`benches/SCORES.md`.

**Phase 2: Go wave 2** (P2 analysis and its three outcomes, P5 slices, P6,
P7 Go interfaces to sums).
*Exit:* `container/list` ships on a slab. `sort` ships with defunctionalized
or inlined comparators. Every refusal in these packages is a named, tested
reason.

**Phase 3: Rust** (parser rebuilt against the schema; P7 enums and traits,
P1 `Result`/`?`, P6 iterator fusion; local type inference from signatures,
plus a table for std methods).
*Exit:* two wave-3 crates pass their `#[test]` suites on three backends.

**Phase 4: C#** (P1 exception flow from Roslyn, P2 on classes, P4 UTF-16,
P7 inheritance to `+`/`mixin`, P6 LINQ fusion).
*Exit:* one wave-4 library passes its xUnit suite on three backends.

**Continuous:** each pass lands with tests/tuck cases: a positive case that
runs, and a refusal case that names its reason. The pass list stays in
`tuck_passes.nim`, which states what each pass guarantees.

---

## 7. Decisions for the Tuck owner

These are language questions the translations raise. The plan names the
default it takes until each is decided.

- **D1. Fallible implies `[io]`.** A pure decoder returning `!T` must be
  `[io]`, which spreads to every caller. Options:
  - accept it (the default)
  - allow `!T` without `[io]`
  - have libraries return their own result sum types
- **D2. Length and complexity budgets in `--release`** for translated code.
  Options: a per-module exemption, raising the limits, or an automatic
  extract-function pass (default: build with `--max-fn-lines:0` and report).
- **D3. Wrapping 64-bit arithmetic.** Options: `[wrapping]` local types (the
  default), or a `std/bits` family (`addWrap`, `mulWrap`, ...).
- **D4. Closures.** Ship defunctionalized code (the default), or wait for a
  language closure.
- **D5. Where translated libraries live.** In `stdlib-project` as community
  satisfiers per group, or in a separate `tuck-ports` repository with
  manifests (the default).
- **D6. Doc drift found while checking.** `int` overflow traps on the Nim
  backend, while LANGUAGE-OVERVIEW §7 says `int` is unchecked. Unsigned
  subtraction traps rather than yielding `?T`, unlike the 2026-08-25 ruling.
  The translation will follow the compiler. Which one is intended?

## 8. Risks

- **Rust without types.** `syn` gives no inference. Signatures and a std
  method table go far for library code. Heavy trait-generic crates (the
  `base64` engine design, `sha2`) will be refused until a real type oracle
  exists, probably rust-analyzer's crates.
- **P2 precision.** A conservative alias analysis refuses too much; a
  permissive one is unsound. Start conservative, and measure the refusal rate
  per library.
- **Tuck is still moving.** Generic `fnsig` and generic slabs are missing, and
  rulings change surface details. Goldens and the three-backend test runs
  catch drift. Each library's manifest pins the Tuck version it was proved on.
- **Readability.** Mask-and-store arithmetic and defunctionalized closures are
  correct but dense. Comments generated at each lowering site keep the output
  reviewable.

## 9. First three concrete steps

1. The schema validator, with the Rust parser's current output as its first
   failing fixture.
2. `go/types` annotation in the Go parser, plus its multi-value and
   composite-literal fixes.
3. Go `hash/adler32` end to end. It is the smallest package that needs P3
   (wrap and bits), P8 (none; its constants are literals) and the test
   translation: a full loop around the proof machinery on a tiny target.
   Then `encoding/hex` for P1.
