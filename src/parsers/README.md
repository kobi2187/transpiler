# The front ends

One directory per source language. Each front end turns that language's
source into XLang JSON (`.xljs`, the schema in `src/core/xlangtypes.nim`).
`STATUS.md` records where each one stands.

## The command line, the same for every front end

```
PARSER FILE               one file
PARSER DIR [OUTDIR]       every source file under DIR
```

**One file**: its XLang on stdout. (Go and Rust write `FILE.xljs` beside
the file instead, as they always have.)

**A directory**: every file with the language's extension under `DIR`, at
any depth, in path order, each written to `OUTDIR/REL.xljs`, where `REL`
is its path under `DIR` with the extension replaced. `OUTDIR` defaults to
`DIR`, so each `.xljs` lands beside its source. Not entered: directories
whose name starts with `.`, and dependency or build output
(`node_modules`, `vendor`, `target`, `build`, `obj`, `bin`, `out`,
`__pycache__`).

A file the front end cannot convert does not stop the run: a parse error,
an exception or a crash in the converter, or an empty result, is logged to
stderr as it happens,

```
FAIL a/b/Bad.java: <the reason>
```

and the run goes on. At the end, on stderr, the count and then each
failure again, so none is lost in the log above it:

```
3 files: 2 converted, 1 failed
  a/b/Bad.java: <the reason>
```

Exit status: 0 when every file converted, 1 when any failed, 2 for a
usage error (no such path).

Nothing else is printed on stdout in directory mode, so a run can be piped
or diffed. `tests/tuck/run.sh --dirs` checks this contract for every front
end whose toolchain is present: a tree with good files at two depths, a
file that does not parse, and files under directories that are skipped.

TypeScript reads `.ts` and `.tsx`, not declaration files (`.d.ts`).
Kotlin and TypeScript analyse a directory's files together, as one program,
so a type declared in another file resolves.

**Haxe** works on a whole program, not a file: its front end is a typing
macro, and Haxe stops at the first type error. `haxe/haxe_to_xlang.sh DIR
[OUTDIR]` types every module under `DIR` (the class path root) in one
pass; if that fails, it reports the error and converts the modules one at
a time, so one broken module fails alone. Haxe options a library needs
(`-lib format`, `-D name`) go in `HAXE_FLAGS`.
