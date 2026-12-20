# What Tuck handles differently: the gap catalog

Some constructs of the source languages have no Tuck equivalent, and that is
intentional: Tuck has values rather than references, errors as values rather
than exceptions, no module state outside actors, and no closures. This file
lists each such construct with a program that demonstrates it, what the
translation does with it today, Tuck's own way, and the options for
accommodating it. Which option, if any, is the language owner's ruling. The
transpiler never changes the Tuck compiler; a ruling either picks a
translation that uses what Tuck already has, or asks Tuck to change.

Part 2 lists defects in the Tuck compiler found along the way: things Tuck
means to do and does not.

## How each entry is kept honest

Every sample is a case in `tests/tuck/cases/gap_*`, run by `tests/tuck/run.sh`:

- `expected/NAME.out` is what the source language prints (`run.sh
  --reference`), never written by hand.
- `expected/NAME.gap` is what the translation prints instead, or
  `expected/NAME.refused` is the first error `tuck ch` gives.
- The harness reports GAP while the translation does exactly that. It fails
  as soon as the output changes, including when the gap closes; the file is
  then deleted and the entry here updated.

| # | Gap | Sample | Shows as |
|---|---|---|---|
| 1 | Shared objects (aliasing, identity) | `gap_alias.java` | different output |
| 2 | An object that holds its own type | `gap_recursive.java` | refused, TK-TY17 |
| 3 | `null` | `gap_null.java` | different output |
| 4 | Exceptions | `gap_exceptions.py` | different output, exit 1 |
| 5 | Mutable module state | `gap_statics.java` | different output |
| 6 | Closures that capture | `gap_closures.ts` | crash (exit 139) |
| 7 | Dynamic typing | `gap_dynamic.py` | refused |
| 8 | Fixed-width integer overflow | `gap_overflow.java` | trap (exit 1) |
| 9 | Arbitrary-precision integers | `gap_bigint.py` | wrong value, trap |
| 10 | UTF-16 text | `gap_utf16.java` | different output |
| 11 | Generators | `gap_generators.py` | refused |
| 12 | Concurrency: goroutines and channels | `gap_concurrency.go` | different output |
| 13 | `defer` inside a loop | `gap_defer_loop.go` | different output |
| 14 | Modules that import each other | `projects/jvproject` | same output, one module per cycle |

Three earlier cases carry gaps from this list too: `scconstructs.scala` and
`tsconstructs.ts` (5, a mutable static; and 6 in `tsconstructs`), and
`crconstructs.cr` (4, a `raise` meeting a `rescue`).

---

## 1. Shared objects (aliasing, identity)

**The source.** A Java, C#, Kotlin, Scala, Python, PHP, TypeScript, Crystal
or Haxe object is a reference. Two names for one object see each other's
writes, an object in a list is the object outside it, and `==` asks "the
same object?".

```java
Counter x = new Counter();
Counter y = x;              // one object, two names
y.n = 5;
println(x.n);               // 5
bump(x);                    // c.n++ inside
List<Counter> list = ...; list.add(x);
list.get(0).n = 10;         // the element is x itself
println(x == y);            // true: one object
```

**Translation today:**

```tuck
var x = {n: 0} Counter
var y = x                   # a copy
y.n = 5
...
let ret = {c: x} bump       # in-out: bump returns its parameter, and
x = ret                     # the caller assigns it back
...
list[0].n = 10              # writes the list's copy
let tmp2 = x == y           # compares values
```

| Java prints | Tuck prints |
|---|---|
| `through an alias: 5` | `through an alias: 0` |
| `after a call: 6` | `after a call: 1` (the call itself is right) |
| `through a list: 10` | `through a list: 1` |
| `x == y: true` | `x == y: false` |

**Tuck's way.** Values everywhere: a callee cannot write a parameter
(TK-TY15), `..` mutates a `var` in place, and `x = f {x}` writes back. When
identity, sharing or cycles are needed, a **slab** gives references
(`slab Counters = Counter`, `Counters.new`, `r.n = 5` writes the cell). A
slab belongs to main's thread or to one actor.

**Options.**
- (a) Translation only (PLAN.md P2): an alias analysis classifies each
  object flow. An object nothing aliases stays a value, as now. A callee's
  write becomes in-out, as now. An object reachable from two live places
  that is written becomes a slab cell, and `==` on it compares references.
  Exact where the analysis can prove which case applies, and refused
  elsewhere. No Tuck change.
- (b) A Tuck change: none required by (a). Generic code over slabs would
  help (`fn f[R]({r: R})`; a proposal awaits a ruling in Tuck's
  `thoughts/shared/plans/2026-10-04-generic-slabs-proposal.md`).

**Ruling:** _open_

## 2. An object that holds its own type

**The source.** A linked list node, or a tree node with a parent link,
refers to nodes of its own class.

```java
class Node { int value; Node next; }
class TreeNode { String name; TreeNode parent;
    String path() { return parent == null ? name : parent.path() + "/" + name; } }
```

**Translation today.** The fields are kept as written, and Tuck refuses them:

```
gap_recursive.tuck:15:1: Type Error [TK-TY17]: 'Node' contains itself: field
'next' stores a value of 'Node', so its size would be infinite. ...
```

The same refusal happens when the field is optional (`next: Node?`, tried
by hand), although `none` ends the chain the way a sum's base variant does.
In Heaps (Haxe), 51 modules stopped here: scene-graph `parent` links.

One shape is translated: a data record (no methods) whose cycle passes
through a sum type, as in Haxe's macro AST (`Expr` holds an `ExprDef`,
whose `EBinop` holds `Expr`s). The record is written as a one-variant sum
(`type Expr: | Expr({expr: ExprDef, pos: int})`), so the cycle runs
through sums only, whose recursive edges Tuck gives handles, and the
sum's other variants (`EConst`) end it (harness case HxAst). A record
that holds itself directly (`next: Node`) is left as written and refused:
nothing ends its chain but `null`, which no Tuck value is. A field written
through such a variant does not build on Odin (tuck#257).

**Tuck's way.** A recursive **sum** gets handles for its recursive edges
(`type List: | Nil | Cons({value: int, next: List})`), so a tree is a value
and a subtree cannot be shared. A **slab** gives parent links and cycles.

**Options.**
- (a) Translation only: a class whose self-typed fields are only ever
  built downward (a list, a tree without parent links) becomes a recursive
  sum with a `Nil` base variant. Anything with a back link (parent, a
  doubly linked list) becomes a slab (gap 1).
- (b) A Tuck change: accept `next: Node?` in a record, lowering it as a sum's
  edge is lowered, with `none` as the base case. Lists and trees that
  only point down would then translate as written.

**Ruling:** _open_

## 3. `null`

**The source.** A reference may be null, and null is no value of the type:
not `""` for a String, not `0` for an Integer.

```java
static String find(String[] words, String w) { ... return null; }
find(words, "") != null        // true: "" was found
Integer z = counts.get("zero"); z != null      // true: present, holding 0
```

**Translation today.** `null` is read as the type's zero value, so "absent"
and "empty" become the same value:

```tuck
fn find({words: Seq[str], w: str}) -> str:
  ...
  return ""
let tmp = {words: words, w: ""} find != ""
let z = {m: counts, key: "zero", zero: 0} mapGet
let tmp3 = z != 0
```

| Java prints | Tuck prints |
|---|---|
| `found "": true` | `found "": false` |
| `zero present: true` | `zero present: false` |

Rust's `Option` already becomes Tuck's `T?` exactly (`rsoption.rs`).

**Tuck's way.** `?T` and `none`.

**Options.**
- (a) Translation only: a reference type becomes `T?` wherever null can
  flow into it: a `null` assigned or returned, a nullable map lookup,
  Kotlin's and C#'s `T?`, TypeScript's `T | null`. Comparisons become
  `.ok` tests. A nullability inference over each program, with no Tuck
  change.

**Ruling:** _open_

## 4. Exceptions

**The source.** A raise unwinds to the nearest matching handler through any
number of calls; the exception's type picks the handler; `finally` runs
either way.

```python
def parse_digit(c):
    if c < "0" or c > "9": raise ParseError("not a digit: " + c)
def safe_parse(s):
    try: return parse_number(s)
    except ParseError as e: print("caught:", e); return -1
    finally: print("parsed", s)
try: print(10 // int("0"))
except ZeroDivisionError: print("division by zero caught")
```

**Translation today.** A raise prints and exits, and a handler is never
reached. `finally` runs, before a `return` inside the `try` too:

```tuck
fn parseDigit({c: str}) -> int [io]:
  if (c < "0") or (c > "9"):
    {text: "ParseError: " + ("not a digit: " + c)} printError
    {code: 1} exit
```

| Python prints | Tuck prints |
|---|---|
| `parsed 42` / `42` | `parsed 42` / `42` |
| `caught: not a digit: x` ... `still running`, exit 0 | (stderr `ParseError: not a digit: x`), exit 1 |

**Tuck's way.** Errors are values: `!T`, error enums, `err r.err` to
propagate, a `match` (or `if r.ok`) to handle. A fallible fn must be `[io]`
(decision D1). A runtime fault (a division by zero, an index out of range)
traps and cannot be handled.

**Options.**
- (a) Translation only: every fn that can raise returns `!T`. Each
  exception class becomes a variant of one error enum per program. A call
  inside `try` matches on the result, and a call outside it propagates the
  error with `err`. `finally` runs on both paths. This needs D1: today it
  marks every fallible pure fn `[io]`, and everything that calls one.
  Runtime faults the source catches (`ZeroDivisionError`) need a check
  before the operation.
- (b) A Tuck change: D1 (a pure fn may be fallible).

**Ruling:** _open_ (and D1)

## 5. Mutable module state

**The source.** A static field or module variable written at run time is
state shared by every caller.

```java
class Ids {
    static int next = 1;
    static List<String> registry = new ArrayList<>();
    static int fresh(String name) { registry.add(name); return next++; }
}
```

**Translation today.** A static nothing writes becomes a constant or a fn
that computes it, which is exact. A written one is not translated: its reads
are stubs and its writes are left out.

```tuck
fn fresh({name: str}) -> int [io]:
  {arg0: name} xRegistryAdd       # a pending stub
  return {} next                  # a pending stub; the write is left out
```

Java prints `1 2 3 3`; the translation prints `0 0 0 0`.

**Tuck's way.** An **actor** is a singleton whose fields are module state,
reached by messages. Otherwise state is passed explicitly: a parameter the
callee updates (`..`) and returns.

**Options.**
- (a) Translation only, actor: one actor per class with written statics.
  A read or write becomes a message, and every fn that touches the state
  becomes `[io]`.
- (b) Translation only, explicit state: the statics become one record,
  passed in-out through every fn that reaches them, a call graph's worth of
  extra parameters. This is exact and pure.
- (c) A Tuck change: module state owned by main's thread, as a top-level
  slab already is.

**Ruling:** _open_

## 6. Closures that capture

**The source.** A function value that reads or writes a variable of the
scope it was made in.

```ts
function makeCounter(): () => number { let n = 0; return () => { n += 1; return n; }; }
xs.map(x => x * k)                         // reads k
handlers.push(s => log.push("first " + s)) // writes log
```

**Translation today.** A lambda that captures nothing is lifted to a fn and
named as a value (`:f`). A local closure that is only called and only reads
its captures gets them as extra parameters. Any other capture is a pending
stub. A stub standing for a fn value is nil, so calling it crashes:

```tuck
fn makeCounter() -> FnToF64 [io]:
  var n = 0
  return {} untranslatedClosureCapturingN
```

tsx prints `3 1 10,20,30 first event; second event`; the translation exits
with 139 (SIGSEGV) at the first call.

**Tuck's way.** No closures: `fnsig` types and `:name` references to
top-level fns.

**Options.**
- (a) Translation only (D4's default), defunctionalized: per fnsig, a sum
  with one variant per lambda, the variant holding its captured values, and
  an `apply` that matches. This is exact for captures that are only read. A
  captured variable that is written (the counter, `log`) is shared state,
  which needs a slab cell (gap 1).
- (b) A Tuck change: closures capturing by value (immutable captures).
  This would cover `map`/`filter` lambdas directly; written captures still
  need (a)'s slab.

**Ruling:** _open_ (D4)

## 7. Dynamic typing

**The source.** One function over values of several types chosen at run
time, and lists of mixed types. Python and PHP have this everywhere;
TypeScript has it through `any`, and Haxe through `Dynamic`.

```python
def twice(x): return x * 2
twice(21); twice("ab"); twice([1])
for v in [7, "x", [1, 2, 3]]: print(describe(v))   # isinstance inside
```

**Translation today.** A parameter takes the type its first use suggests, so
the other calls are refused:

```
gap_dynamic.tuck:28:18: Type Error: field 'x' of call to 'twice' expects int but got str
```

In Heaps (Haxe), every shader's generated `getParamValue(index):Dynamic`
failed this way (at least 64 modules).

**Tuck's way.** Static types: generics, interfaces, sums.

**Options.**
- (a) Translation only: one copy of the fn per argument type a call site
  passes (`twice` over int, str and list), and a sum for a value that holds
  several types (`[7, "x", [1, 2, 3]]` becomes a list of
  `| I({v: int}) | S({v: str}) | L({v: Seq[int]})`). `isinstance` becomes a
  `match`. Exact when every type reaching the fn is known statically, and
  refused otherwise (Haxe's `Dynamic` from untyped code).
- (b) A Tuck change: a dynamic type, which is likely against the language's
  design. Listed for completeness.

**Ruling:** _open_

## 8. Fixed-width integer overflow

**The source.** Java's and C#'s `int` (and Kotlin's, Scala's, Go's `int32`)
wrap at 32 bits, and a string hash relies on it (`h = 31*h + c`). Their
`long` wraps at 64.

```java
int big = Integer.MAX_VALUE;
println(big + 1);                  // -2147483648
println(hash("hello world, overflow"));   // 1440039738
long l = Long.MAX_VALUE; println(l + 1);  // -9223372036854775808
```

**Translation today.** Every integer is Tuck's `int` (64 bits; Go's widths
are kept and wrapped). `big + 1` is 2147483648. The 64-bit overflow traps,
so the program stops at `hash` (stderr `over- or underflow`, exit 1).

**Tuck's way.** `i32` and the other narrow types trap by default.
`type JInt = i32 [wrapping]` wraps (checked by hand:
`2147483647 + 1` is negative), which is exactly Java's `int`. `int` and
`i64` are documented as unchecked but trap (part 2, `int_overflow_traps`:
decision D6).

**Options.**
- (a) Translation only: Java's and C#'s `int` become a `[wrapping]` i32
  type, and `long` a `[wrapping]` i64 if D3 allows one. `char` arithmetic
  is already promoted to its code. No Tuck change for 32 bits.
- (b) A Tuck change: D3 (wrapping 64-bit) and D6 (does `int` trap?).

**Ruling:** _open_ (D3, D6)

## 9. Arbitrary-precision integers

**The source.** A Python `int` never overflows.

```python
print(2 ** 64)                     # 18446744073709551616
print(factorial(25))               # 15511210043330985984000000
```

**Translation today.** `2 ** 64` is computed as a float and printed
`1.8446744073709552e+19`; `factorial(25)` traps (exit 1).

**Tuck's way.** None: `int` is 64 bits.

**Options.**
- (a) Translation only: a big-integer type in the compat layer (`pycompat`,
  written in Tuck over `Seq[int]` limbs), used where a value can exceed 64
  bits. That is undecidable in general, so either every Python `int` is
  big (exact, slow) or only what an analysis flags is (fast, and refused
  where unsure).
- (b) A Tuck change: a big integer type in Tuck's std.

**Ruling:** _open_

## 10. UTF-16 text

**The source.** A Java, C#, JavaScript or TypeScript string is UTF-16:
`length()` counts 16-bit units and `charAt` and `indexOf` index them. An
emoji is two units.

```java
String s = "héllo";
s.length();            // 5
(int) s.charAt(1);     // 233
s.indexOf("l");        // 2
"a😀b".length();       // 4
```

**Translation today.** A Tuck `str` is UTF-8 bytes, and offsets are byte
offsets: `6`, `65533` (half of é), `3`, `false` for `substring(0, 2)`, `6`.
They agree only on ASCII text.

**Tuck's way.** `str` is UTF-8; `std/str` decodes runes.

**Options.**
- (a) Translation only: the compat modules (`javacompat`, `cscompat`,
  `tscompat`) count and index in UTF-16 units over the UTF-8 text. That is
  exact, and costs O(n) per indexed access unless a string carries an
  index.
- (b) A Tuck change: a UTF-16 view, or code-unit indexing, in `std/str`.

**Ruling:** _open_

## 11. Generators

**The source.** `yield` suspends a function and resumes it when the next
value is asked for, so an infinite sequence can be taken lazily.

```python
def naturals():
    n = 0
    while True: yield n; n += 1
def evens(limit):
    for n in naturals():
        if n >= limit: return
        if n % 2 == 0: yield n
```

**Translation today.** `yield` is not translated (each one is left as a
comment), and iterating the generator is refused:

```
gap_generators.tuck:22:7: Type Error: value is not an iterable with a known element type
```

**Tuck's way.** No generators. Tasks suspend, but for I/O, not to produce
values.

**Options.**
- (a) Translation only: a generator becomes an object holding its locals
  and a resume point, with a `next` returning `T?`. This is the standard
  state-machine lowering, and a `for` over it loops until `none`. It is
  exact; the generated code is long.
- (b) A Tuck change: an iterator construct (Nim's `iterator`, C#'s
  `yield return`).

**Ruling:** _open_

## 12. Concurrency: goroutines and channels

**The source.** Goroutines send on a channel and main gathers the results
(the same shape arises with C#'s `Task`, Kotlin's coroutines and Python's
`asyncio`).

```go
out := make(chan int)
for i := 1; i <= 4; i++ { go square(i, out) }
for i := 0; i < 4; i++ { sum += <-out }      // 30
```

**Translation today.** Not translated: the `go` statement and the channel
send are dropped, and the receive is a stub. It prints `0`.

**Tuck's way.** Actors (singletons with mailboxes) and tasks (async code
that looks synchronous, `[io]`), with `on select` for timeouts.

**Options.**
- (a) Translation only: a goroutine becomes a task and a channel an actor
  holding a queue; a send and a receive become messages. The mapping is
  exact for this fan-in shape. Unbuffered rendezvous and `select` over
  several channels need care.
- (b) A Tuck change: a channel type.

**Ruling:** _open_

## 13. `defer` inside a loop

**The source.** Go runs a deferred call when the function returns, so a
`defer` in a loop body piles up and runs in reverse at the end.

```go
for i := 0; i < 3; i++ { defer fmt.Println("deferred", i); fmt.Println("loop", i) }
fmt.Println("end of visit")
```

**Translation today.** A `defer` at a fn's top level is translated exactly,
to Tuck's `defer:`. One inside a block is left out (reported), because
Tuck's runs when the block ends. Go prints `deferred 2, 1, 0` last; the
translation prints none of them.

**Tuck's way.** `defer:` runs at the end of its scope.

**Options.**
- (a) Translation only: a fn-level list of deferred calls (their argument
  values recorded where the `defer` stands, one variant per deferred call
  site), run in reverse by one top-level `defer:`. This is exact, without
  closures.
- (b) A Tuck change: a fn-scoped `defer`.

**Ruling:** _open_

## 14. Modules that import each other

**The source.** Files of one program refer to each other freely: in Java,
`Counter.pairWith` returns a `Pair` and a `Pair` holds a `Counter`; in
Haxe, Heaps' scene graph ties 158 modules together.

**Translation today.** Project mode (`--project`) translates a directory
as modules that import each other, and a cycle of files becomes one module
(`tests/tuck/projects/jvproject`: `app.Counter` and `app.Pair` are one
module, `appCounter`). The output is the source's; the module structure is
not. A type two files of one module would declare under one name is
renamed (`h3d.scene.pbr.Light` is `PbrLight` beside `h3d.scene.Light`).

**Tuck's way.** An import cycle is refused: `import cycle through
h2dObject.tuck`. (Within one module, recursion between types is allowed.)

**Options.**
- (a) Translation only: as now, a cycle is one module.
- (b) A Tuck change: modules that import each other, which would keep the
  source's file structure.

**Ruling:** _open_

---

# Part 2: defects in the Tuck compiler

Hand-written Tuck that reproduces each one is in `tests/tuck/defects/`. Each
file says what is expected, what happens, and where the translation met it.
`tests/tuck/run.sh --defects` reports DEFECT for each one that still
reproduces, and fails once one does not, so the report and the emitter's
workaround are revisited. Each was met by translated code, and the emitter
avoids it.

| File | Defect | How it shows | Issue |
|---|---|---|---|
| `after_return.tuck` | a statement after `return` | `tuck ch` crashes: "the SSA mirror is malformed" | [tuck#238](https://github.com/kobi2187/tuck/issues/238) |
| `assign_to_call.tuck` | `{} f += 1` and `{} f = v`, a write to a call's result | checks, then the Nim build fails | [tuck#239](https://github.com/kobi2187/tuck/issues/239) |
| `mixed_object_list.tuck` | `[a, b]` with `a: Sq`, `b: Rect`, both satisfying one interface | checks, then the Nim build fails | [tuck#240](https://github.com/kobi2187/tuck/issues/240) |
| `generic_record_literal.tuck` | `let m: Map[str, int] = {keys: [], values: []}`, no constructor | checks, then the Nim build fails | [tuck#241](https://github.com/kobi2187/tuck/issues/241) |
| `list_in_method_payload.tuck` | `st.peek {vs: [5]}`, a list literal in a method's payload | the Nim lowering stops: an id held by two nodes | [tuck#242](https://github.com/kobi2187/tuck/issues/242) |
| `sum_field_recursive_and_plain.tuck` | `\| Num({v0: int})` beside `\| Neg({v0: Expr})` | checks, then the Nim build fails | [tuck#243](https://github.com/kobi2187/tuck/issues/243) |
| `interface_call_as_receiver.tuck` | `s.area.toStr` with `s` an interface | the Nim emitter asserts: an interface call reached it unlowered | [tuck#244](https://github.com/kobi2187/tuck/issues/244) |
| `shorthand_type_parameter.tuck` | `out.push {v}` in `fn f[T]`, where `v: T` | refused ("missing required field 'value: T'"), though the same over `Seq[int]` checks | [tuck#245](https://github.com/kobi2187/tuck/issues/245) |
| `int_overflow_traps.tuck` | `int` overflow | traps at run time; LANGUAGE-OVERVIEW §7 says `int` is unchecked (D6) | [tuck#246](https://github.com/kobi2187/tuck/issues/246) |
| `interface_across_modules/` | an interface in one module, an object satisfying it in another, `import console` | refused: "finished library 'console' imports 'iface_variants', which is partial" (TK-PO03) | [tuck#247](https://github.com/kobi2187/tuck/issues/247) |
| `pending_fnsig_nil.tuck` | a `pending` fn whose result is a `fnsig` value, called | checks and builds, then segfaults: the stub returns nil (SIGSEGV, exit 139) | [tuck#237](https://github.com/kobi2187/tuck/issues/237) |
| `negative_literal_pattern.tuck` | `-1:`, a negative number as a `match` pattern | refused by the parser: "Unexpected pattern syntax: tkMinus"; the emitter writes such a switch as an if-chain | [tuck#249](https://github.com/kobi2187/tuck/issues/249) |
| `variant_code_collision.tuck` | `type Color: \| Afo \| Ajj`, two fieldless variants whose names hash alike | refused: "Error Id Collision" (every fieldless variant is a 16-bit error id); project mode renames one of a colliding pair | [tuck#252](https://github.com/kobi2187/tuck/issues/252) |
| `fn_names_fold_on_nim.tuck` | `fn mapSet` beside `fn Map_set` | checks, builds on Odin and D (exit 23); on Nim "implementation of 'tuckˑfnˑmapSet' expected": Nim folds case and `_`, and the prefix is the first character; Haxe's map fns are `HxMap_*` | [tuck#253](https://github.com/kobi2187/tuck/issues/253) |
| `member_call_through_field.tuck` | inside `Output`, `self.b.getBytes` where `b` is a `Buffer` and both declare `getBytes` | refused: "missing required field 'self: Output'"; `self.b.getBytes {}` resolves to Buffer's, so the emitter writes that | [tuck#254](https://github.com/kobi2187/tuck/issues/254) |
| `exit_ends_valued_fn.tuck` | a fn with a result whose last statement is `{code: x} exit` | checks; every backend writes `return exit(x)` and refuses it; the emitter writes an unreachable `return` of the zero value after a lowered throw | [tuck#255](https://github.com/kobi2187/tuck/issues/255) |
| `sum_field_write_odin.tuck` | `s.w = 5` on a `var` holding a payload variant | checks, builds on Nim and D (exit 15); Odin "Cannot assign to s.(Shape_Box).w". Met where a data record on a cycle through a sum type (Haxe's macro AST) is written as a one-variant sum | [tuck#257](https://github.com/kobi2187/tuck/issues/257) |

One defect found earlier is fixed in Tuck since: a call inside an operator
in a `push` payload (`xs.push {value: {s: a} f + b}`) now builds and runs.
