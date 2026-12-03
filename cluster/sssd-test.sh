#!/usr/bin/env bash
# Throwaway integration test: Talaan (published Helm chart) + SSSD (Linux logins over LDAP).
# posixAccount users and a posixGroup, StartTLS with a throwaway CA, and Talaan refusing
# password binds without TLS, so a working login proves StartTLS was used.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# Run where kubectl, helm and openssl are available. CHART_VERSION picks the chart (default:
# latest); STORAGE_CLASS the volume class. Never point it at a namespace that holds anything real.
# BULK=N (e.g. 5200): also N posixAccounts and SSSD enumerating them all. LIMITS=1 (image >= 0.5.1,
# with BULK): search limits on (maxSearchEntries 1000, maxPagedEntries 2000) and SSSD binding as a
# service account: first not exempt (enumeration stops at the limit, single lookups still work),
# then added to limits.exempt (enumeration complete).
set -uo pipefail
BULK=${BULK:-0}
LIMITS=${LIMITS:-0}
SVC_DN="uid=sssd-bind,ou=people,dc=example,dc=org"
SVC_PW="sssd-bind-$(date +%s)-pw"
NS=${NS:-talaan-sssd-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
INNER=$(mktemp)
PKI=$(mktemp -d)
SUFFIX="dc=example,dc=org"
ADMIN_PW="sssd-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  echo "--- sssd log:"; kubectl -n "$NS" exec sssd -- sh -c 'tail -8 /var/log/sssd/sssd_talaan.log 2>/dev/null; true' 2>/dev/null | cut -c1-300
  rm -rf "$INNER" "$PKI"
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null

# A throwaway CA and a server certificate for the Talaan service name.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=talaan-test-ca" \
  -keyout "$PKI/ca.key" -out "$PKI/ca.crt" 2>/dev/null || fail "make CA"
openssl req -newkey rsa:2048 -nodes -subj "/CN=talaan.$NS.svc" -keyout "$PKI/tls.key" -out "$PKI/tls.csr" 2>/dev/null
printf 'subjectAltName=DNS:talaan.%s.svc,DNS:talaan.%s.svc.cluster.local,DNS:talaan\n' "$NS" "$NS" > "$PKI/san"
openssl x509 -req -in "$PKI/tls.csr" -CA "$PKI/ca.crt" -CAkey "$PKI/ca.key" -CAcreateserial -days 1 \
  -extfile "$PKI/san" -out "$PKI/tls.crt" 2>/dev/null || fail "sign server cert"
kubectl -n "$NS" create secret tls talaan-tls --cert="$PKI/tls.crt" --key="$PKI/tls.key" >/dev/null
kubectl -n "$NS" create configmap test-ca --from-file=ca.crt="$PKI/ca.crt" >/dev/null

kubectl -n "$NS" create secret generic talaan --from-literal=admin-password="$ADMIN_PW" --from-literal=api-token="$TOKEN" >/dev/null
helm install talaan "${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" \
  --set ldaps.enabled=true --set ldaps.tlsSecret=talaan-tls \
  --set security.requireTlsForBind=true \
  $( [ "$LIMITS" = 1 ] && echo --set limits.maxSearchEntries=1000 --set limits.maxPagedEntries=2000 ) \
  >/dev/null || fail "helm install"
kubectl -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Pod
metadata: { name: sssd }
spec:
  containers:
    - name: sssd
      image: debian:bookworm-slim
      command: ["sleep", "3600"]
      volumeMounts: [{ name: ca, mountPath: /ca, readOnly: true }]
      resources: { requests: { memory: 128Mi }, limits: { memory: 512Mi } }
  volumes: [{ name: ca, configMap: { name: test-ca } }]
EOF
kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan did not start"
kubectl -n "$NS" wait --for=condition=Ready pod/sssd --timeout=180s >/dev/null || fail "sssd pod did not start"
ok "talaan $(kubectl -n "$NS" get pod talaan-0 -o jsonpath='{.spec.containers[0].image}') (StartTLS, TLS required for binds) and a Debian client running"

cat > "$INNER" <<'INNER'
set -u
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq sssd-ldap libnss-sss libpam-sss pamtester ldap-utils >/dev/null 2>&1 || fail "install sssd"
ok "installed sssd, pamtester and ldap-utils"
H="ldap://talaan.$NS.svc"
export LDAPTLS_CACERT=/ca/ca.crt
# Talaan refuses password binds without TLS (security.requireTlsForBind).
ldapwhoami -x -H "$H" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" >/dev/null 2>&1 && fail "plain bind accepted" || ok "password bind without TLS refused"
ldapwhoami -x -ZZ -H "$H" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" >/dev/null || fail "StartTLS bind"
ok "StartTLS bind as admin, server certificate verified against the test CA"

ldapadd -x -ZZ -H "$H" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" >/dev/null <<LDIF || fail "add posix entries"
dn: uid=juan,ou=people,$SUFFIX
objectClass: top
objectClass: inetOrgPerson
objectClass: posixAccount
uid: juan
cn: Juan Dela Cruz
sn: Dela Cruz
uidNumber: 10001
gidNumber: 10001
homeDirectory: /home/juan
loginShell: /bin/bash
userPassword: Juan-pass-123

dn: cn=engineers,ou=groups,$SUFFIX
objectClass: top
objectClass: groupOfNames
objectClass: posixGroup
cn: engineers
gidNumber: 20001
member: uid=juan,ou=people,$SUFFIX
LDIF
ok "added posixAccount juan (10001) and posixGroup engineers (20001) over StartTLS"

cat > /etc/sssd/sssd.conf <<CONF
[sssd]
services = nss, pam
domains = talaan

[domain/talaan]
id_provider = ldap
auth_provider = ldap
ldap_uri = $H
ldap_search_base = $SUFFIX
ldap_user_search_base = ou=people,$SUFFIX
ldap_group_search_base = ou=groups,$SUFFIX
ldap_schema = rfc2307bis
ldap_group_object_class = groupOfNames
ldap_group_member = member
ldap_id_use_start_tls = true
ldap_tls_reqcert = demand
ldap_tls_cacert = /ca/ca.crt
ldap_default_bind_dn = cn=admin,$SUFFIX
ldap_default_authtok = $ADMIN_PW
cache_credentials = false
entry_cache_timeout = 5
CONF
chmod 600 /etc/sssd/sssd.conf
sed -i 's/^passwd:.*/passwd: files sss/; s/^group:.*/group: files sss/' /etc/nsswitch.conf
printf 'auth required pam_sss.so\naccount required pam_sss.so\n' > /etc/pam.d/talaan-test
sssd -D || fail "start sssd"
for i in $(seq 1 20); do getent passwd juan >/dev/null && break; sleep 1; done

P=$(getent passwd juan) || fail "getent passwd juan"
[ "$P" = "juan:*:10001:10001:Juan Dela Cruz:/home/juan:/bin/bash" ] && ok "getent passwd: $P" || fail "passwd entry: $P"
G=$(getent group engineers) || fail "getent group engineers"
echo "$G" | grep -q '^engineers:\*:20001:juan$' && ok "getent group: $G" || fail "group entry: $G"
I=$(id juan)
echo "$I" | grep -q '20001(engineers)' && ok "id: $I" || fail "id: $I"

# A PAM login: SSSD binds to Talaan as juan over StartTLS.
echo 'Juan-pass-123' | pamtester talaan-test juan authenticate >/dev/null 2>&1 && ok "PAM login as juan (pam_sss, StartTLS)" || fail "pam login"
echo 'wrong-password' | pamtester talaan-test juan authenticate >/dev/null 2>&1 && fail "wrong password accepted" || ok "wrong password refused"
pamtester talaan-test juan acct_mgmt >/dev/null 2>&1 && ok "PAM account check" || fail "acct_mgmt"
[ "$BULK" -gt 0 ] || { echo "BASE-OK"; exit 0; }

# ---- BULK: N more posixAccounts, and SSSD enumerating them ----
i=0; while [ $i -lt "$BULK" ]; do i=$((i + 1))
  printf 'dn: uid=b%05d,ou=people,%s\nobjectClass: inetOrgPerson\nobjectClass: posixAccount\nuid: b%05d\ncn: Bulk %05d\nsn: %05d\nuidNumber: %d\ngidNumber: 10001\nhomeDirectory: /home/b%05d\n\n' \
    $i "$SUFFIX" $i $i $i $((30000 + i)) $i
done > /tmp/bulk.ldif
[ "$LIMITS" = 1 ] && printf 'dn: %s\nobjectClass: inetOrgPerson\nuid: sssd-bind\ncn: SSSD bind\nsn: bind\nuserPassword: %s\n\n' "$SVC_DN" "$SVC_PW" >> /tmp/bulk.ldif
t0=$(date +%s)
ldapadd -x -c -ZZ -H "$H" -D "cn=admin,$SUFFIX" -w "$ADMIN_PW" -f /tmp/bulk.ldif >/dev/null 2>&1
ok "added $BULK posixAccounts in $(( $(date +%s) - t0 ))s"
BINDDN="cn=admin,$SUFFIX"; BINDPW="$ADMIN_PW"
[ "$LIMITS" = 1 ] && { BINDDN="$SVC_DN"; BINDPW="$SVC_PW"; }
sed -i "s|^ldap_default_bind_dn = .*|ldap_default_bind_dn = $BINDDN|; s|^ldap_default_authtok = .*|ldap_default_authtok = $BINDPW|" /etc/sssd/sssd.conf
grep -q '^enumerate' /etc/sssd/sssd.conf || sed -i 's/^\[domain\/talaan\]$/[domain\/talaan]\nenumerate = true\nldap_page_size = 500\ndebug_level = 3/' /etc/sssd/sssd.conf
cat > /usr/local/bin/sssd-fresh <<'SH'
#!/bin/sh
# No procps in the image: stop sssd by its pid file (and wait until it's gone) before the restart.
[ -f /var/run/sssd.pid ] && kill "$(cat /var/run/sssd.pid)" 2>/dev/null
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f /var/run/sssd.pid ] || break; sleep 1; done
rm -f /var/run/sssd.pid /var/lib/sss/db/* /var/lib/sss/mc/*; sssd -D
SH
chmod +x /usr/local/bin/sssd-fresh
# How many bulk users SSSD lists, once its enumeration has settled.
enumerated() { prev=-1; for _ in $(seq 1 60); do n=$(getent passwd | grep -c '^b[0-9]'); [ "$n" = "$prev" ] && [ "$n" -gt 0 ] && break; prev=$n; sleep 5; done; echo "$n"; }
sssd-fresh
N=$(enumerated)
if [ "$LIMITS" = 1 ]; then
  [ "$N" -lt "$BULK" ] && ok "limits on, bind account not exempt: enumeration stopped at $N of $BULK" || fail "enumerated $N of $BULK despite the limits"
  getent passwd "b$(printf %05d "$BULK")" >/dev/null && ok "a single lookup past the limit still works (b$(printf %05d "$BULK"))" || fail "single lookup under limits"
  echo "PHASE1-OK"
else
  [ "$N" = "$BULK" ] && ok "SSSD enumerated all $BULK bulk users" || fail "enumerated $N of $BULK"
  getent passwd "b$(printf %05d "$BULK")" >/dev/null && ok "lookup of the last bulk user" || fail "lookup b$BULK"
  echo "BULK-OK"
fi
INNER
OUT=$(kubectl -n "$NS" exec -i sssd -- env NS="$NS" SUFFIX="$SUFFIX" ADMIN_PW="$ADMIN_PW" BULK="$BULK" LIMITS="$LIMITS" \
  SVC_DN="$SVC_DN" SVC_PW="$SVC_PW" bash -s < "$INNER" 2>&1); echo "$OUT"
echo "$OUT" | grep -qE '^(BASE-OK|BULK-OK|PHASE1-OK)$' || exit 1
if [ "$LIMITS" = 1 ] && [ "$BULK" -gt 0 ]; then
  # The bind account joins limits.exempt; Talaan restarts with it, the data stays on its volume.
  helm upgrade talaan "${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
    --reuse-values --set "limits.exempt[0]=${SVC_DN//,/\\,}" >/dev/null || fail "helm upgrade (exempt)"
  kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan after the upgrade"
  kubectl -n "$NS" get configmap -o yaml | grep -q 'sssd-bind' && ok "limits.exempt holds the bind account" || fail "exempt not rendered"
  OUT=$(kubectl -n "$NS" exec -i sssd -- env BULK="$BULK" NS="$NS" SUFFIX="$SUFFIX" SVC_DN="$SVC_DN" SVC_PW="$SVC_PW" bash -s 2>&1 <<'PHASE2'
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
sleep 5; sssd-fresh
prev=-1; for _ in $(seq 1 60); do n=$(getent passwd | grep -c '^b[0-9]'); [ "$n" = "$prev" ] && [ "$n" -gt 0 ] && break; prev=$n; sleep 5; done
if [ "$n" != "$BULK" ]; then
  # What went wrong: does the server still limit the bind account, or is SSSD not talking to it?
  echo "  single lookup: $(getent passwd b00001 || echo none)"
  echo "  paged search as the bind account: $(LDAPTLS_CACERT=/ca/ca.crt ldapsearch -x -ZZ -LLL -H "ldap://talaan.$NS.svc" -D "$SVC_DN" -w "$SVC_PW" -E pr=500/noprompt -b "ou=people,$SUFFIX" '(uid=b*)' dn 2>&1 | grep -c '^dn:') entries"
  echo "  sssd log:"; tail -15 /var/log/sssd/sssd_talaan.log 2>/dev/null | cut -c1-220 | sed 's/^/    /'
  fail "exempt: enumerated $n of $BULK"
fi
ok "bind account exempt: SSSD enumerated all $BULK"
echo "PHASE2-OK"
PHASE2
); echo "$OUT"
  echo "$OUT" | grep -q '^PHASE2-OK$' || exit 1
fi
echo "ALL PASSED"
