# Reporters

Batch checks over a corpus of `.xljs` files, one per pipeline stage. Each
names what fails and groups the failures by cause, so a change to a parser,
a pass or a backend can be judged on many inputs at once.

| reporter | stage | question |
|---|---|---|
| `validate_xljs.nim` | load | does each file load: the schema, and every required child present |
| `transform_reporter.nim` | lower | which source-specific (`xnkExternal_*`) kinds do the target's passes leave? For Tuck, the kinds its emitter translates itself (`tuckEmitterKinds`, `src/transforms/tuck_passes.nim`) are not counted |
| `transpile_reporter.nim` | emit | does the transpiler finish (exit status, crash, timeout)? For Tuck it also tallies the notes each generated file lists at its top: what the corpus needs that the backend does not do yet |
| `compile_reporter.nim` | target | does the output check: `nim check`, or with `--lang tuck`, `tuck ch`; with `--build` also `tuck b`; with `--run`, run it and compare stdout (and an `exit=N` trailer) with the expected `NAME.out` |

`report.sh` builds the transpiler and all four, and runs them in that order:

```sh
reporters/report.sh --target-lang:tuck --run CORPUS_DIR [OUT_DIR]
```

A corpus with expected outputs comes from the Tuck harness:

```sh
KEEP=/tmp/corpus tests/tuck/run.sh        # NAME.xljs + NAME.out per case
reporters/report.sh --target-lang:tuck --run /tmp/corpus /tmp/report
```

Add any other `.xljs` (a library run through a parser, with its native
program's output as `NAME.out`) to the corpus directory.

The transpiler exits 1 when any input fails to load or translate, and the
loader refuses an input whose required child nodes are missing (the
`requiredNodesMissing` check of `src/core/xlang_schema.nim`) instead of
letting a nil reach a later stage.
