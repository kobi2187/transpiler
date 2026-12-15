#!/bin/bash
# End-to-end tests for the Tuck backend (`--target-lang:tuck`).
#
# Each case in cases/ is a source program:
#   NAME.xlang  the XLang text format, read by src/parsers/xlang/xlang_to_xljs
#   NAME.go     Go, read by src/parsers/go (skipped when `go` is absent)
#   NAME.cs     C#, read by src/parsers/csharp (Roslyn; skipped when `dotnet`
#               is absent). The parser is built from a copy of its sources, so
#               the tracked obj/ under src/parsers/csharp stays untouched
#   NAME.rs     Rust, read by src/parsers/rust (syn; skipped when `cargo` is
#               absent). Built into $CARGO_TARGET_DIR when set, else under the
#               work dir, never into the tracked target/; the expected output
#               is what rustc's build of NAME.rs prints
#   NAME.java   Java, read by src/parsers/java (JavaParser; skipped when
#               `javac` is absent). Its jars are fetched into the parser's
#               ignored lib/ by its build.sh; the classes are built under the
#               work dir. The expected output is what `java` prints
#   NAME.kt     Kotlin, read by src/parsers/kotlin (the Kotlin compiler's PSI;
#               skipped unless its jars are in src/parsers/kotlin/lib, as its
#               build.sh fetches them). The expected output is what the
#               Kotlin build of NAME.kt prints
#   NAME.php    PHP, read by src/parsers/php (nikic/php-parser; skipped when
#               `php` is absent; its vendor/ is installed by `composer install`).
#               The expected output is what `php` prints
#   NAME.py     Python, read by src/parsers/python/python_to_xlang_canonical.py
#               (skipped when `python3` is absent). The expected output is
#               what `python3 NAME.py` prints
#   NAME.scala  Scala, read by src/parsers/scala (scalameta; skipped when `java`
#               is absent; its jars are fetched into the ignored lib/ by
#               fetch-libs.sh). The expected output is what the Scala 2.13
#               build of NAME.scala prints
#   NAME.ts     TypeScript, read by src/parsers/typescript (the TypeScript
#               compiler's parser and type checker, run with tsx; skipped
#               when `npm` is absent). The expected output is what
#               `tsx NAME.ts` prints
#   NAME.nim    Nim, read by src/parsers/nim (the Nim compiler's own parser, from
#               the installed compiler's sources). The expected output is
#               what Nim's build of NAME.nim prints
#   NAME.cr     Crystal, read by src/parsers/crystal (the Crystal compiler's own
#               parser; skipped when `crystal` is absent). The expected
#               output is what Crystal's build of NAME.cr prints
#   NAME.d      D, read by src/parsers/d (libdparse; skipped when `ldc2` or
#               src/parsers/d/libdparse is absent)
#   NAME.hx     Haxe, read by src/parsers/haxe (a typing macro: Haxe types the
#               module and the macro converts its typed AST; skipped when
#               `haxe` is absent). A Haxe module's name starts with a capital,
#               so its case does too (`HxProbe.hx`). The expected output is
#               what `haxe --interp` prints
#   NAME.xljs   XLang JSON as-is, for the source-specific (xnkExternal_*) kinds
#               no parser that builds here produces; make_lowering_xljs.py
#               writes lowering.xljs
#
# and runs through four stages, each compared or checked:
#   1. transpile to Tuck           = expected/NAME.tuck (golden; --bless rewrites);
#      compat_libs/tuck/*.tuck, the modules it may import, go beside it
#   2. `tuck ch`                   must pass
#   3. `tuck b`                    must build
#   4. run the binary              stdout + "exit=N" = expected/NAME.out
#
# Stages 2-4 need the Tuck compiler: $TUCK, else `tuck` on PATH, else a
# sibling checkout's ../tuck/tuck; without one they SKIP. `tuck b` drives the
# Nim compiler, which must be on PATH.
#
# With KEEP=DIR, each case's NAME.xljs is copied to DIR beside its expected
# NAME.out: a corpus for the reporters (reporters/README.md).
#
# expected/NAME.gap, where there is one, is what the translation prints
# while a gap it differs by is open: the run reports GAP while it prints
# exactly that, and fails when it prints anything else, the reference
# included (then the gap is closed and the file goes). What each gap is, is
# said in the case's source and in src/parsers/STATUS.md.
#
# expected/NAME.refused is the same for a gap `tuck ch` refuses: the first
# error it gives, while that gap is open. Every gap_* case is one entry of
# src/backends/tuck/GAPS.md, the catalog of what Tuck handles differently.
#
# An expected NAME.out is what the source program prints when its own
# language runs it, never written by hand and never Tuck's output:
#   --reference         runs each named case with its own toolchain and
#                       writes expected/NAME.out (stdout + "exit=N")
#   --verify-reference  runs them the same way and compares, writing nothing
# (.xlang and .xljs cases have no source language to run.) `--bless` rewrites the goldens, expected/NAME.tuck; it writes an
# expected/NAME.out only where there is none.
#
# `--dirs` checks instead the front ends' directory mode, the command line
# every front end shares (src/parsers/README.md): each one, run on a tree
# holding two good files at two depths, one that does not parse, and copies
# under a hidden and a dependency directory, converts the two, logs the one,
# enters neither of the others, and ends with the count. Name extensions
# (`--dirs go java`) to check only those.
#
# KEEP_WORK=1 keeps the work directory (its path is printed by mktemp's
# name, /tmp/tuck-e2e.*) for reading what a run wrote.
#
# `--defects` runs tests/tuck/defects/*.tuck instead: hand-written Tuck that
# reproduces a defect in the Tuck compiler (GAPS.md, part 2), each saying
# how it shows (`# reproduces: check-crash`, `check-accepts-build-fails`,
# `check-refuses`, `run-traps`, `run-crashes`); one that shows on a single
# backend names it (`# backend: odin` or `dlang`), and is built with that one.
# DEFECT while it still does; a failure once it no longer does, so the report
# and the emitter's workaround are revisited.
#
# `--nim` runs every case through the Nim backend instead (`--target-lang:nim`,
# the transpiler's default target): its Nim built against src/runtime and
# compat_libs, run, and compared with the same expected output, the known
# failures listed in expected/nim.known (see nim_case).
#
# Usage: tests/tuck/run.sh [--bless | --reference | --verify-reference | --dirs | --defects | --nim] [NAME...]

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CASES="$HERE/cases"
EXPECTED="$HERE/expected"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/tuck-e2e.XXXXXX")"
[ -n "${KEEP_WORK:-}" ] || trap 'rm -rf "$WORK"' EXIT

bless=0
reference=""
dirs=0
defects=0
nimmode=0
names=()
for a in "$@"; do
  case "$a" in
    --bless) bless=1 ;;
    --dirs) dirs=1 ;;
    --defects) defects=1 ;;
    --nim) nimmode=1 ;;
    --reference) reference=write ;;
    --verify-reference) reference=verify ;;
    *) names+=("$a") ;;
  esac
done

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
pass=0; fail=0; skip=0; gaps=0
ok()   { echo -e "  ${GREEN}ok${NC}   $1"; pass=$((pass + 1)); }
gapped() { echo -e "  ${YELLOW}GAP${NC}  $1"; gaps=$((gaps + 1)); }
bad()  { echo -e "  ${RED}FAIL${NC} $1"; fail=$((fail + 1)); }
skipped() { echo -e "  ${YELLOW}SKIP${NC} $1"; skip=$((skip + 1)); }

# --- tools -------------------------------------------------------------------

# The translation builds against Tuck's project stdlib (`--stdlib:stdlib-project`,
# tuck/stdlib-project/modules), which shadows std/ and adds what std/ lacks
# (math's fmod, floor, the float <-> bits casts). TUCK_STDLIB= (empty) builds
# against std/ instead.
TUCK_STDLIB="${TUCK_STDLIB-stdlib-project}"
STDLIB_FLAG=()
[ -n "$TUCK_STDLIB" ] && STDLIB_FLAG=("--stdlib:$TUCK_STDLIB")
TUCK="${TUCK:-}"
if [ -z "$TUCK" ]; then
  if command -v tuck >/dev/null 2>&1; then TUCK="$(command -v tuck)"
  elif [ -x "$ROOT/../tuck/tuck" ]; then TUCK="$(cd "$ROOT/../tuck" && pwd)/tuck"
  fi
fi

echo "Building the transpiler and the XLang text parser..."
(cd "$ROOT" && nim c --hints:off --warnings:off -o:"$WORK/transpiler" main.nim) \
  > "$WORK/build.log" 2>&1 || { cat "$WORK/build.log"; exit 1; }
(cd "$ROOT" && nim c --hints:off --warnings:off -o:"$WORK/xlang_to_xljs" \
  src/parsers/xlang/xlang_to_xljs.nim) > "$WORK/build.log" 2>&1 \
  || { cat "$WORK/build.log"; exit 1; }
GO_PARSER=""
if command -v go >/dev/null 2>&1; then
  (cd "$ROOT/src/parsers/go" && go build -o "$WORK/go-xlang-parser" go_to_xlang.go) \
    > "$WORK/build.log" 2>&1 && GO_PARSER="$WORK/go-xlang-parser"
fi
cs_parser() {
  # builds the C# parser on first use; prints the dll, or fails
  local out="$WORK/csparser/csharp-to-xlang.dll"
  if [ ! -f "$out" ]; then
    command -v dotnet >/dev/null 2>&1 || return 1
    mkdir -p "$WORK/csharp-src"
    cp "$ROOT/src/parsers/csharp/"*.cs "$ROOT/src/parsers/csharp/"*.csproj "$WORK/csharp-src/"
    (cd "$WORK/csharp-src" && dotnet build -c Release -o "$WORK/csparser") \
      > "$WORK/csbuild.log" 2>&1 || return 1
  fi
  echo "$out"
}
rs_parser() {
  # builds the Rust parser on first use; prints the binary, or fails
  local target="${CARGO_TARGET_DIR:-$WORK/rust-target}"
  local out="$target/release/rust_to_xlang"
  if [ ! -f "$WORK/rsparser.built" ]; then
    command -v cargo >/dev/null 2>&1 || return 1
    (cd "$ROOT/src/parsers/rust" && CARGO_TARGET_DIR="$target" cargo build --release) \
      > "$WORK/rsbuild.log" 2>&1 || return 1
    touch "$WORK/rsparser.built"
  fi
  echo "$out"
}
[ -n "$TUCK" ] || echo -e "${YELLOW}No Tuck compiler found: check, build and run stages SKIP${NC}"

kt_parser() {
  # prints the classpath of a built Kotlin parser
  local src="$ROOT/src/parsers/kotlin"
  ls "$src"/lib/kotlin-compiler-embeddable-*.jar >/dev/null 2>&1 || return 2
  local cp; cp="$(ls "$src"/lib/*.jar | tr '\n' ':')"
  if [ ! -f "$WORK/ktparser.built" ]; then
    mkdir -p "$WORK/ktparser"
    java -cp "$cp" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect \
      -cp "$cp" -d "$WORK/ktparser" "$src/KotlinToXLangParser.kt" \
      > "$WORK/ktbuild.log" 2>&1 || return 1
    touch "$WORK/ktparser.built"
  fi
  echo "$cp$WORK/ktparser"
}

java_parser() {
  # prints the classpath of a built Java parser
  local src="$ROOT/src/parsers/java"
  if [ ! -f "$WORK/javaparser.built" ]; then
    ls "$src"/lib/javaparser-core-*.jar >/dev/null 2>&1 \
      || (cd "$src" && bash build.sh) > "$WORK/javabuild.log" 2>&1 || return 1
    mkdir -p "$WORK/javaparser"
    javac -d "$WORK/javaparser" -cp "$(ls "$src"/lib/*.jar | tr '\n' ':')" \
      "$src/JavaToXLangParser.java" >> "$WORK/javabuild.log" 2>&1 || return 1
    touch "$WORK/javaparser.built"
  fi
  echo "$(ls "$src"/lib/*.jar | tr '\n' ':')$WORK/javaparser"
}

scala_cp() { ls "$ROOT/src/parsers/scala/lib/"*.jar | tr '\n' ':'; }

scala_parser() {
  # prints the classpath of a built Scala parser; 2 when it cannot be had
  local src="$ROOT/src/parsers/scala"
  if [ ! -f "$WORK/scparser.built" ]; then
    command -v java >/dev/null 2>&1 || return 2
    "$src/fetch-libs.sh" > "$WORK/scbuild.log" 2>&1 || return 2
    mkdir -p "$WORK/scparser"
    java -cp "$(scala_cp)" scala.tools.nsc.Main -usejavacp -d "$WORK/scparser" \
      "$src/ScalaToXLangParser.scala" >> "$WORK/scbuild.log" 2>&1 || return 1
    touch "$WORK/scparser.built"
  fi
  echo "$(scala_cp)$WORK/scparser"
}

nim_tool() {
  # builds Nim program SRC into $WORK/NAME once (with any further nim
  # options); prints its path
  local name="$1" src="$2"; shift 2
  if [ ! -x "$WORK/$name" ]; then
    nim c --hints:off --warnings:off "$@" -o:"$WORK/$name" "$src" \
      > "$WORK/$name.build.log" 2>&1 || return 1
  fi
  echo "$WORK/$name"
}

ts_ready() {
  # the TypeScript front end's packages, installed from its lockfile once
  local src="$ROOT/src/parsers/typescript"
  command -v npm >/dev/null 2>&1 || return 2
  [ -d "$src/node_modules/tsx" ] || (cd "$src" && npm ci --no-audit --no-fund) \
    > "$WORK/tsinstall.log" 2>&1 || return 2
}

cr_parser() {
  # builds the Crystal front end once; prints its path
  if [ ! -x "$WORK/crparse" ]; then
    command -v crystal >/dev/null 2>&1 || return 2
    crystal build -o "$WORK/crparse" "$ROOT/src/parsers/crystal/crystal_to_xlang.cr" \
      > "$WORK/crbuild.log" 2>&1 || return 1
  fi
  echo "$WORK/crparse"
}

d_parser() {
  # fetches libdparse (pinned) and builds the D front end once; prints its
  # path, 2 when it cannot be had
  local src="$ROOT/src/parsers/d"
  if [ ! -x "$WORK/dparse" ]; then
    command -v ldc2 >/dev/null 2>&1 || return 2
    "$src/fetch-libdparse.sh" > "$WORK/dbuild.log" 2>&1 || return 2
    ldc2 -I"$src/libdparse/src" -of="$WORK/dparse" -od="$WORK/dobj" "$src/d_to_xlang.d" \
      $(find "$src/libdparse/src" -name '*.d') >> "$WORK/dbuild.log" 2>&1 || return 1
  fi
  echo "$WORK/dparse"
}

# --- reference output: the source run by its own language ----------------------

reference_run() {
  # runs source SRC with its own toolchain in DIR; its stdout + "exit=N" on
  # stdout. 2 when the language has no runner here, or its toolchain is absent
  local src="$1" dir="$2" name; name="$(basename "${src%.*}")"
  mkdir -p "$dir"
  local run=()
  case "$src" in
    *.go) command -v go >/dev/null 2>&1 || return 2
          go build -o "$dir/ref" "$src" > "$dir/ref.log" 2>&1 || return 1; run=("$dir/ref") ;;
    *.rs) command -v rustc >/dev/null 2>&1 || return 2
          rustc -O -o "$dir/ref" "$src" > "$dir/ref.log" 2>&1 || return 1; run=("$dir/ref") ;;
    *.java) command -v javac >/dev/null 2>&1 || return 2
          javac -d "$dir/classes" "$src" > "$dir/ref.log" 2>&1 || return 1
          # the top-level class (written at column 0) that holds `main`
          local jmain; jmain="$(awk '/^((public|final|abstract|sealed|strictfp) )*(class|interface|enum|record) [A-Za-z_]/{
                                  for (i = 1; i < NF; i++) if ($i ~ /^(class|interface|enum|record)$/) c = $(i+1)
                                  sub(/[^A-Za-z0-9_].*/, "", c)}
                                /static void main\(/{print c; exit}' "$src")"
          run=(java -cp "$dir/classes" "$jmain") ;;
    *.kt) local kl="$ROOT/src/parsers/kotlin/lib"
          ls "$kl"/kotlin-compiler-embeddable-*.jar >/dev/null 2>&1 || return 2
          local kcp; kcp="$(ls "$kl"/*.jar | tr '\n' ':')"
          java -cp "$kcp" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-reflect \
            -cp "$(ls "$kl"/kotlin-stdlib-*.jar)" -d "$dir/classes" "$src" > "$dir/ref.log" 2>&1 || return 1
          run=(java -cp "$dir/classes:$(ls "$kl"/kotlin-stdlib-*.jar)" "${name^}Kt") ;;
    *.cs) command -v dotnet >/dev/null 2>&1 || return 2
          # a console project of its own, the case its only source
          mkdir -p "$dir/proj"
          cat > "$dir/proj/ref.csproj" <<'CSPROJ'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <Nullable>disable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
  </PropertyGroup>
</Project>
CSPROJ
          cp "$src" "$dir/proj/"
          dotnet build -c Release -o "$dir/bin" "$dir/proj/ref.csproj" > "$dir/ref.log" 2>&1 || return 1
          run=(dotnet "$dir/bin/ref.dll") ;;
    *.php) command -v php >/dev/null 2>&1 || return 2; run=(php "$src") ;;
    *.py) command -v python3 >/dev/null 2>&1 || return 2; run=(python3 "$src") ;;
    *.scala) scala_parser > /dev/null; [ -f "$WORK/scparser.built" ] || return 2
          mkdir -p "$dir/classes"   # scalac does not make it
          java -cp "$(scala_cp)" scala.tools.nsc.Main -usejavacp -d "$dir/classes" "$src" \
            > "$dir/ref.log" 2>&1 || return 1
          # the object that holds `def main`
          local main; main="$(awk '/^object [A-Za-z_]/{o=$2; sub(/[^A-Za-z0-9_].*/, "", o)}
                                   /def main\(/{print o; exit}' "$src")"
          run=(java -cp "$dir/classes:$(ls "$ROOT"/src/parsers/scala/lib/scala-library-*.jar)" "$main") ;;
    *.ts) ts_ready || return 2
          run=("$ROOT/src/parsers/typescript/node_modules/.bin/tsx" "$src") ;;
    *.nim) command -v nim >/dev/null 2>&1 || return 2
          nim c --hints:off --warnings:off -o:"$dir/ref" --nimcache:"$dir/cache" "$src" \
            > "$dir/ref.log" 2>&1 || return 1; run=("$dir/ref") ;;
    *.cr) command -v crystal >/dev/null 2>&1 || return 2
          crystal build -o "$dir/ref" "$src" > "$dir/ref.log" 2>&1 || return 1; run=("$dir/ref") ;;
    *.d) command -v ldc2 >/dev/null 2>&1 || return 2
          ldc2 -of="$dir/ref" -od="$dir/obj" "$src" > "$dir/ref.log" 2>&1 || return 1; run=("$dir/ref") ;;
    *.hx) command -v haxe >/dev/null 2>&1 || return 2
          run=(haxe -cp "$(dirname "$src")" --main "$name" --interp) ;;
    *) return 2 ;;
  esac
  # into a file: a program's output may hold a NUL, which $(...) drops
  (cd "$dir" && "${run[@]}" > "$dir/ref.out" 2> "$dir/ref.err"; echo "exit=$?" >> "$dir/ref.out")
}

reference_case() {
  local src="$1" name; name="$(basename "${src%.*}")"
  echo "$name"
  reference_run "$src" "$WORK/ref/$name"; local rc=$?
  local out="$WORK/ref/$name/ref.out"
  if [ $rc -eq 2 ]; then skipped "no reference runner or toolchain"; return; fi
  if [ $rc -ne 0 ]; then bad "reference build failed"; tail -5 "$WORK/ref/$name/ref.log" | sed 's/^/       /'; return; fi
  if [ "$reference" = write ]; then
    cp "$out" "$EXPECTED/$name.out"; ok "wrote expected/$name.out"
  elif diff -u "$EXPECTED/$name.out" "$out" > "$WORK/ref/$name.diff" 2>&1; then
    ok "expected/$name.out is the reference run's"
  else
    bad "expected/$name.out differs from the reference run"; head -12 "$WORK/ref/$name.diff" | sed 's/^/       /'
  fi
}

# --- one case ------------------------------------------------------------------

to_xljs() {
  # source file -> $WORK/NAME/NAME.xljs; prints the reason on failure
  local src="$1" name="$2" dir="$WORK/$2"
  mkdir -p "$dir"
  case "$src" in
    *.xljs) cp "$src" "$dir/$name.xljs" ;;
    *.xlang) "$WORK/xlang_to_xljs" "$src" "$dir/$name.xljs" > "$dir/parse.log" 2>&1 \
               || { echo "xlang parse failed"; return 1; } ;;
    *.go) [ -n "$GO_PARSER" ] || { echo "no Go toolchain"; return 2; }
          cp "$src" "$dir/$name.go"
          "$GO_PARSER" "$dir/$name.go" > "$dir/parse.log" 2>&1 \
            || { echo "Go parse failed"; return 1; } ;;
    *.cs) command -v dotnet >/dev/null 2>&1 || { echo "no dotnet"; return 2; }
          local dll; dll="$(cs_parser)" || { echo "C# parser build failed"; return 1; }
          dotnet "$dll" "$src" > "$dir/$name.xljs" 2> "$dir/parse.log" \
            || { echo "C# parse failed"; return 1; } ;;
    *.java) command -v javac >/dev/null 2>&1 || { echo "no javac"; return 2; }
          local jcp; jcp="$(java_parser)" || { echo "Java parser build failed"; return 1; }
          cp "$src" "$dir/$name.java"
          java -cp "$jcp" JavaToXLangParser "$dir/$name.java" > "$dir/$name.xljs" \
            2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] || { echo "Java parse failed"; return 1; } ;;
    *.kt) command -v java >/dev/null 2>&1 || { echo "no java"; return 2; }
          local kcp; kcp="$(kt_parser)"; local krc=$?
          [ $krc -eq 2 ] && { echo "no Kotlin compiler jars in src/parsers/kotlin/lib"; return 2; }
          [ $krc -ne 0 ] && { echo "Kotlin parser build failed"; return 1; }
          java -cp "$kcp" transpiler.kotlin.KotlinToXLangParser "$src" > "$dir/$name.xljs" \
            2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] || { echo "Kotlin parse failed"; return 1; } ;;
    *.php) command -v php >/dev/null 2>&1 || { echo "no php"; return 2; }
          [ -d "$ROOT/src/parsers/php/vendor" ] \
            || (cd "$ROOT/src/parsers/php" && composer install -q) > "$dir/parse.log" 2>&1 \
            || { echo "no PHP parser dependencies (composer install)"; return 2; }
          php "$ROOT/src/parsers/php/php_to_xlang.php" "$src" > "$dir/$name.xljs" \
            2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] || { echo "PHP parse failed"; return 1; } ;;
    *.py) command -v python3 >/dev/null 2>&1 || { echo "no python3"; return 2; }
          python3 "$ROOT/src/parsers/python/python_to_xlang_canonical.py" "$src" \
            > "$dir/$name.xljs" 2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] \
            || { echo "Python parse failed"; return 1; } ;;
    *.scala) local scp; scp="$(scala_parser)"; local src_rc=$?
          [ $src_rc -eq 2 ] && { echo "no java, or the Scala jars could not be fetched"; return 2; }
          [ $src_rc -ne 0 ] && { echo "Scala parser build failed"; return 1; }
          java -cp "$scp" ScalaToXLangParser "$src" > "$dir/$name.xljs" 2> "$dir/parse.log" \
            && [ -s "$dir/$name.xljs" ] || { echo "Scala parse failed"; return 1; } ;;
    *.ts) ts_ready || { echo "no npm, or the TypeScript packages could not be installed"; return 2; }
          "$ROOT/src/parsers/typescript/node_modules/.bin/tsx" \
            "$ROOT/src/parsers/typescript/typescript_to_xlang.ts" "$src" > "$dir/$name.xljs" \
            2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] || { echo "TypeScript parse failed"; return 1; } ;;
    *.nim) local np; np="$(nim_tool nimparse "$ROOT/src/parsers/nim/nim_to_xlang.nim" \
                            -p:"$(dirname "$(dirname "$(command -v nim)")")")" \
            || { echo "Nim parser build failed"; return 1; }
          "$np" "$src" > "$dir/$name.xljs" 2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] \
            || { echo "Nim parse failed"; return 1; } ;;
    *.cr) local cp_; cp_="$(cr_parser)"; local crc=$?
          [ $crc -eq 2 ] && { echo "no crystal"; return 2; }
          [ $crc -ne 0 ] && { echo "Crystal front end build failed"; return 1; }
          "$cp_" "$src" > "$dir/$name.xljs" 2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] \
            || { echo "Crystal parse failed"; return 1; } ;;
    *.d) local dp; dp="$(d_parser)"; local drc=$?
          [ $drc -eq 2 ] && { echo "no ldc2, or libdparse could not be fetched"; return 2; }
          [ $drc -ne 0 ] && { echo "D front end build failed"; return 1; }
          "$dp" "$src" > "$dir/$name.xljs" 2> "$dir/parse.log" && [ -s "$dir/$name.xljs" ] \
            || { echo "D parse failed"; return 1; } ;;
    *.hx) command -v haxe >/dev/null 2>&1 || { echo "no haxe"; return 2; }
          # a typing macro: Haxe types the module, the macro writes its XLang
          (cd "$(dirname "$src")" && haxe -cp . -cp "$ROOT/src/parsers/haxe/neutral_std" -cp "$ROOT/src/parsers/haxe" --main "$name" --no-output \
             --macro "HaxeToXLang.run('$name')") > "$dir/$name.xljs" 2> "$dir/parse.log" \
            && [ -s "$dir/$name.xljs" ] || { echo "Haxe parse failed"; return 1; } ;;
    *.rs) command -v cargo >/dev/null 2>&1 || { echo "no cargo"; return 2; }
          local rsp; rsp="$(rs_parser)" || { echo "Rust parser build failed"; return 1; }
          cp "$src" "$dir/$name.rs"
          "$rsp" "$dir/$name.rs" > "$dir/parse.log" 2>&1 \
            || { echo "Rust parse failed"; return 1; } ;;
  esac
}

run_case() {
  local src="$1" name; name="$(basename "${src%.*}")"
  local dir="$WORK/$name"
  echo "$name"
  local why; why="$(to_xljs "$src" "$name")"; local rc=$?
  if [ $rc -eq 2 ]; then skipped "$name: $why"; return; fi
  if [ $rc -ne 0 ]; then bad "$name: $why"; return; fi
  if [ -n "${KEEP:-}" ]; then
    mkdir -p "$KEEP" && cp "$dir/$name.xljs" "$KEEP/" &&
      { [ ! -f "$EXPECTED/$name.out" ] || cp "$EXPECTED/$name.out" "$KEEP/"; }
  fi

  # 1. transpile; the golden is the review of any emitter change
  (cd "$dir" && "$WORK/transpiler" "$name.xljs" --target-lang:tuck --stdout) \
    > "$dir/transpile.log" 2>&1
  grep -v '^=== Processing\|^No errors\|^No infinite\|^Transpilation' \
    "$dir/transpile.log" > "$dir/$name.tuck"
  if [ $bless -eq 1 ]; then
    cp "$dir/$name.tuck" "$EXPECTED/$name.tuck"
  fi
  if diff -u "$EXPECTED/$name.tuck" "$dir/$name.tuck" > "$dir/tuck.diff" 2>&1; then
    ok "emits expected/$name.tuck"
  else
    bad "emits expected/$name.tuck"; head -40 "$dir/tuck.diff" | sed 's/^/       /'
  fi

  if [ -z "$TUCK" ]; then skipped "check, build, run"; return; fi
  # the compat modules it imports (the transpiler writes them beside a file
  # it writes; --stdout leaves that to its caller)
  cp "$ROOT"/compat_libs/tuck/*.tuck "$dir/"

  # 2. check. expected/NAME.refused, where there is one, is the first error
  # `tuck ch` gives while a gap Tuck refuses is open (GAPS.md): a ratchet
  # like .gap, GAP while the refusal is exactly that, failing once it checks.
  local refused="$EXPECTED/$name.refused"
  if (cd "$dir" && "$TUCK" ch "$name.tuck" "${STDLIB_FLAG[@]}") > "$dir/check.log" 2>&1; then
    if [ -f "$refused" ]; then
      bad "tuck ch passes, and the refusal is gone: remove expected/$name.refused"; return
    fi
    ok "tuck ch"
  else
    grep -m1 -E 'Error|error' "$dir/check.log" | sed "s|$dir/||g" > "$dir/refused"
    if [ -f "$refused" ] && [ $bless -eq 1 ]; then cp "$dir/refused" "$refused"; fi
    if [ -f "$refused" ] && diff -q "$refused" "$dir/refused" > /dev/null 2>&1; then
      gapped "tuck ch: expected/$name.refused, a known refusal"
    else
      bad "tuck ch"; grep -v 'TK-CX0' "$dir/check.log" | head -20 | sed 's/^/       /'
      [ -f "$refused" ] && echo "       (and not expected/$name.refused either)"
    fi
    return
  fi

  # 3. build
  if (cd "$dir" && "$TUCK" b "$name.tuck" "${STDLIB_FLAG[@]}") > "$dir/build.log" 2>&1 && [ -x "$dir/$name" ]; then
    ok "tuck b"
  else
    bad "tuck b"; tail -20 "$dir/build.log" | sed 's/^/       /'; return
  fi

  # 4. run: stdout and exit code; stderr (pending-stub reports) is not compared
  (cd "$dir" && "./$name" > "$dir/run.out" 2> "$dir/run.err"; echo "exit=$?" >> "$dir/run.out")
  # an expected output is the source language's run (--reference); bless
  # writes one only for a case that has none, as an .xlang or .xljs case
  if [ $bless -eq 1 ] && [ ! -f "$EXPECTED/$name.out" ]; then cp "$dir/run.out" "$EXPECTED/$name.out"; fi
  # expected/NAME.gap: what the translation prints instead, while a gap the
  # file names is open (a Tuck limit, a library call not mapped yet). It is a
  # ratchet: the run passes as a GAP only while it prints exactly that, and
  # fails once it prints the reference, so the gap file is removed then.
  local gap="$EXPECTED/$name.gap"
  if diff -u "$EXPECTED/$name.out" "$dir/run.out" > "$dir/run.diff" 2>&1; then
    if [ -f "$gap" ]; then
      bad "runs: expected/$name.out, and the gap is closed: remove expected/$name.gap"
    else
      ok "runs: expected/$name.out"
    fi
  elif [ -f "$gap" ] && [ $bless -eq 1 ]; then
    cp "$dir/run.out" "$gap"; gapped "runs: expected/$name.gap rewritten (review its diff)"
  elif [ -f "$gap" ] && diff -q "$gap" "$dir/run.out" > /dev/null 2>&1; then
    gapped "runs: expected/$name.gap, a known gap (expected/$name.out is the source's)"
  else
    bad "runs: expected/$name.out"; head -20 "$dir/run.diff" | sed 's/^/       /'
    [ -f "$gap" ] && echo "       (and not expected/$name.gap either)"
  fi
}

nim_case() {
  # The same case through the Nim backend (`--target-lang:nim`, the
  # transpiler's default target): its Nim built against src/runtime (the
  # language compat modules), run, and compared with the source's output.
  # expected/nim.known lists the cases the Nim backend still fails, each with
  # the stage it fails at (`translate`, `build` or `run`): a ratchet. A case
  # failing elsewhere is a failure, and one that passes fails until its line
  # is taken out, so the list only shrinks (--nim --bless rewrites it).
  local src="$1" name; name="$(basename "${src%.*}")"
  local dir="$WORK/$name"
  echo "$name (nim)"
  local why; why="$(to_xljs "$src" "$name")"; local rc=$?
  if [ $rc -eq 2 ]; then skipped "$name: $why"; return; fi
  if [ $rc -ne 0 ]; then bad "$name: $why"; return; fi
  local known=""; [ -f "$EXPECTED/nim.known" ] && known="$(awk -v n="$name" '$1 == n {print $2}' "$EXPECTED/nim.known")"
  local stage=""
  rm -rf "$dir/nimout"
  (cd "$dir" && "$WORK/transpiler" "$name.xljs" --target-lang:nim --out:"$dir/nimout") \
    > "$dir/transpile.log" 2>&1
  if [ -f "$dir/nimout/$name.nim" ] && ! grep -q '^ERROR in' "$dir/transpile.log"; then
    cp "$dir/nimout/$name.nim" "$dir/$name.nim"
  else
    stage="translate"
  fi
  if [ -n "$stage" ]; then :
  elif (cd "$dir" && nim c --hints:off --warnings:off -p:"$ROOT/src/runtime" -p:"$ROOT/compat_libs" \
        -o:"$dir/$name.bin" "$name.nim") > "$dir/nimbuild.log" 2>&1; then
    (cd "$dir" && "./$name.bin" > "$dir/nimrun.out" 2> "$dir/nimrun.err"; echo "exit=$?" >> "$dir/nimrun.out")
    if diff -u "$EXPECTED/$name.out" "$dir/nimrun.out" > "$dir/nimrun.diff" 2>&1; then
      stage=""
    else
      stage="run"
    fi
  else
    stage="build"
  fi
  if [ $bless -eq 1 ]; then
    touch "$EXPECTED/nim.known"
    awk -v n="$name" '$1 != n' "$EXPECTED/nim.known" > "$EXPECTED/nim.known.new"
    [ -n "$stage" ] && echo "$name $stage" >> "$EXPECTED/nim.known.new"
    sort "$EXPECTED/nim.known.new" > "$EXPECTED/nim.known"; rm -f "$EXPECTED/nim.known.new"
    known="$stage"
  fi
  if [ -z "$stage" ]; then
    if [ -n "$known" ]; then bad "nim: builds and runs as the source does: take $name out of expected/nim.known"
    else ok "nim: builds, runs: expected/$name.out"; fi
  elif [ "$stage" = "$known" ]; then
    gapped "nim: fails at $stage, as expected/nim.known says"
    # what it fails on now, to see the work move within a stage
    case "$stage" in
      build) grep -m1 'Error' "$dir/nimbuild.log" | sed "s|$dir/||; s/^/       /" ;;
      translate) grep -m1 'Unsupported\|ERROR:' "$dir/transpile.log" | sed 's/^/       /' ;;
      run) grep -m2 '^[-+][^-+]' "$dir/nimrun.diff" | sed 's/^/       /' ;;
    esac
  else
    bad "nim: fails at $stage"
    if [ "$stage" = build ]; then grep -m3 'Error' "$dir/nimbuild.log" | sed "s|$dir/||; s/^/       /"
    elif [ "$stage" = translate ]; then grep -m2 'Unsupported\|ERROR\|Error' "$dir/transpile.log" | sed 's/^/       /'
    else head -12 "$dir/nimrun.diff" | sed 's/^/       /'; fi
  fi
}

# --- directory mode: the front ends' shared command line -------------------------

dir_parser() {
  # sets CMD to the front end for extension $1, to be run as CMD DIR OUTDIR;
  # 2 when its toolchain is absent, 1 when it does not build
  CMD=()
  case "$1" in
    go) [ -n "$GO_PARSER" ] || return 2; CMD=("$GO_PARSER") ;;
    rs) command -v cargo >/dev/null 2>&1 || return 2
        local rsp; rsp="$(rs_parser)" || return 1; CMD=("$rsp") ;;
    cs) command -v dotnet >/dev/null 2>&1 || return 2
        local dll; dll="$(cs_parser)" || return 1; CMD=(dotnet "$dll") ;;
    java) command -v javac >/dev/null 2>&1 || return 2
        local jcp; jcp="$(java_parser)" || return 1; CMD=(java -cp "$jcp" JavaToXLangParser) ;;
    kt) command -v java >/dev/null 2>&1 || return 2
        local kcp; kcp="$(kt_parser)" || return $?
        CMD=(java -cp "$kcp" transpiler.kotlin.KotlinToXLangParser) ;;
    php) command -v php >/dev/null 2>&1 || return 2
        [ -d "$ROOT/src/parsers/php/vendor" ] || return 2
        CMD=(php "$ROOT/src/parsers/php/php_to_xlang.php") ;;
    py) command -v python3 >/dev/null 2>&1 || return 2
        CMD=(python3 "$ROOT/src/parsers/python/python_to_xlang_canonical.py") ;;
    scala) local scp; scp="$(scala_parser)" || return $?; CMD=(java -cp "$scp" ScalaToXLangParser) ;;
    ts) ts_ready || return 2
        CMD=("$ROOT/src/parsers/typescript/node_modules/.bin/tsx"
             "$ROOT/src/parsers/typescript/typescript_to_xlang.ts") ;;
    nim) local np; np="$(nim_tool nimparse "$ROOT/src/parsers/nim/nim_to_xlang.nim" \
                         -p:"$(dirname "$(dirname "$(command -v nim)")")")" || return 1
        CMD=("$np") ;;
    cr) local cp_; cp_="$(cr_parser)" || return $?; CMD=("$cp_") ;;
    d) local dp; dp="$(d_parser)" || return $?; CMD=("$dp") ;;
    hx) command -v haxe >/dev/null 2>&1 || return 2
        CMD=(bash "$ROOT/src/parsers/haxe/haxe_to_xlang.sh") ;;
    *) return 2 ;;
  esac
}

broken_source() {
  # a file in language $1 that does not parse
  case "$1" in
    py) printf 'def broken(:\n    return\n' ;;
    php) printf '<?php\nfunction broken( {\n' ;;
    nim) printf 'proc broken(x: int) =\n  let = )\n' ;;
    cr) printf 'def broken(\n  x = )\nend\n' ;;
    go) printf 'package broken\n\nfunc broken( {\n' ;;
    d) printf 'void broken( {\n' ;;
    hx) printf 'class Broken {\n  static function f( {\n}\n' ;;
    *) printf 'class Broken {\n  void broken( {\n' ;;
  esac
}

dir_case() {
  # the directory-mode contract, for the front end of extension $1
  local ext="$1" t="$WORK/dirs/$1"
  echo "directory mode: .$ext"
  dir_parser "$ext"; local rc=$?
  [ $rc -eq 2 ] && { skipped "no toolchain for .$ext"; return; }
  [ $rc -ne 0 ] && { bad "the .$ext front end does not build"; return; }
  rm -rf "$t"; mkdir -p "$t/src/a/b" "$t/src/node_modules/m" "$t/src/.hidden" "$t/out"
  local one two
  if [ "$ext" = hx ]; then
    # Haxe reads a tree as a class path: a module's package is its directory
    one="One.hx"; two="Two.hx"
    printf 'package a;\nclass One {\n  public static function f():Int return 1;\n}\n' > "$t/src/a/One.hx"
    printf 'package a.b;\nclass Two {\n  public static function g():Int return a.One.f() + 1;\n}\n' \
      > "$t/src/a/b/Two.hx"
  else
    local cs=("$CASES"/*."$ext")
    one="$(basename "${cs[0]}")"; two="$(basename "${cs[1]}")"
    cp "${cs[0]}" "$t/src/a/"; cp "${cs[1]}" "$t/src/a/b/"
  fi
  cp "$t/src/a/$one" "$t/src/node_modules/m/"; cp "$t/src/a/$one" "$t/src/.hidden/"
  broken_source "$ext" > "$t/src/Broken.$ext"
  "${CMD[@]}" "$t/src" "$t/out" > "$t/stdout" 2> "$t/stderr"; rc=$?
  local x1="$t/out/a/${one%.*}.xljs" x2="$t/out/a/b/${two%.*}.xljs"
  if [ -s "$x1" ] && [ -s "$x2" ] && python3 -c 'import json,sys; [json.load(open(f)) for f in sys.argv[1:]]' "$x1" "$x2" 2>/dev/null; then
    ok "converts a/$one and a/b/$two to XLang beside their paths"
  else
    bad "converts a/$one and a/b/$two"; tail -5 "$t/stderr" | sed 's/^/       /'
  fi
  if [ ! -e "$t/out/Broken.xljs" ] && grep -q "^FAIL Broken\.$ext: ." "$t/stderr"; then
    ok "logs the file that does not parse, and writes nothing for it"
  else
    bad "logs Broken.$ext as FAIL, with a reason, and writes no Broken.xljs"; tail -5 "$t/stderr" | sed 's/^/       /'
  fi
  if [ -z "$(find "$t/out" -path '*node_modules*' -o -path '*/.hidden*' | head -1)" ]; then
    ok "enters neither node_modules nor a hidden directory"
  else
    bad "entered node_modules or .hidden"
  fi
  local summary; summary="$(grep -E '^[0-9]+ files: ' "$t/stderr" | tail -1)"
  if [ "$summary" = "3 files: 2 converted, 1 failed" ] && grep -q "^  Broken\.$ext: " "$t/stderr" \
     && [ $rc -eq 1 ] && [ ! -s "$t/stdout" ]; then
    ok "ends with the count and the failure, exits 1, prints nothing on stdout"
  else
    bad "ends with \"3 files: 2 converted, 1 failed\" and the failure, exit 1, empty stdout"
    echo "       got: ${summary:-no count} (exit $rc, stdout $(wc -c < "$t/stdout") bytes)"
  fi
}

# --- Tuck defects: does each still reproduce? ------------------------------------

defect_case() {
  # a file NAME.tuck, or a directory NAME/ whose main.tuck imports its other
  # modules
  local src="$1" name; name="$(basename "${src%.tuck}")"
  local d="$WORK/defects/$name"; mkdir -p "$d"
  if [ -d "$src" ]; then
    cp "$src"/*.tuck "$d/"; cp "$d/main.tuck" "$d/$name.tuck"; src="$src/main.tuck"
  else
    cp "$src" "$d/"
  fi
  local how; how="$(sed -n 's/^# reproduces: //p' "$src")"
  # `# backend: odin` (or dlang): the one backend the defect shows on
  local backend; backend="$(sed -n 's/^# backend: //p' "$src")"
  local bflags=() bin="$name"
  case "$backend" in
    odin) bflags=(--odin); bin="${name}_odin" ;;
    dlang) bflags=(--dlang); bin="${name}_d" ;;
  esac
  local shows=0 got
  if ! (cd "$d" && "$TUCK" ch "$name.tuck" "${STDLIB_FLAG[@]}") > "$d/ch.log" 2>&1; then
    if grep -q 'unhandled exception\|AssertionDefect' "$d/ch.log"; then got=check-crash; else got=check-refuses; fi
  elif ! (cd "$d" && "$TUCK" b "$name.tuck" "${bflags[@]}" "${STDLIB_FLAG[@]}") > "$d/b.log" 2>&1 || [ ! -x "$d/$bin" ]; then
    got=check-accepts-build-fails
  elif ! (cd "$d" && "./$bin") > "$d/run.log" 2>&1 && grep -q 'SIGSEGV\|Segmentation' "$d/run.log"; then
    got=run-crashes
  elif grep -q 'Defect\|overflow' "$d/run.log"; then
    got=run-traps
  else
    got=works
  fi
  [ "$got" = "$how" ] && shows=1
  if [ $shows -eq 1 ]; then
    defect "$name: $how"
  else
    bad "$name: expected $how, got $got; if Tuck fixed it, update GAPS.md part 2 and remove the file"
  fi
}

if [ $defects -eq 1 ]; then
  [ -n "$TUCK" ] || { echo "no Tuck compiler"; exit 1; }
  echo
  ndefects=0
  defect() { echo -e "  ${YELLOW}DEFECT${NC} $1"; ndefects=$((ndefects + 1)); }
  for src in "$HERE"/defects/*.tuck "$HERE"/defects/*/; do
    src="${src%/}"; [ -e "$src" ] || continue
    name="$(basename "${src%.tuck}")"
    if [ ${#names[@]} -gt 0 ] && [[ ! " ${names[*]} " =~ " $name " ]]; then continue; fi
    defect_case "$src"
  done
  echo
  echo "Tuck defects still reproducing: $ndefects; failed $fail"
  [ $fail -eq 0 ]
  exit
fi

if [ $dirs -eq 1 ]; then
  echo
  for ext in go rs cs java kt php py scala ts nim cr hx d; do
    if [ ${#names[@]} -gt 0 ] && [[ ! " ${names[*]} " =~ " $ext " ]]; then continue; fi
    dir_case "$ext"
  done
  echo
  echo "passed $pass, failed $fail, skipped $skip"
  [ $fail -eq 0 ]
  exit
fi

# --- projects: a directory translated as modules that import each other ----------

project_case() {
  # tests/tuck/projects/NAME/: src/ (the sources), run (how they run in their
  # own language), expected.out (what that printed: --reference writes it).
  # The front end converts src/ in directory mode, the transpiler translates
  # the result with --project, every module checks, and the one holding
  # `fn main` builds and runs.
  local p="$1" name; name="$(basename "$p")"
  local d="$WORK/projects/$name"; mkdir -p "$d/xljs" "$d/out"
  echo "$name (project)"
  local first; first="$(find "$p/src" -type f | sort | head -1)"
  local ext="${first##*.}"
  if [ -n "$reference" ]; then
    local out; out="$( (cd "$p/src" && OUT="$d/ref" bash "$p/run") 2>"$d/ref.err")"; local rc=$?
    printf '%s\nexit=%s\n' "$out" "$rc" > "$d/ref.out"
    if [ "$reference" = write ]; then cp "$d/ref.out" "$p/expected.out"; ok "wrote $name/expected.out"
    elif diff -q "$d/ref.out" "$p/expected.out" > /dev/null; then ok "reference: $name/expected.out"
    else bad "reference: $name/expected.out differs"; fi
    return
  fi
  dir_parser "$ext"; local rc=$?
  [ $rc -eq 2 ] && { skipped "$name: no toolchain for .$ext"; return; }
  [ $rc -ne 0 ] && { bad "$name: the .$ext front end does not build"; return; }
  if "${CMD[@]}" "$p/src" "$d/xljs" > /dev/null 2> "$d/parse.log"; then ok "parses (directory mode)"
  else bad "parses (directory mode)"; tail -5 "$d/parse.log" | sed 's/^/       /'; return; fi
  if "$WORK/transpiler" "$d/xljs" --target-lang:tuck --project --out:"$d/out" > "$d/transpile.log" 2>&1
  then ok "translates as a project ($(ls "$d/out" | grep -v -c 'compat\|xlcore') modules)"
  else bad "translates as a project"; grep ERROR "$d/transpile.log" | head -5 | sed 's/^/       /'; return; fi
  [ -n "$TUCK" ] || { skipped "check, build, run"; return; }
  local failed=0 m main=""
  for m in "$d"/out/*.tuck; do
    case "$(basename "$m")" in *compat.tuck|xlcore.tuck) continue ;; esac
    grep -q '^fn main(' "$m" && main="$m"
    if ! (cd "$d/out" && "$TUCK" ch "$(basename "$m")" "${STDLIB_FLAG[@]}") > "$d/check.log" 2>&1; then
      failed=1; bad "tuck ch $(basename "$m")"; head -5 "$d/check.log" | sed 's/^/       /'
    fi
  done
  [ $failed -eq 0 ] && ok "tuck ch: every module"
  [ -n "$main" ] || { bad "no module holds fn main"; return; }
  local mn; mn="$(basename "${main%.tuck}")"
  if (cd "$d/out" && "$TUCK" b "$mn.tuck" "${STDLIB_FLAG[@]}") > "$d/build.log" 2>&1 && [ -x "$d/out/$mn" ]; then ok "tuck b"
  else bad "tuck b"; tail -10 "$d/build.log" | sed 's/^/       /'; return; fi
  (cd "$d/out" && "./$mn" > "$d/run.out" 2> "$d/run.err"; echo "exit=$?" >> "$d/run.out")
  if diff -u "$p/expected.out" "$d/run.out" > "$d/run.diff"; then ok "runs: $name/expected.out"
  else bad "runs: $name/expected.out"; head -20 "$d/run.diff" | sed 's/^/       /'; fi
}

# --- all cases -----------------------------------------------------------------

echo
for src in "$CASES"/*.xlang "$CASES"/*.go "$CASES"/*.cs "$CASES"/*.rs "$CASES"/*.java \
           "$CASES"/*.kt "$CASES"/*.php "$CASES"/*.py "$CASES"/*.scala "$CASES"/*.ts \
           "$CASES"/*.nim "$CASES"/*.cr "$CASES"/*.d "$CASES"/*.hx "$CASES"/*.xljs; do
  [ -e "$src" ] || continue
  name="$(basename "${src%.*}")"
  if [ ${#names[@]} -gt 0 ] && [[ ! " ${names[*]} " =~ " $name " ]]; then continue; fi
  if [ -n "$reference" ]; then reference_case "$src"
  elif [ $nimmode -eq 1 ]; then nim_case "$src"
  else run_case "$src"; fi
done
for p in "$HERE"/projects/*/; do
  [ $nimmode -eq 1 ] && break   # project mode is the Tuck backend's
  p="${p%/}"; [ -d "$p" ] || continue
  name="$(basename "$p")"
  if [ ${#names[@]} -gt 0 ] && [[ ! " ${names[*]} " =~ " $name " ]]; then continue; fi
  project_case "$p"
done

echo
echo "passed $pass, failed $fail, skipped $skip, known gaps $gaps"
[ $fail -eq 0 ]
