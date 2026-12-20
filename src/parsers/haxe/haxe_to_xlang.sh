#!/bin/bash
# Haxe source -> XLang, with the command line every front end shares
# (src/parsers/README.md):
#
#   haxe_to_xlang.sh FILE.hx           its XLang on stdout
#   haxe_to_xlang.sh DIR [OUTDIR]      every module under DIR, to OUTDIR/REL.xljs
#
# The front end is a typing macro (HaxeToXLang.hx): Haxe types a program, and
# the macro converts the typed modules. DIR is the class path root, so a
# module's package is its directory (a/b/C.hx is a.b.C). Every module is
# typed in one pass, so a type from another module resolves. Haxe stops at a
# program's first type error, so when that pass fails the error is reported
# and the modules are converted one at a time: a module that does not type
# fails alone. Extra haxe options (a library: `-lib format`, `-D name`) go in
# HAXE_FLAGS.
#
# Haxe's own std is read through neutral_std/ first: externs for Bytes, the
# maps, Std and FPHelper (their Tuck is haxecompat's), and haxe.io's readers
# and writers written over Bytes' API, so that the program's target (HAXE_FLAGS,
# e.g. `--js x.js`) does not inline its own internals. In DIR mode the std
# modules the program reaches are converted under OUTDIR/std/ (HAXE_STD=0: not).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKIPPED='node_modules|vendor|target|build|obj|bin|out|__pycache__'
read -r -a FLAGS <<< "${HAXE_FLAGS:-}"

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "Usage: haxe_to_xlang.sh FILE.hx | DIR [OUTDIR]" >&2; exit 2
fi
command -v haxe >/dev/null 2>&1 || { echo "haxe_to_xlang.sh: no haxe on PATH" >&2; exit 2; }

if [ -f "$1" ]; then
  # one file: its class path root is its directory less its package
  dir="$(cd "$(dirname "$1")" && pwd)"; name="$(basename "$1" .hx)"
  pkg="$(sed -n 's/^[[:space:]]*package[[:space:]]\{1,\}\([A-Za-z0-9_.]*\)[[:space:]]*;.*/\1/p' "$1" | head -1)"
  root="$dir"; module="$name"
  if [ -n "$pkg" ]; then
    root="${dir%/"${pkg//.//}"}"; module="$pkg.$name"
  fi
  err="$(mktemp)"; trap 'rm -f "$err"' EXIT
  (cd "$root" && haxe "${FLAGS[@]}" -cp . -cp "$HERE/neutral_std" -cp "$HERE" --no-output "$module" \
     --macro "HaxeToXLang.run('$module')") 2> "$err"
  rc=$?
  [ $rc -eq 0 ] || { echo "$1: $(grep -m1 . "$err")" >&2; exit 1; }
  exit 0
fi
[ -d "$1" ] || { echo "$1: no such file or directory" >&2; exit 2; }

root="$(cd "$1" && pwd)"
out="${2:-$1}"; mkdir -p "$out"; out="$(cd "$out" && pwd)"
# every module under the root, outside hidden and skipped directories
mapfile -t rels < <(cd "$root" && find . -name '.?*' -prune -o -type d -regextype posix-extended \
                      -regex ".*/($SKIPPED)" -prune -o -type f -name '*.hx' -print \
                    | sed 's|^\./||' | LC_ALL=C sort)
module_of() { local m="${1%.hx}"; echo "${m//\//.}"; }
modules=(); for r in "${rels[@]}"; do modules+=("$(module_of "$r")"); done

# the std modules the program reaches (haxe.io's readers and writers, Int64...)
# are converted beside it, under std/; HAXE_STD=0 leaves them out
WITH_STD=true; [ "${HAXE_STD:-1}" = 0 ] && WITH_STD=false
log="$(mktemp)"; trap 'rm -f "$log"' EXIT
# one pass over every module
(cd "$root" && haxe "${FLAGS[@]}" -cp . -cp "$HERE/neutral_std" -cp "$HERE" --no-output "${modules[@]}" \
   --macro "HaxeToXLang.runAll('$out', '$root', null, $WITH_STD)") 2> "$log"
if grep -qE '^[0-9]+ files: ' "$log"; then
  cat "$log" >&2
  grep -qE '^[0-9]+ files: [0-9]+ converted, 0 failed$' "$log"; exit $?
fi
echo "typing every module at once failed ($(grep -m1 . "$log")); converting them one at a time" >&2

failures=()
for i in "${!rels[@]}"; do
  rel="${rels[$i]}"
  (cd "$root" && haxe "${FLAGS[@]}" -cp . -cp "$HERE/neutral_std" -cp "$HERE" --no-output "${modules[$i]}" \
     --macro "HaxeToXLang.runAll('$out', '$root', '$rel')") 2> "$log"
  if grep -qE '^1 files: 1 converted, 0 failed$' "$log"; then continue; fi
  # the macro's own FAIL line, else the first thing Haxe said (a type error)
  why="$(sed -n 's/^FAIL [^:]*: //p' "$log" | head -1)"
  [ -n "$why" ] || why="$(grep -m1 . "$log")"
  failures+=("$rel: ${why:-haxe failed}")
  echo "FAIL ${failures[-1]}" >&2
done
n=${#rels[@]}; f=${#failures[@]}
echo "$n files: $((n - f)) converted, $f failed" >&2
for m in "${failures[@]}"; do echo "  $m" >&2; done
[ "$f" -eq 0 ]
