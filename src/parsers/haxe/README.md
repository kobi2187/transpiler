# Haxe to XLang

`HaxeToXLang.hx` is a typing macro: Haxe types the program, and the macro
converts the **typed** AST (`TypedExpr`) to canonical XLang JSON (the schema
in `src/core/xlangtypes.nim`) itself. Working on the typed tree means every
expression has its type, overloads and abstracts are resolved, and inlined
code is already expanded.

## Usage

`haxe_to_xlang.sh` is the command line every front end shares
(`src/parsers/README.md`):

```sh
haxe_to_xlang.sh File.hx            # its XLang on stdout
haxe_to_xlang.sh DIR [OUTDIR]       # every module under DIR -> OUTDIR/REL.xljs
HAXE_FLAGS="-lib format -D x" haxe_to_xlang.sh DIR OUT   # options a library needs
```

`DIR` is the class path root: `a/b/C.hx` is module `a.b.C`. All modules are
typed in one pass, so a type from another module resolves. Haxe stops at a
program's first type error; when that pass fails, the script reports the
error and converts the modules one at a time, so a module that does not
type fails alone.

The macro can be called directly too:

```sh
haxe -cp . -cp src/parsers/haxe --main Main --no-output --macro "HaxeToXLang.run('Main')"
haxe -cp src ... --no-output --macro "HaxeToXLang.runAll('out', 'src')"
haxe -cp src ... --no-output --macro "HaxeToXLang.runAll('out', 'src', null, true)"
```

The fourth argument of `runAll` also converts the modules of Haxe's own
standard library that the program's modules reach through their imports
(`haxe.Int64`, `StringTools`): they are Haxe code, written beside the
others by module path (`out/haxe/Int64.xljs`). Left out are the target's
externs (`js.lib.*`), the macro API, extern classes, and `HxOverrides`, the
JavaScript target's glue, whose functions `haxecompat.tuck` has.
`haxe_to_xlang.sh` passes it in directory mode (`HAXE_STD=0` leaves the std
out).

## neutral_std: the std the converter reads first

`neutral_std/` stands before Haxe's std on the class path (the script and
the harness put it there; a hand-run `haxe` adds `-cp
src/parsers/haxe/neutral_std`). A program typed for a target (Heaps for
`--js`) otherwise inlines that target's internals into its own code:
`Bytes` as `ArrayBuffer` views, `Map` as JavaScript objects,
`Std.isOfType` as `js.Boot`. With it, the program converts the same
whatever its target:

- Externs, with their Tuck in `haxecompat.tuck`: `haxe.io.Bytes` (the eval
  target's API; a `Seq[int]` of 0..255 in Tuck, `Bytes_*`), the maps
  (`StringMap`, `IntMap`, `ObjectMap`; a Tuck `Map`, `HxMap_*`),
  `haxe.ds.List` (a Tuck `Seq`, `HxList_*`; its `first`, `last` and `pop`
  are the emitter's), `EReg` (no Tuck regular expressions: pending),
  `haxe.Timer` (`stamp` is `Timer_stamp`, Tuck's monotonic clock; a timer
  that runs a fn later is pending), `Xml` (a tree whose nodes hold their
  parent, which needs references, GAPS.md 1 and 2: pending), `Std`,
  `StringTools` (`StringTools_*`) and `haxe.io.FPHelper` (`FPHelper_*`).
  On js, `Bytes` also has the `b` view a js program reads under
  `@:privateAccess`; the converter reads it as the bytes themselves.
- Haxe source over `Bytes`' API: `haxe.io.Input`, `Output`, `BytesInput`,
  `BytesOutput`, `BytesBuffer`. They are Haxe's own with the target branches
  resolved to the portable one and every byte read or written through
  `Bytes` (`Input.readInt32` signs its top byte, so that 32-bit and 64-bit
  Ints agree). Converted from source like the program.
- The macro context (the converter itself runs in it) gets Haxe's own
  `StringTools`, `FPHelper`, `List`, `EReg`, `Timer` and `Xml`: those files are `#if macro`
  the original.

A Haxe `String` method is `String_*` in haxecompat (UTF-8: an index counts
bytes, GAPS.md 10).

## What the typed AST is turned into

- Classes, interfaces, enums (a sum type when a constructor has arguments),
  typedefs of structures (a data class), aliases. An abstract over a type
  is that type; its methods are already static calls taking `this`.
- `static inline var` is a constant; the typer has put its value at every
  read.
- An enum `switch` the typer lowered to `index` tests and
  `TEnumParameter` reads is rebuilt as a match on the variant, with its
  fields bound.
- `return switch ...` and `return if ...`: each arm returns.
- The typer's temporaries (all named `` ` ``) are numbered per module
  (`hx1`, `hx2`, ...).
- Two variables of one fn with one name (the inliner puts a callee's `b`
  beside the caller's) are told apart by the typer's id: `b`, `b2`. An
  abstract's underlying value, a parameter named `this`, is `thisValue`.
- `Std.string(x)` is `"" + x`; `Std.int(x)` truncates.
- A structure literal takes the name of the typedef it matches.
- `Std.int(x)`, and the JS target's inlined `(cast x) | 0`, is truncation;
  `/` is true division; `Sys.println` and `trace` (`` `trace `` on js) print.
- `for (k => v in m)`, which the typer lowers to a loop over
  `keyValueIterator()`'s `hasNext` and `next` (an Array's inlined
  `ArrayKeyValueIterator`), is a foreach of the pair: a map's keys and
  values, an array's indices and elements. `new Map()` is an empty map.
- The inliner's `var _this = this.b` that stands for a place is that place:
  writes through it reach the field, as a reference would.
- A class's base and its interfaces are imported like any type it names.
- A generic class, or a generic structure typedef, keeps its type arguments
  (`IMap<Int, Int>`, `Iterator<Xml>`); Haxe's `IMap<K, V>`, the interface
  every map satisfies, is a Tuck map, and `Iterator<T>`/`Iterable<T>` a Seq.
- A call or field read on an extern left pending (`Xml`, `EReg`, `Timer`) is
  cast to the type Haxe gives it, so the stub standing in for it is typed.
- A structure type is one shape per structure as converted: two Haxe
  spellings of one type (a typedef, an abstract over it) are one shape.

What Tuck handles differently (`Dynamic`, references, exceptions) is in
`src/backends/tuck/GAPS.md`. The harness cases are
`tests/tuck/cases/HxProbe.hx`, `HxConstructs.hx`, `HxBytes.hx`, `HxMaps.hx`,
`HxList.hx` and `HxStr.hx`, and the project `tests/tuck/projects/hxproject` (haxe.io
readers and writers converted from neutral_std). The front end was
tried on Heaps (542 modules, see `src/parsers/STATUS.md`).
