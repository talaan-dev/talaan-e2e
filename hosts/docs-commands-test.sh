#!/usr/bin/env bash
# Runs the commands the documentation shows, as written, against a release image: every block
# the docs mark with `<!-- e2e: ... -->`, from the manifest the docs build publishes
# (book/commands.json; Carmen's ci/commands.py). A documented command that no longer works fails
# this test.
#   MANIFEST: a URL or a file (default: the published book's commands.json)
#   IMAGE:    the Talaan image (default ghcr.io/talaan-dev/talaan:$TAG, TAG default latest release)
# Each run is a podman pod: Talaan, and a tools container (ldap-utils, curl, jq, the image's own
# `talaan` CLI) sharing its
# network, so the docs' `localhost:3389` / `localhost:8080` work unchanged and nothing is
# published on the host. Blocks run in manifest order against one server; `fresh` starts a new
# one. needs=skip:*, k8s and cluster are reported, not run (yet).
# Readers' `-W` (an interactive password prompt) becomes `-y <file>` with the block's password;
# ldappasswd's `-A` / `-S` become `-a <old>` / `-s <new>` (the block's `old_password` / `new_password`). A block's
# `now` (a literal time on the page) is replaced by the current time, so a fresh server is asked
# about a moment after the earlier blocks. `$PW` is the admin password.
# expect: exit0 | stdout~<regex> | fail.
# Everything (pod, containers, password files) is removed at the end, pass or fail.
set -uo pipefail
MANIFEST=${MANIFEST:-https://talaan-dev.github.io/docs/commands.json}
TAG=${TAG:-0.5.1}
IMAGE=${IMAGE:-ghcr.io/talaan-dev/talaan:$TAG}
# Debian (glibc): the image's own `talaan` binary is copied in for the blocks that run the CLI.
TOOLS=docker.io/library/debian:trixie-slim
POD=talaan-docs-$$
WORK=$(mktemp -d /tmp/talaan-docs.XXXXXX)
cleanup() { podman pod rm -f "$POD" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }

if [[ "$MANIFEST" == http* ]]; then
  curl -fsSL "$MANIFEST" -o "$WORK/m.json" || fail "fetch $MANIFEST"
else
  cp "$MANIFEST" "$WORK/m.json" || fail "read $MANIFEST"
fi
python3 - "$WORK/m.json" "$WORK" <<'PY' || fail "manifest"
import json, sys, os
m = json.load(open(sys.argv[1]))
assert m.get("v") == 1, f"manifest format v{m.get('v')}, this test knows v1"
out = sys.argv[2]
blocks = m.get("blocks") or m.get("commands")
with open(f"{out}/meta", "w") as f:
    f.write(f"{m['docs_commit']} {m.get('generated_at','')} {len(blocks)} {','.join(m.get('partial') or [])}\n")
open(f"{out}/admin_pw", "w").write(m["admin_password"])
with open(f"{out}/plan", "w") as plan:
    for i, b in enumerate(blocks):
        d = f"{out}/b{i:03d}"
        os.makedirs(d)
        open(f"{d}/script", "w").write(b["script"])
        open(f"{d}/pw", "w").write(b.get("password") or m["admin_password"])
        for k, field in (("old", "old_password"), ("new", "new_password"), ("now", "now")):
            if b.get(field):
                open(f"{d}/{k}", "w").write(b[field])
        lines = "-".join(str(x) for x in (b.get("lines") or []))
        plan.write("\t".join([f"b{i:03d}", b["id"], f"{b['page']}:{lines}", b["needs"],
                              b["expect"], "1" if b.get("fresh") else "0"]) + "\n")
PY
read -r COMMIT GENERATED COUNT PARTIAL < "$WORK/meta"
echo "docs ${COMMIT:0:12} (generated $GENERATED), $COUNT blocks${PARTIAL:+, partial: $PARTIAL}; image $IMAGE"
ADMIN_PW=$(cat "$WORK/admin_pw")
TOKEN=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
mkdir -p "$WORK/bin" "$WORK/cwd"

start() {
  podman pod rm -f "$POD" >/dev/null 2>&1
  # The docs say http://talaan:8080 where they mean "your server": inside the pod, that's localhost.
  podman pod create --name "$POD" --add-host talaan:127.0.0.1 >/dev/null || fail "pod"
  podman run -d --pod "$POD" --name "$POD-talaan" -e TALAAN_ADMIN_PASSWORD="$ADMIN_PW" \
    -e TALAAN_API_TOKEN="$TOKEN" "$IMAGE" >/dev/null || fail "start $IMAGE"
  [ -x "$WORK/bin/talaan" ] || podman cp "$POD-talaan:/usr/local/bin/talaan" "$WORK/bin/talaan" || fail "copy the talaan CLI"
  podman run -d --pod "$POD" --name "$POD-tools" -v "$WORK:/work:Z" "$TOOLS" \
    sh -c "apt-get update -qq >/dev/null && apt-get install -y -qq ldap-utils curl jq ca-certificates >/dev/null && touch /tmp/tools-ready && sleep 3600" \
    >/dev/null || fail "tools"
  for _ in $(seq 1 120); do
    podman exec "$POD-tools" sh -c 'test -f /tmp/tools-ready && curl -sf localhost:8080/readyz' >/dev/null 2>&1 && return 0
    sleep 1
  done
  fail "server or tools not ready: $(podman logs "$POD-talaan" 2>&1 | tail -3)"
}

pass=0 failed=0 skipped=0 started=0
while IFS=$'\t' read -r dir id where needs expect fresh; do
  case "$needs" in
    skip:*|k8s|cluster) echo "SKIP: $id ($where): needs $needs"; skipped=$((skipped + 1)); continue ;;
  esac
  if [ "$started" = 0 ] || [ "$fresh" = 1 ]; then start; started=1; fi
  # The reader's interactive -W becomes a password file, -y.
  sed -E "s#(^|[[:space:]])-W([[:space:]]|\$)#\1-y /work/$dir/pw\2#g" "$WORK/$dir/script" > "$WORK/$dir/run.sh"
  # ldappasswd's prompts for the old and new password, from the block's `old` / `new`.
  for k in old new; do
    [ -f "$WORK/$dir/$k" ] || continue
    flag=$([ "$k" = old ] && echo A || echo S); lower=$([ "$k" = old ] && echo a || echo s)
    v=$(sed "s/'/'\\\\''/g" "$WORK/$dir/$k")
    sed -i -E "s#(^|[[:space:]])-$flag([[:space:]]|\$)#\1-$lower '$v'\2#g" "$WORK/$dir/run.sh"
  done
  if [ -f "$WORK/$dir/now" ]; then
    lit=$(cat "$WORK/$dir/now"); now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    python3 -c 'import sys; p,a,b=sys.argv[1:]; s=open(p).read(); open(p,"w").write(s.replace(a,b))' "$WORK/$dir/run.sh" "$lit" "$now"
  fi
  chmod 600 "$WORK/$dir/pw"
  # One working directory for all blocks (a restore reads the backup an earlier block wrote); the
  # docs' variables: $PW / $ADMIN_PW the admin password, $TOKEN the API token.
  out=$(podman exec -w /work/cwd -e PW="$ADMIN_PW" -e ADMIN_PW="$ADMIN_PW" -e TOKEN="$TOKEN" \
    -e PATH="/work/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "$POD-tools" timeout 60 bash -e /work/$dir/run.sh 2>&1)
  rc=$?
  case "$expect" in
    exit0) ok=$([ "$rc" = 0 ] && echo 1 || echo 0) ;;
    fail) ok=$([ "$rc" != 0 ] && echo 1 || echo 0) ;;
    stdout~*) re=${expect#stdout~}; ok=$([ "$rc" = 0 ] && grep -qE -- "$re" <<<"$out" && echo 1 || echo 0) ;;
    *) ok=0; out="unknown expect '$expect'" ;;
  esac
  if [ "$ok" = 1 ]; then
    echo "PASS: $id ($where)"; pass=$((pass + 1))
  else
    echo "FAIL: $id ($where): expected $expect, exit $rc"
    sed 's/^/    | /' <<<"$out" | head -8
    failed=$((failed + 1))
  fi
done < "$WORK/plan"
echo "== $pass passed, $failed failed, $skipped skipped (docs ${COMMIT:0:12}, $IMAGE)"
[ "$failed" = 0 ] && echo "ALL PASSED"
[ "$failed" = 0 ]
