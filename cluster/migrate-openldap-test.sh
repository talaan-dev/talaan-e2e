#!/usr/bin/env bash
# Throwaway integration test: OpenLDAP -> talaan-migrate -> Talaan, and the migrated users log in.
# An OpenLDAP server with {SSHA}, {CRYPT}$6$ and {MD5} users and a group; a dry run that reports
# each password's fate; the real run (and a second one that skips everything); logins with the
# old passwords, the hash upgraded to Argon2id at the first login, {MD5} refused, members kept.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# CHART: a chart reference or a packaged .tgz (default: the published chart); IMAGE_TAG the image.
set -uo pipefail
NS=${NS:-talaan-migrate-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
CHART=${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}
MIGRATE_VERSION=${MIGRATE_VERSION:-0.4.0}
SUFFIX="dc=example,dc=org"
ADMIN_PW="migrate-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  echo "--- talaan log (last lines):"; kubectl -n "$NS" logs talaan-0 2>/dev/null | tail -4 | cut -c1-260
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
# grep -q exits on the first match; under pipefail the writer's SIGPIPE then fails the pipeline.
has() { grep "$@" >/dev/null; }
k() { kubectl -n "$NS" "$@"; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
k create secret generic talaan --from-literal=admin-password="$ADMIN_PW" --from-literal=api-token="$TOKEN" >/dev/null
helm install talaan "$CHART" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" \
  ${IMAGE_TAG:+--set image.tag="$IMAGE_TAG"} >/dev/null || fail "helm install"

# The old directory, and a pod that builds talaan-migrate from crates.io (no release binaries).
k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Pod
metadata: { name: openldap, labels: { app: openldap } }
spec:
  containers:
    - name: slapd
      image: alpine:3.20
      command: ["sh", "-c", "apk add -q --no-cache openldap openldap-back-mdb openldap-clients openldap-passwd-pbkdf2 openssl >/dev/null && sleep 3600"]
      resources: { requests: { memory: 32Mi }, limits: { memory: 256Mi } }
---
apiVersion: v1
kind: Service
metadata: { name: openldap }
spec: { selector: { app: openldap }, ports: [{ port: 389, targetPort: 389 }] }
---
apiVersion: v1
kind: Pod
metadata: { name: migrate }
spec:
  containers:
    - name: migrate
      image: docker.io/library/rust:1.99-slim-trixie
      command: ["sleep", "3600"]
      env: [{ name: CARGO_BUILD_JOBS, value: "2" }]
      resources: { requests: { memory: 512Mi }, limits: { memory: 2Gi } }
EOF
k rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan did not start"
k wait --for=condition=Ready pod/openldap pod/migrate --timeout=180s >/dev/null || fail "helper pods"
ok "talaan $(k get pod talaan-0 -o jsonpath='{.spec.containers[0].image}') running"

k exec migrate -- sh -c "apt-get -qq update >/dev/null && apt-get -qq install -y ldap-utils >/dev/null; cargo install -q --locked talaan-migrate --version $MIGRATE_VERSION 2>&1 | tail -3" &
BUILD=$!

# OpenLDAP with dc=corp,dc=com; users with three hash schemes, one group.
k exec -i openldap -- sh -s <<'SH' || fail "openldap setup"
set -e
until [ -x /usr/sbin/slapd ] && command -v ldapadd >/dev/null; do sleep 1; done
mkdir -p /var/lib/openldap/corp /run/openldap
cat > /etc/openldap/test.conf <<C
include /etc/openldap/schema/core.schema
include /etc/openldap/schema/cosine.schema
include /etc/openldap/schema/inetorgperson.schema
include /etc/openldap/schema/nis.schema
moduleload back_mdb.so
database mdb
suffix "dc=corp,dc=com"
rootdn "cn=admin,dc=corp,dc=com"
rootpw old-admin-pw
directory /var/lib/openldap/corp
C
slapd -f /etc/openldap/test.conf -h ldap:/// -u ldap -g ldap 2>/dev/null || slapd -f /etc/openldap/test.conf -h ldap:///
sleep 2
SSHA=$(slappasswd -s alice-old-pw)
CRYPT="{CRYPT}$(openssl passwd -6 bob-old-pw)"
MD5="{MD5}$(printf carol-old-pw | openssl md5 -binary | base64)"
ldapadd -x -H ldap://localhost -D cn=admin,dc=corp,dc=com -w old-admin-pw >/dev/null <<L
dn: dc=corp,dc=com
objectClass: dcObject
objectClass: organization
dc: corp
o: Corp

dn: ou=people,dc=corp,dc=com
objectClass: organizationalUnit
ou: people

dn: ou=groups,dc=corp,dc=com
objectClass: organizationalUnit
ou: groups

dn: uid=alice,ou=people,dc=corp,dc=com
objectClass: inetOrgPerson
uid: alice
cn: Alice A
sn: A
mail: alice@corp.com
userPassword: $SSHA

dn: uid=bob,ou=people,dc=corp,dc=com
objectClass: inetOrgPerson
uid: bob
cn: Bob B
sn: B
userPassword: $CRYPT

dn: uid=carol,ou=people,dc=corp,dc=com
objectClass: inetOrgPerson
uid: carol
cn: Carol C
sn: C
userPassword: $MD5

dn: cn=staff,ou=groups,dc=corp,dc=com
objectClass: groupOfNames
cn: staff
member: uid=alice,ou=people,dc=corp,dc=com
member: uid=bob,ou=people,dc=corp,dc=com
L
SH
ok "OpenLDAP: alice {SSHA}, bob {CRYPT}\$6\$, carol {MD5}, group staff"

wait $BUILD
k exec migrate -- sh -c 'command -v talaan-migrate' >/dev/null || fail "cargo install talaan-migrate"
ok "built $(k exec migrate -- talaan-migrate --version)"
k exec migrate -- sh -c "printf old-admin-pw > /tmp/old.pw; printf '%s' '$ADMIN_PW' > /tmp/talaan.pw"
FROM="--from ldap://openldap:389 --base dc=corp,dc=com --bind-dn cn=admin,dc=corp,dc=com --password-file /tmp/old.pw --source openldap --suffix-map dc=corp,dc=com $SUFFIX"

DRY=$(k exec migrate -- sh -c "talaan-migrate $FROM --dry-run 2>&1"); echo "$DRY" | sed 's/^/  | /'
echo "$DRY" | has "Result: ready." || fail "dry run not ready"
echo "$DRY" | has "{SSHA}: kept; needs Talaan 0.4.0+" && echo "$DRY" | has "{CRYPT-SHA512}: kept" \
  && echo "$DRY" | has "{MD5}: NOT usable" && ok "dry run: SSHA and CRYPT kept, MD5 needs a new password" || fail "dry-run password fates"

RUN=$(k exec migrate -- sh -c "talaan-migrate $FROM --to ldap://talaan:389 --to-bind-dn cn=admin,$SUFFIX --to-password-file /tmp/talaan.pw 2>&1 | tail -2")
echo "$RUN" | has -E "[1-9][0-9]* added.* 0 failed" && ok "written: $(echo "$RUN" | tail -1)" || fail "write: $RUN"
RUN2=$(k exec migrate -- sh -c "talaan-migrate $FROM --to ldap://talaan:389 --to-bind-dn cn=admin,$SUFFIX --to-password-file /tmp/talaan.pw 2>&1 | tail -1")
echo "$RUN2" | has -E "^Written: 0 added, 0 updated, [0-9]+ already there.* 0 failed" && ok "second run skips everything: $RUN2" || fail "re-run: $RUN2"

who() { k exec migrate -- ldapwhoami -x -H ldap://talaan:389 -D "uid=$1,ou=people,$SUFFIX" -w "$2" 2>&1; }
who alice alice-old-pw | has "dn:uid=alice" && ok "alice logs in with her old {SSHA} password" || fail "alice: $(who alice alice-old-pw)"
who bob bob-old-pw | has "dn:uid=bob" && ok "bob logs in with his old {CRYPT}\$6\$ password" || fail "bob: $(who bob bob-old-pw)"
# Captured first: ldapwhoami exits 49 here, which pipefail would turn into a failed grep.
C=$(who carol carol-old-pw)
echo "$C" | has -i "invalid credentials" && ok "carol ({MD5}) is refused: needs a new password" || fail "carol: $C"
who alice alice-old-pw | has "dn:uid=alice" && ok "alice logs in again (after the upgrade)" || fail "alice second login"

# The upgrade shows in the change log (the backup is the only place hashes leave Talaan).
B=$(k run b --image=curlimages/curl:8.10.1 --restart=Never -i --rm --quiet -- \
  curl -s -H "Authorization: Bearer $TOKEN" "http://talaan:8080/api/v1/backup?after=0&limit=1000")
echo "$B" | grep "uid=alice" | has "ARGON2" && ok "alice's hash was upgraded to Argon2id at login" || fail "no Argon2id upgrade for alice in the log"
M=$(k exec migrate -- ldapsearch -x -LLL -H ldap://talaan:389 -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" \
  -b "cn=staff,ou=groups,$SUFFIX" -s base member)
echo "$M" | has "uid=alice,ou=people,$SUFFIX" && echo "$M" | has "uid=bob,ou=people,$SUFFIX" \
  && ok "group members rewritten to the new suffix" || fail "members: $M"
echo "ALL PASSED"
