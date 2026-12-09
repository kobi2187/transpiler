#!/bin/bash
# Run the four reporters, in pipeline order, over a corpus of .xljs files.
#
#   reporters/report.sh [--target-lang:nim|tuck] [--run] CORPUS_DIR [OUT_DIR]
#
# CORPUS_DIR holds NAME.xljs files (any depth), and for a Tuck run with
# --run, the expected NAME.out beside each (stdout, optionally ending in
# `exit=N`, as tests/tuck/run.sh writes them; `KEEP=DIR tests/tuck/run.sh`
# makes such a corpus from the harness cases). Reports go to OUT_DIR
# (default: ./report):
#
#   1. validate.txt   validate_xljs: does each file load (schema, required nodes)
#   2. transform.txt  transform_reporter: source-specific kinds the target's
#                     passes leave behind (for Tuck, less those its emitter takes)
#   3. transpile.txt  transpile_reporter: does the transpiler finish, and (Tuck)
#                     what the generated files say they could not translate
#   4. compile.txt    compile_reporter: does the output check (`nim check` /
#                     `tuck ch`); with --run (Tuck) build, run and compare
#
# Needs nim on PATH; for Tuck, the Tuck compiler as $TUCK or `tuck` on PATH
# or ../tuck/tuck.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
target=nim; run=""; args=()
for a in "$@"; do
  case "$a" in
    --target-lang:*) target="${a#--target-lang:}" ;;
    --run) run="--run" ;;
    *) args+=("$a") ;;
  esac
done
[ ${#args[@]} -ge 1 ] || { sed -n '2,20p' "$0"; exit 1; }
CORPUS="$(cd "${args[0]}" && pwd)"
OUT="$(mkdir -p "${args[1]:-report}" && cd "${args[1]:-report}" && pwd)"
BIN="$OUT/bin"; GEN="$OUT/generated"
mkdir -p "$BIN"; rm -rf "$GEN"; mkdir -p "$GEN"

echo "building the transpiler and the reporters..."
(cd "$ROOT" && nim c --hints:off --warnings:off -o:"$BIN/transpiler" main.nim) > "$OUT/build.log" 2>&1 \
  || { cat "$OUT/build.log"; exit 1; }
for r in validate_xljs transform_reporter transpile_reporter compile_reporter; do
  (cd "$ROOT" && nim c --hints:off --warnings:off -o:"$BIN/$r" "reporters/$r.nim") >> "$OUT/build.log" 2>&1 \
    || { cat "$OUT/build.log"; exit 1; }
done

summary() { grep -m3 -E "^ *(Total files|Successful|Failed|Errors): " "$1" | sed 's/^ *//;s/^/     /'; }

echo "1. validate_xljs";  "$BIN/validate_xljs" "$CORPUS" > "$OUT/validate.txt" 2>&1; summary "$OUT/validate.txt"
echo "2. transform_reporter"
(cd "$OUT" && "$BIN/transform_reporter" --target-lang:"$target" "$CORPUS" 2>/dev/null | tr '\r' '\n' \
  | grep -v '^Processing' > "$OUT/transform.txt"; rm -f transform_validation_report.txt)
summary "$OUT/transform.txt"
echo "3. transpile_reporter"
"$BIN/transpile_reporter" "$CORPUS" --transpiler "$BIN/transpiler" --target-lang "$target" \
  --out "$GEN" -o "$OUT/transpile.txt" > /dev/null 2>&1
summary "$OUT/transpile.txt"
echo "4. compile_reporter"
if [ "$target" = tuck ]; then
  TUCK="${TUCK:-$(command -v tuck || echo "$ROOT/../tuck/tuck")}"
  expects=(); while IFS= read -r d; do expects+=(--expect "$d"); done \
    < <(find "$CORPUS" -name '*.out' -printf '%h\n' | sort -u)
  "$BIN/compile_reporter" "$GEN" --lang tuck --tuck "$TUCK" $run "${expects[@]}" \
    -o "$OUT/compile.txt" > /dev/null 2>&1
else
  "$BIN/compile_reporter" "$GEN" -o "$OUT/compile.txt" > /dev/null 2>&1
fi
summary "$OUT/compile.txt"
echo "reports in $OUT"
