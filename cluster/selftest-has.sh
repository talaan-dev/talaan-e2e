#!/usr/bin/env bash
# Self-check for the `has` helper the cluster tests use instead of `| grep -q` (no Kubernetes needed).
# Under pipefail, `producer | grep -q pattern` fails when grep exits on an early match while the
# producer (kubectl logs) is still writing: the producer gets SIGPIPE and the pipeline's status is
# its 141. That made raft-test's NEGATIVE check ("the partitioned founder formed a cluster") unable
# to fail. This runs that check's old and new form against a fake log that DOES contain the line.
set -uo pipefail
has() { grep "$@" >/dev/null; }
# A pod log: the forbidden line early, then more output than a pipe buffer (64 KiB) holds.
LOG=$(mktemp); CLEAN=$(mktemp); trap 'rm -f "$LOG" "$CLEAN"' EXIT
for i in $(seq 1 20000); do echo '{"message":"heartbeat"}'; done > "$CLEAN"
{ echo '{"message":"forming the cluster"}'; cat "$CLEAN"; } > "$LOG"
# Streams like kubectl logs: the match, then (still writing) the rest after grep has had time to see it.
logs0() { head -n 1 "$LOG"; sleep 0.5; tail -n +2 "$LOG"; }
quiet() { cat "$CLEAN"; }
r=0
logs0 | grep -qiE "id=1 becomes leader|forming the cluster" && old=caught || old=missed
logs0 | has -iE "id=1 becomes leader|forming the cluster" && new=caught || new=missed
quiet | has -iE "id=1 becomes leader|forming the cluster" && clean=caught || clean=missed
echo "old form (| grep -q): $old   (expected: missed, the bug)"
echo "new form (| has):     $new   (expected: caught)"
echo "new form, clean log:  $clean (expected: missed)"
[ "$old" = missed ] || r=1   # the bug must reproduce, or this check proves nothing
[ "$new" = caught ] && [ "$clean" = missed ] || r=1
[ "$r" = 0 ] && echo "PASS: has() catches a forbidden log line under pipefail" || echo "FAIL: has()"
exit "$r"
