#!/bin/bash
# Check every configuration in this directory with TLC.
#
#   JAR=/path/to/tla2tools.jar ./run-tlc.sh [config.cfg...]
#
# One log per configuration goes to results/, and one line per configuration
# with TLC's verdict is printed.  JAVA defaults to "java" (Java 11 or later).
set -u
cd "$(dirname "$0")"
JAVA=${JAVA:-java}
JAR=${JAR:?set JAR to the path of tla2tools.jar}
mkdir -p results
[ $# -gt 0 ] || set -- single-*.cfg cross-*.cfg bql-*.cfg
for cfg in "$@"; do
    case $cfg in
        single-*) mod=SmcSinglePage ;;
        cross-*) mod=SmcCrossPage ;;
        bql-*) mod=SmcBqlDeadlock ;;
        *) echo "unknown configuration $cfg" >&2; continue ;;
    esac
    log=results/${cfg%.cfg}.log
    "$JAVA" -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 2 \
        -metadir "results/states-${cfg%.cfg}" -config "$cfg" "$mod.tla" > "$log" 2>&1
    verdict=$(grep -m1 -E 'Model checking completed. No error|Invariant .* is violated|Deadlock reached|Error:' "$log")
    printf '%-40s %s\n' "$cfg" "$verdict"
done
