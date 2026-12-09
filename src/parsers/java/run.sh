#!/bin/bash

# Java to XLang Parser Run Script

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    echo "Usage: $0 FILE.java | DIR [OUTDIR]   (src/parsers/README.md)" >&2
    exit 2
fi

# the paths as given, made absolute before leaving the caller's directory
ARGS=()
for a in "$@"; do ARGS+=("$(realpath -m "$a")"); done
cd "$SCRIPT_DIR"

# Build classpath
JAVAPARSER_VERSION="3.25.7"
JACKSON_VERSION="2.16.0"
LIB_DIR="lib"

CLASSPATH=".:$LIB_DIR/javaparser-core-${JAVAPARSER_VERSION}.jar"
CLASSPATH="$CLASSPATH:$LIB_DIR/jackson-databind-${JACKSON_VERSION}.jar"
CLASSPATH="$CLASSPATH:$LIB_DIR/jackson-core-${JACKSON_VERSION}.jar"
CLASSPATH="$CLASSPATH:$LIB_DIR/jackson-annotations-${JACKSON_VERSION}.jar"

# Check if compiled
if [ ! -f "JavaToXLangParser.class" ] || [ JavaToXLangParser.java -nt JavaToXLangParser.class ]; then
    echo "Parser not compiled. Running build.sh..." >&2
    ./build.sh >&2
fi

# Run parser
java -cp "$CLASSPATH" JavaToXLangParser "${ARGS[@]}"
