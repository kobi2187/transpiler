#!/bin/bash
# Run script for Kotlin to XLang parser
# Usage: ./run.sh FILE.kt | DIR [OUTDIR]   (src/parsers/README.md)

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JAR_PATH="$SCRIPT_DIR/build/libs/kotlin-to-xlang-1.0.0.jar"

if [ ! -f "$JAR_PATH" ]; then
    echo "Error: JAR not found. Please run build.sh first." >&2
    exit 1
fi

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
    echo "Usage: $0 FILE.kt | DIR [OUTDIR]" >&2
    exit 2
fi

java -jar "$JAR_PATH" "$@"
