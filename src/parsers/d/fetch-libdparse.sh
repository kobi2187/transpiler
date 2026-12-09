#!/bin/bash
# Fetch libdparse, the D parser the D front end reads D with, into
# libdparse/ (ignored), at a pinned release. No dub needed: the front end
# is built with `ldc2 -i`, which compiles the modules it imports.
#
# Usage: src/parsers/d/fetch-libdparse.sh
set -eu
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION=v0.25.1
[ -f "$HERE/libdparse/.version" ] && [ "$(cat "$HERE/libdparse/.version")" = "$VERSION" ] && exit 0
rm -rf "$HERE/libdparse"
git -c advice.detachedHead=false clone -q --depth 1 --branch "$VERSION" https://github.com/dlang-community/libdparse "$HERE/libdparse"
rm -rf "$HERE/libdparse/.git"
echo "$VERSION" > "$HERE/libdparse/.version"
