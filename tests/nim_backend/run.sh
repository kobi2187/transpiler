#!/bin/bash
# The Nim backend (the transpiler's default target) on small cases: each
# NAME.go is parsed, transpiled to Nim, and the Nim checked against
# NAME.expect (`+ text` must appear, `- text` must not, `N text` must
# appear N times). For the shared transform passes, which the Tuck harness
# (tests/tuck/run.sh) does not run.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/nim-backend.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
(cd "$ROOT" && nim c --hints:off --warnings:off -o:"$WORK/transpiler" main.nim) > "$WORK/build.log" 2>&1 \
  || { cat "$WORK/build.log"; exit 1; }
command -v go >/dev/null 2>&1 || { echo "SKIP: no go"; exit 0; }
(cd "$ROOT/src/parsers/go" && go build -o "$WORK/goparse" go_to_xlang.go) || exit 1
pass=0; fail=0
for src in "$HERE"/*.go; do
  name="$(basename "${src%.go}")"; d="$WORK/$name"; mkdir -p "$d"; cp "$src" "$d/"
  (cd "$d" && "$WORK/goparse" "$name.go" > /dev/null && "$WORK/transpiler" "$name.xljs" > transpile.log 2>&1)
  out="$d/transpiler_output/$name.nim"
  [ -f "$out" ] || { echo "FAIL $name: no Nim written"; fail=$((fail + 1)); continue; }
  text="$(cat "$out")"
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    op="${line%% *}"; want="$(printf '%b' "${line#* }")"
    n="$(grep -oF -- "$want" "$out" | wc -l)"
    case "$op" in
      +) [[ "$text" == *"$want"* ]] && ok=1 || ok=0 ;;
      -) [[ "$text" == *"$want"* ]] && ok=0 || ok=1 ;;
      *) [ "$n" -eq "$op" ] && ok=1 || ok=0 ;;
    esac
    if [ $ok -eq 1 ]; then pass=$((pass + 1)); else
      echo "FAIL $name: $line"; fail=$((fail + 1)); fi
  done < "$HERE/$name.expect"
done
echo "passed $pass, failed $fail"
[ $fail -eq 0 ]
