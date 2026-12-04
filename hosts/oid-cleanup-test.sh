#!/usr/bin/env bash
# The 0.6.0 upgrade notes' OID cleanup (security review LOW-5, talaan-core 0.4.13): values written under the numeric
# OIDs of userPassword, pwdReset, pwdAccountLockedTime and talaanLockedUntil. On the old server: plant, find, delete
# with ldap-utils, exactly as documented. Then the same data under the new build: a 2.5.4.35 value is hidden (find
# returns nothing, a read doesn't show it), the admin's delete still works, and writing by OID is refused.
#   OLD_IMAGE, NEW_IMAGE: Talaan images (the workflow builds v0.5.3 and main with core 0.4.13). Needs docker, ldap-utils.
set -uo pipefail
OLD_IMAGE=${OLD_IMAGE:?} NEW_IMAGE=${NEW_IMAGE:?}
OUT=${OUT:-./oid-cleanup-out}
TAG=oid$$ PORT=${PORT:-13389}
SUFFIX=dc=example,dc=org ADMIN="cn=admin,dc=example,dc=org"
ADMIN_PW="oid-admin-$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')"
ORA="uid=ora,ou=people,$SUFFIX"
H=ldap://127.0.0.1:$PORT
WORK=$(mktemp -d)
mkdir -p "$OUT"
cleanup() { docker rm -f "$TAG" >/dev/null 2>&1; docker volume rm "$TAG-data" >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
fails=0
ok() { echo "PASS $*" | tee -a "$OUT/report.md"; }
bad() { echo "FAIL $*" | tee -a "$OUT/report.md"; fails=$((fails + 1)); }
note() { echo "$*" | tee -a "$OUT/report.md"; }
OIDS="2.5.4.35 1.3.6.1.4.1.42.2.27.8.1.22 1.3.6.1.4.1.42.2.27.8.1.17 2.25.203361157072571637504597907948600948491.1.1"
name() { case $1 in 2.5.4.35) echo userPassword;; *.22) echo pwdReset;; *.17) echo pwdAccountLockedTime;; *) echo talaanLockedUntil;; esac; }
value() { case $1 in 2.5.4.35) echo secret;; *.22) echo TRUE;; *.17) echo 20261204000000Z;; *) echo 4102444800;; esac; }
cat > "$WORK/talaan.toml" <<EOF2
suffix = "$SUFFIX"
[ldap]
listen = "0.0.0.0:3389"
EOF2
chmod 644 "$WORK/talaan.toml"
docker volume create "$TAG-data" >/dev/null
# The image runs as nonroot: let it write the fresh volume.
docker run --rm -v "$TAG-data:/d" docker.io/library/busybox:1.37 chmod 1777 /d
start() {
  docker run -d --name "$TAG" -p "127.0.0.1:$PORT:3389" -e TALAAN_ADMIN_PASSWORD="$ADMIN_PW" \
    -v "$TAG-data:/var/lib/talaan" -v "$WORK/talaan.toml:/etc/talaan/talaan.toml:ro" "$1" \
    --config /etc/talaan/talaan.toml >/dev/null || { echo "start $1 failed"; exit 1; }
  for _ in $(seq 60); do ldapwhoami -x -H "$H" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null 2>&1 && return; sleep 1; done
  docker logs "$TAG" 2>&1 | tail -20; echo "$1 not answering"; exit 1
}
# The documented commands.
find_oid() { ldapsearch -x -LLL -H "$H" -D "$ADMIN" -w "$ADMIN_PW" -b "$SUFFIX" "($1=*)" dn 2>&1; }
delete_oid() { printf 'dn: %s\nchangetype: modify\ndelete: %s\n' "$ORA" "$1" | ldapmodify -x -H "$H" -D "$ADMIN" -w "$ADMIN_PW" 2>&1; }
plant() { printf 'dn: %s\nchangetype: modify\nadd: %s\n%s: %s\n' "$ORA" "$1" "$1" "$(value "$1")" | ldapmodify -x -H "$H" -D "$ADMIN" -w "$ADMIN_PW" 2>&1; }

note "# OID cleanup: $OLD_IMAGE -> $NEW_IMAGE"
note ""
note "## Old server"
start "$OLD_IMAGE"
printf 'dn: %s\nobjectClass: inetOrgPerson\nuid: ora\ncn: Ora\nsn: O\nuserPassword: Ora-password-1\n' "$ORA" |
  ldapadd -x -H "$H" -D "$ADMIN" -w "$ADMIN_PW" >/dev/null || { echo "seed failed"; exit 1; }
planted="" refused_ok=0
for o in $OIDS; do
  if out=$(plant "$o"); then note "- plant $o ($(name "$o")): stored"; planted="${planted:-} $o"
  else echo "$out" | grep -qi 'use the attribute name' && refused_ok=$((refused_ok + 1)); note "- plant $o ($(name "$o")): refused by the old server: $(echo "$out" | tr '\n' ' ' | cut -c1-150)"; fi
done
for o in ${planted:-}; do
  if find_oid "$o" | grep -qi "^dn: $ORA"; then ok "old: find ($o=*) lists ora"; else bad "old: find ($o=*) doesn't list ora: $(find_oid "$o" | tr '\n' ' ')"; fi
  if out=$(delete_oid "$o"); then ok "old: delete $o"; else bad "old: delete $o: $out"; fi
  if find_oid "$o" | grep -qi '^dn:'; then bad "old: ($o=*) still lists something after the delete"; else ok "old: find ($o=*) empty after the delete"; fi
done
if [ -z "$planted" ] && [ "$refused_ok" = "$(echo $OIDS | wc -w)" ]; then
  # Talaan 0.6.0+ refuses OID-named writes, so the old half has nothing to clean up; the new half still runs.
  note "- SKIPPED (old half): the old server refused every OID write as 0.6.0+ does; use an old_ref before v0.6.0 to test the cleanup."
else
  echo "$planted" | grep -q 2.5.4.35 || bad "old: 2.5.4.35 couldn't be planted, so the upgrade half proves nothing"
fi
# Plant again for the upgrade.
for o in ${planted:-}; do plant "$o" >/dev/null || bad "old: re-plant $o"; done
docker rm -f "$TAG" >/dev/null

note ""
note "## New server (same data)"
start "$NEW_IMAGE"
if find_oid 2.5.4.35 | grep -qi '^dn:'; then bad "new: (2.5.4.35=*) lists an entry (should be hidden)"; else ok "new: find (2.5.4.35=*) returns nothing (hidden)"; fi
read=$(ldapsearch -x -LLL -H "$H" -D "$ADMIN" -w "$ADMIN_PW" -b "$ORA" -s base '(objectClass=*)' '*' 2.5.4.35 2>&1)
if echo "$read" | grep -qiE '^(2\.5\.4\.35|userPassword):.*secret'; then bad "new: the admin's read shows the planted value"; else ok "new: the admin's read doesn't show it"; fi
for o in ${planted:-}; do
  [ "$o" = 2.5.4.35 ] && continue
  if find_oid "$o" | grep -qi "^dn: $ORA"; then note "- new: find ($o=*) lists ora (not secret; delete it as below)"; else note "- new: find ($o=*) lists nothing"; fi
done
for o in ${planted:-}; do
  if out=$(delete_oid "$o"); then ok "new: the admin deletes $o"; else bad "new: delete $o: $out"; fi
done
if out=$(plant 2.5.4.35); then bad "new: writing 2.5.4.35 was accepted"; else
  echo "$out" | grep -qi 'use the attribute name' && ok "new: writing 2.5.4.35 is refused (use the attribute name)" || bad "new: refused, but not as expected: $out"; fi
note ""
note "Commands: find \`ldapsearch -x -LLL -H ldap://HOST:3389 -D $ADMIN -w PW -b $SUFFIX \"(OID=*)\" dn\`;"
note "delete: \`ldapmodify\` with \`dn: <entry>\` / \`changetype: modify\` / \`delete: OID\`."
[ "$fails" = 0 ] && note "ALL PASSED" || { note "$fails FAILED"; docker logs "$TAG" 2>&1 | tail -20; exit 1; }
