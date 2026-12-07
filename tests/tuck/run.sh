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
# Usage: tests/tuck/run.sh [--bless] [NAME...]

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CASES="$HERE/cases"
EXPECTED="$HERE/expected"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/tuck-e2e.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

bless=0
names=()
for a in "$@"; do
  case "$a" in
    --bless) bless=1 ;;
    *) names+=("$a") ;;
  esac
done

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
pass=0; fail=0; skip=0
ok()   { echo -e "  ${GREEN}ok${NC}   $1"; pass=$((pass + 1)); }
bad()  { echo -e "  ${RED}FAIL${NC} $1"; fail=$((fail + 1)); }
skipped() { echo -e "  ${YELLOW}SKIP${NC} $1"; skip=$((skip + 1)); }

# --- tools -------------------------------------------------------------------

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

  # 2. check
  if (cd "$dir" && "$TUCK" ch "$name.tuck") > "$dir/check.log" 2>&1; then
    ok "tuck ch"
  else
    bad "tuck ch"; grep -v 'TK-CX0' "$dir/check.log" | head -20 | sed 's/^/       /'; return
  fi

  # 3. build
  if (cd "$dir" && "$TUCK" b "$name.tuck") > "$dir/build.log" 2>&1 && [ -x "$dir/$name" ]; then
    ok "tuck b"
  else
    bad "tuck b"; tail -20 "$dir/build.log" | sed 's/^/       /'; return
  fi

  # 4. run: stdout and exit code; stderr (pending-stub reports) is not compared
  (cd "$dir" && "./$name" > "$dir/run.out" 2> "$dir/run.err"; echo "exit=$?" >> "$dir/run.out")
  if [ $bless -eq 1 ]; then cp "$dir/run.out" "$EXPECTED/$name.out"; fi
  if diff -u "$EXPECTED/$name.out" "$dir/run.out" > "$dir/run.diff" 2>&1; then
    ok "runs: expected/$name.out"
  else
    bad "runs: expected/$name.out"; head -20 "$dir/run.diff" | sed 's/^/       /'
  fi
}

# --- all cases -----------------------------------------------------------------

echo
for src in "$CASES"/*.xlang "$CASES"/*.go "$CASES"/*.cs "$CASES"/*.rs "$CASES"/*.java "$CASES"/*.kt "$CASES"/*.php "$CASES"/*.py "$CASES"/*.xljs; do
  [ -e "$src" ] || continue
  name="$(basename "${src%.*}")"
  if [ ${#names[@]} -gt 0 ] && [[ ! " ${names[*]} " =~ " $name " ]]; then continue; fi
  run_case "$src"
done

echo
echo "passed $pass, failed $fail, skipped $skip"
[ $fail -eq 0 ]
