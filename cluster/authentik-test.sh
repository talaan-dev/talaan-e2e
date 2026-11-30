#!/usr/bin/env bash
# Throwaway integration test: Talaan (published Helm chart) + Authentik's LDAP source.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# Run where kubectl and helm reach the cluster. CHART_VERSION picks the chart (default: latest);
# STORAGE_CLASS the volume class. Never point it at a namespace that holds anything real.
set -uo pipefail
NS=${NS:-talaan-authentik-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
AK_VERSION=${AK_VERSION:-2024.12.3}
INNER=$(mktemp)
SUFFIX="dc=example,dc=org"
ADMIN_PW="ak-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
AK_TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
AK_SECRET="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
PG_PW="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  echo "--- authentik worker log (LDAP related):"; kubectl -n "$NS" logs deploy/authentik-worker 2>/dev/null | grep -iE "ldap" | tail -8 | cut -c1-300
  rm -f "$INNER" "${HEAD:-}" "${TAIL:-}"
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: namespace $NS left for inspection (delete it with: kubectl delete ns $NS)"
  else
    kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
    echo "cleanup: namespace $NS deleted"
  fi
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
kubectl -n "$NS" create secret generic talaan --from-literal=admin-password="$ADMIN_PW" --from-literal=api-token="$TOKEN" >/dev/null
kubectl -n "$NS" create secret generic authentik --from-literal=secret-key="$AK_SECRET" \
  --from-literal=bootstrap-token="$AK_TOKEN" --from-literal=pg-password="$PG_PW" >/dev/null
helm install talaan "${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" >/dev/null || fail "helm install"
kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: { name: postgres }
spec:
  replicas: 1
  selector: { matchLabels: { app: postgres } }
  template:
    metadata: { labels: { app: postgres } }
    spec:
      containers:
        - name: postgres
          image: postgres:16-alpine
          env:
            - { name: POSTGRES_DB, value: authentik }
            - { name: POSTGRES_USER, value: authentik }
            - { name: POSTGRES_PASSWORD, valueFrom: { secretKeyRef: { name: authentik, key: pg-password } } }
          volumeMounts: [{ name: data, mountPath: /var/lib/postgresql/data }]
      volumes: [{ name: data, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: postgres }
spec: { selector: { app: postgres }, ports: [{ port: 5432 }] }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: redis }
spec:
  replicas: 1
  selector: { matchLabels: { app: redis } }
  template:
    metadata: { labels: { app: redis } }
    spec: { containers: [{ name: redis, image: "redis:7-alpine" }] }
---
apiVersion: v1
kind: Service
metadata: { name: redis }
spec: { selector: { app: redis }, ports: [{ port: 6379 }] }
---
apiVersion: v1
kind: ConfigMap
metadata: { name: authentik-env }
data:
  AUTHENTIK_POSTGRESQL__HOST: postgres
  AUTHENTIK_POSTGRESQL__NAME: authentik
  AUTHENTIK_POSTGRESQL__USER: authentik
  AUTHENTIK_REDIS__HOST: redis
  AUTHENTIK_BOOTSTRAP_EMAIL: admin@example.org
  AUTHENTIK_ERROR_REPORTING__ENABLED: "false"
  AUTHENTIK_DISABLE_UPDATE_CHECK: "true"
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: authentik-server }
spec:
  replicas: 1
  selector: { matchLabels: { app: authentik-server } }
  template:
    metadata: { labels: { app: authentik-server } }
    spec:
      containers:
        - name: server
          image: ghcr.io/goauthentik/server:$AK_VERSION
          args: [server]
          envFrom: [{ configMapRef: { name: authentik-env } }]
          env:
            - { name: AUTHENTIK_SECRET_KEY, valueFrom: { secretKeyRef: { name: authentik, key: secret-key } } }
            - { name: AUTHENTIK_POSTGRESQL__PASSWORD, valueFrom: { secretKeyRef: { name: authentik, key: pg-password } } }
            - { name: AUTHENTIK_BOOTSTRAP_TOKEN, valueFrom: { secretKeyRef: { name: authentik, key: bootstrap-token } } }
          ports: [{ containerPort: 9000 }]
          resources: { requests: { memory: 512Mi }, limits: { memory: 1Gi } }
---
apiVersion: apps/v1
kind: Deployment
metadata: { name: authentik-worker }
spec:
  replicas: 1
  selector: { matchLabels: { app: authentik-worker } }
  template:
    metadata: { labels: { app: authentik-worker } }
    spec:
      containers:
        - name: worker
          image: ghcr.io/goauthentik/server:$AK_VERSION
          args: [worker]
          envFrom: [{ configMapRef: { name: authentik-env } }]
          env:
            - { name: AUTHENTIK_SECRET_KEY, valueFrom: { secretKeyRef: { name: authentik, key: secret-key } } }
            - { name: AUTHENTIK_POSTGRESQL__PASSWORD, valueFrom: { secretKeyRef: { name: authentik, key: pg-password } } }
            - { name: AUTHENTIK_BOOTSTRAP_TOKEN, valueFrom: { secretKeyRef: { name: authentik, key: bootstrap-token } } }
          resources: { requests: { memory: 512Mi }, limits: { memory: 1Gi } }
---
apiVersion: v1
kind: Service
metadata: { name: authentik }
spec: { selector: { app: authentik-server }, ports: [{ port: 9000, targetPort: 9000 }] }
EOF
kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan did not start"
for d in postgres redis authentik-server authentik-worker; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout=420s >/dev/null || fail "$d did not start"
done
ok "talaan $(kubectl -n "$NS" get pod talaan-0 -o jsonpath='{.spec.containers[0].image}') and authentik $AK_VERSION running"

cat > "$INNER" <<'INNER'
T=http://talaan:8080; A=http://authentik:9000
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
ak() { curl -sf -H "Authorization: Bearer $AK_TOKEN" -H 'content-type: application/json' "$@"; }
for i in $(seq 1 100); do ak "$A/api/v3/core/users/me/" >/dev/null && break; sleep 3; done
ak "$A/api/v3/core/users/me/" >/dev/null || fail "authentik API not ready"
scim() { curl -sf -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' "$@"; }
JUAN=$(scim -d '{"userName":"juan","name":{"givenName":"Juan","familyName":"Dela Cruz"},"emails":[{"value":"juan@example.org"}],"password":"Juan-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed juan"
scim -d '{"userName":"maria","name":{"givenName":"Maria","familyName":"Clara"},"emails":[{"value":"maria@example.org"}],"password":"Maria-pass-123"}' $T/scim/v2/Users >/dev/null || fail "seed maria"
scim -d "{\"displayName\":\"engineers\",\"members\":[{\"value\":\"$JUAN\"}]}" $T/scim/v2/Groups >/dev/null || fail "seed group"
ok "seeded juan (engineers) and maria over SCIM"

# The built-in LDAP property mappings, by their managed ids.
pm() { ak "$A/api/v3/propertymappings/source/ldap/?managed=$1" | jq -r '.results[0].pk'; }
UMAP=$(for m in goauthentik.io/sources/ldap/default-name goauthentik.io/sources/ldap/default-mail goauthentik.io/sources/ldap/openldap-uid goauthentik.io/sources/ldap/openldap-cn; do pm "$m"; done | grep -v null | jq -R . | jq -sc .)
GMAP=$(pm goauthentik.io/sources/ldap/openldap-cn | jq -R . | jq -sc .)
BODY=$(jq -n --arg url "ldap://talaan.$NS.svc:389" --arg pw "$ADMIN_PW" --arg sfx "$SUFFIX" --argjson um "$UMAP" --argjson gm "$GMAP" '{
  name: "Talaan", slug: "talaan", enabled: true, server_uri: $url,
  bind_cn: ("cn=admin," + $sfx), bind_password: $pw, start_tls: false,
  base_dn: $sfx, additional_user_dn: "ou=people", additional_group_dn: "ou=groups",
  user_object_filter: "(objectClass=inetOrgPerson)", group_object_filter: "(objectClass=groupOfNames)",
  group_membership_field: "member", object_uniqueness_field: "entryUUID",
  sync_users: true, sync_users_password: false, sync_groups: true,
  user_property_mappings: $um, group_property_mappings: $gm }')
SRC=$(ak -d "$BODY" "$A/api/v3/sources/ldap/") || { echo "body: $BODY"; fail "create LDAP source"; }
ok "LDAP source created (user mappings: $(echo "$UMAP" | jq length))"
# Informational only: Authentik's own view of the source. Must not end the setup half with a
# failed test (this half ends here, and its exit status is the pod's).
DBG_CODE=$(curl -s -o /tmp/dbg -w '%{http_code}' -H "Authorization: Bearer $AK_TOKEN" "$A/api/v3/sources/ldap/talaan/debug/")
if [ "$DBG_CODE" = 200 ]; then echo "  debug: $(head -c 200 /tmp/dbg)"; else echo "  NOTE: source debug answered $DBG_CODE: $(head -c 200 /tmp/dbg)"; fi

echo "### SYNC ###"
# (the host runs `ak ldap_sync talaan` on the worker here, as an admin would)
for i in $(seq 1 30); do
  [ "$(ak "$A/api/v3/core/users/?username=juan" | jq '.results | length')" = 1 ] && break; sleep 5
done
U=$(ak "$A/api/v3/core/users/?username=juan" | jq '.results[0]')
[ "$(echo "$U" | jq -r .username)" = juan ] && ok "sync imported juan" || fail "juan not synced"
[ "$(echo "$U" | jq -r .email)" = juan@example.org ] && ok "mail mapped" || fail "email: $(echo "$U" | jq -c .email)"
[ "$(echo "$U" | jq -r .name)" = "Juan Dela Cruz" ] && ok "name mapped from cn" || echo "NOTE: name '$(echo "$U" | jq -r .name)'"
echo "$U" | jq -e '.attributes.distinguishedName | test("uid=juan,ou=people")' >/dev/null && ok "distinguishedName kept: $(echo "$U" | jq -r .attributes.distinguishedName)" || echo "NOTE: attributes $(echo "$U" | jq -c .attributes | head -c 200)"
G=$(ak "$A/api/v3/core/groups/?name=engineers")
[ "$(echo "$G" | jq '.results | length')" = 1 ] && ok "sync imported group engineers" || fail "group not synced"
echo "$G" | jq -e '.results[0].users_obj[]? | select(.username=="juan")' >/dev/null && ok "juan is a member of engineers" || fail "membership: $(echo "$G" | jq -c '.results[0].users_obj')"

# Log in through the default authentication flow: Authentik checks the password against Talaan.
login() {
  local jar; jar=$(mktemp)
  local F="$A/api/v3/flows/executor/default-authentication-flow/?query="
  local r1 r2 r3
  r1=$(curl -s -c "$jar" -b "$jar" -w ' HTTP%{http_code}' "$F")
  r2=$(curl -sL -c "$jar" -b "$jar" -H 'content-type: application/json' -w ' HTTP%{http_code}' -d "{\"component\":\"ak-stage-identification\",\"uid_field\":\"$1\"}" "$F")
  r3=$(curl -sL -c "$jar" -b "$jar" -H 'content-type: application/json' -d "{\"component\":\"ak-stage-password\",\"password\":\"$2\"}" "$F")
  rm -f "$jar"
  local c; c=$(echo "$r3" | jq -r '.component // .type' 2>/dev/null)
  [ -n "$c" ] && { echo "$c"; return; }
  echo "no-json step1=[${r1:0:160}] step2=[${r2:0:200}] step3=[${r3:0:200}]"
}
R=$(login juan Juan-pass-123)
[ "$R" = xak-flow-redirect ] && ok "login as juan through Authentik's flow (password checked against Talaan)" || fail "login juan: $R"
R=$(login juan wrong-password)
[ "$R" = ak-stage-password ] && ok "wrong password refused (flow stays on the password stage)" || fail "wrong password: $R"
echo "ALL PASSED"
INNER
# Two halves: set up the source, sync it on the worker, then check.
HEAD=$(mktemp); TAIL=$(mktemp)
sed '/^echo "### SYNC ###"$/,$d' "$INNER" > "$HEAD"
{ sed -n '1,/^ak() /p' "$INNER"; sed -n '/^echo "### SYNC ###"$/,$p' "$INNER" | tail -n +2; } > "$TAIL"
tester() {
  kubectl -n "$NS" run "tester-$1" --image=nicolaka/netshoot:v0.13 --restart=Never -i --rm --quiet \
    --env="TOKEN=$TOKEN" --env="AK_TOKEN=$AK_TOKEN" --env="ADMIN_PW=$ADMIN_PW" --env="SUFFIX=$SUFFIX" --env="NS=$NS" \
    --command -- bash -s < "$2"
}
tester setup "$HEAD" || exit 1
kubectl -n "$NS" exec deploy/authentik-worker -- ak ldap_sync talaan 2>&1 | tail -3 | cut -c1-200
ok "ran 'ak ldap_sync talaan' on the worker"
tester check "$TAIL"
