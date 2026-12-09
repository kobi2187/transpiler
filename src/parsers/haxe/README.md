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
```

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
- A structure literal takes the name of the typedef it matches.
- `Std.int(x)`, and the JS target's inlined `(cast x) | 0`, is truncation;
  `/` is true division; `Sys.println` and `trace` print.

What Tuck handles differently (`Dynamic`, references, exceptions) is in
`src/backends/tuck/GAPS.md`. The harness cases are
`tests/tuck/cases/HxProbe.hx` and `HxConstructs.hx`. The front end was
tried on Heaps (542 modules, see `src/parsers/STATUS.md`).
