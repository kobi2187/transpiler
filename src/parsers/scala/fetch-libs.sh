#!/bin/bash
# Fetch the Scala parser's jars into lib/ (ignored): the Scala 2.13 compiler,
# which builds the parser and compiles a test case for its reference output,
# and scalameta, which the parser reads Scala with. No sbt needed.
#
# Usage: src/parsers/scala/fetch-libs.sh [LIB_DIR]
set -eu
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="${1:-$HERE/lib}"
REPO="https://repo1.maven.org/maven2"
mkdir -p "$LIB"

# group/artifact/version, as Maven Central lays them out
JARS=(
  org/scala-lang/scala-library/2.13.12
  org/scala-lang/scala-compiler/2.13.12
  org/scala-lang/scala-reflect/2.13.12
  org/scala-lang/scalap/2.13.12
  org/scalameta/scalameta_2.13/4.8.15
  org/scalameta/parsers_2.13/4.8.15
  org/scalameta/trees_2.13/4.8.15
  org/scalameta/common_2.13/4.8.15
  com/thesamet/scalapb/scalapb-runtime_2.13/0.11.13
  com/thesamet/scalapb/lenses_2.13/0.11.13
  com/google/protobuf/protobuf-java/3.19.6
  com/lihaoyi/sourcecode_2.13/0.3.1
  org/scala-lang/modules/scala-collection-compat_2.13/2.9.0
  io/github/java-diff-utils/java-diff-utils/4.12
  org/jline/jline/3.22.0
  net/java/dev/jna/jna/5.13.0
)

for gav in "${JARS[@]}"; do
  version="${gav##*/}"
  rest="${gav%/*}"
  artifact="${rest##*/}"
  jar="$artifact-$version.jar"
  [ -s "$LIB/$jar" ] && continue
  # Maven Central answers 429 to a burst: retry with backoff
  for wait in 2 4 8 16 0; do
    curl -fsSL -o "$LIB/$jar.part" "$REPO/$gav/$jar" && break
    [ "$wait" -eq 0 ] && { echo "could not fetch $jar" >&2; exit 1; }
    sleep "$wait"
  done
  mv "$LIB/$jar.part" "$LIB/$jar"
done
