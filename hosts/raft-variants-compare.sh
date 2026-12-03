#!/usr/bin/env bash
# Compares Talaan images built with different talaan-raft revisions on the same host, interleaved (A B C D, A B C D,
# ...), so runner noise hits every variant alike. Runs hosts/raft-throughput-test.sh per image and round.
#   VARIANTS: "name=image name=image ..."  ROUNDS (default 3). Other variables pass through (N, STREAMS).
set -uo pipefail
VARIANTS=${VARIANTS:?} ROUNDS=${ROUNDS:-3}
OUT=${OUT:-./raft-variants-out}; mkdir -p "$OUT"
here=$(cd "$(dirname "$0")" && pwd)
echo "| round | variant | seq via 1 (w/s) | seq via 2 (w/s) | ${STREAMS:-4} streams via 3 (w/s) | timeout lines (all members) | agree |" > "$OUT/report.md"
echo "|---|---|---|---|---|---|---|" >> "$OUT/report.md"
for r in $(seq "$ROUNDS"); do
  for v in $VARIANTS; do
    name=${v%%=*} image=${v#*=} o="$OUT/r$r-$name"
    IMAGE="$image" OUT="$o" bash "$here/raft-throughput-test.sh" > "$o.log" 2>&1; rc=$?
    w=$(grep -E '^\| (sequential|[0-9]+ streams)' "$o/report.md" 2>/dev/null | awk -F'|' '{gsub(/ /,"",$5); printf "%s | ", $5}')
    t=$(grep -E '^- member [0-9]: [0-9]+ lines' "$o/report.md" 2>/dev/null | awk '{s+=$3} END {print s+0}')
    agree=$([ "$rc" = 0 ] && echo yes || echo "NO (rc $rc)")
    echo "| $r | $name | ${w:-failed | - | - | }$t | $agree |" | tee -a "$OUT/report.md"
  done
done
