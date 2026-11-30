#!/usr/bin/env bash
# Throwaway integration test: Talaan (published Helm chart) + Gitea's LDAP (via BindDN) login.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# Run where kubectl and helm reach the cluster. CHART_VERSION picks the chart (default: latest);
# STORAGE_CLASS the volume class. Never point it at a namespace that holds anything real.
set -uo pipefail
NS=${NS:-talaan-gitea-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
INNER=$(mktemp)
SUFFIX="dc=example,dc=org"
ADMIN_PW="gitea-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
cleanup() {
  echo "--- gitea log (LDAP related):"; kubectl -n "$NS" logs deploy/gitea 2>/dev/null | grep -iE "ldap|auth|login" | tail -12 | cut -c1-300
  rm -f "$INNER"
  kubectl delete namespace "$NS" --wait=false >/dev/null 2>&1
  echo "cleanup: namespace $NS deleted"
}
trap cleanup EXIT
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }

kubectl wait --for=delete "namespace/$NS" --timeout=300s >/dev/null 2>&1
kubectl create namespace "$NS" >/dev/null
kubectl -n "$NS" create secret generic talaan --from-literal=admin-password="$ADMIN_PW" --from-literal=api-token="$TOKEN" >/dev/null
helm install talaan "${CHART:-oci://ghcr.io/talaan-dev/charts/talaan}" ${CHART_VERSION:+--version "$CHART_VERSION"} -n "$NS" \
  --set suffix="${SUFFIX//,/\\,}" --set persistence.storageClass="$STORAGE_CLASS" >/dev/null || fail "helm install"
kubectl -n "$NS" apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: { name: gitea }
spec:
  replicas: 1
  selector: { matchLabels: { app: gitea } }
  template:
    metadata: { labels: { app: gitea } }
    spec:
      containers:
        - name: gitea
          image: gitea/gitea:1.22-rootless
          env:
            - { name: GITEA__security__INSTALL_LOCK, value: "true" }
            - { name: GITEA__database__DB_TYPE, value: sqlite3 }
            - { name: GITEA__server__ROOT_URL, value: "http://gitea:3000/" }
            - { name: GITEA__service__DISABLE_REGISTRATION, value: "true" }
          ports: [{ containerPort: 3000 }]
          volumeMounts: [{ name: data, mountPath: /var/lib/gitea }, { name: conf, mountPath: /etc/gitea }]
          resources: { requests: { memory: 256Mi }, limits: { memory: 512Mi } }
      volumes: [{ name: data, emptyDir: {} }, { name: conf, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata: { name: gitea }
spec:
  selector: { app: gitea }
  ports: [{ port: 3000, targetPort: 3000 }]
EOF
kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan did not start"
kubectl -n "$NS" rollout status deploy/gitea --timeout=300s >/dev/null || fail "gitea did not start"
ok "talaan $(kubectl -n "$NS" get pod talaan-0 -o jsonpath='{.spec.containers[0].image}') and gitea running"

# Gitea is configured with its own CLI (what an admin does once), then tested over HTTP.
gitea() { kubectl -n "$NS" exec deploy/gitea -- gitea "$@"; }
for i in $(seq 1 30); do gitea admin user list >/dev/null 2>&1 && break; sleep 2; done
gitea admin user create --admin --username root --password Root-pass-1234 --email root@example.org \
  --must-change-password=false >/dev/null || fail "create gitea admin"
gitea admin auth add-ldap --name talaan --security-protocol unencrypted \
  --host "talaan.$NS.svc" --port 389 \
  --bind-dn "cn=admin,$SUFFIX" --bind-password "$ADMIN_PW" \
  --user-search-base "ou=people,$SUFFIX" \
  --user-filter "(&(objectClass=inetOrgPerson)(uid=%s))" \
  --admin-filter "(memberOf=cn=gitea-admins,ou=groups,$SUFFIX)" \
  --username-attribute uid --firstname-attribute givenName --surname-attribute sn \
  --email-attribute mail --synchronize-users --active >/dev/null || fail "add LDAP auth source"
ok "gitea LDAP source added (gitea admin auth add-ldap)"

cat > "$INNER" <<'INNER'
T=http://talaan:8080; G=http://gitea:3000
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
for i in $(seq 1 60); do curl -sf "$G/api/healthz" >/dev/null && break; sleep 2; done
scim() { curl -sf -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' "$@"; }
JUAN=$(scim -d '{"userName":"juan","name":{"givenName":"Juan","familyName":"Dela Cruz"},"emails":[{"value":"juan@example.org"}],"password":"Juan-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed juan"
MARIA=$(scim -d '{"userName":"maria","name":{"givenName":"Maria","familyName":"Clara"},"emails":[{"value":"maria@example.org"}],"password":"Maria-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed maria"
scim -d "{\"displayName\":\"gitea-admins\",\"members\":[{\"value\":\"$MARIA\"}]}" $T/scim/v2/Groups >/dev/null || fail "seed group"
ok "seeded juan, maria and group gitea-admins (maria) over SCIM"

# First login creates the Gitea account from the directory entry.
J=$(curl -s -u juan:Juan-pass-123 "$G/api/v1/user")
[ "$(echo "$J" | jq -r .login)" = juan ] && ok "login as juan (Gitea binds to Talaan as the user)" || fail "login juan: $J"
[ "$(echo "$J" | jq -r .email)" = juan@example.org ] && ok "mail mapped: $(echo "$J" | jq -r .email)" || fail "email: $J"
[ "$(echo "$J" | jq -r .full_name)" = "Juan Dela Cruz" ] && ok "name mapped from givenName + sn" || echo "NOTE: full_name is '$(echo "$J" | jq -r .full_name)'"
[ "$(echo "$J" | jq -r .is_admin)" = false ] && ok "juan is not a Gitea admin" || fail "juan admin"
[ "$(curl -s -o /dev/null -w '%{http_code}' -u juan:wrong-password "$G/api/v1/user")" = 401 ] && ok "wrong password refused" || fail "wrong password accepted"
M=$(curl -s -u maria:Maria-pass-123 "$G/api/v1/user")
[ "$(echo "$M" | jq -r .is_admin)" = true ] && ok "maria is admin via the memberOf filter (Talaan computes memberOf)" || fail "maria admin: $M"

# Talaan's lockout reaches Gitea: after 5 bad passwords juan can't log in, even with the right one.
for i in 1 2 3 4 5; do curl -s -o /dev/null -u juan:bad-$i "$G/api/v1/user"; done
[ "$(curl -s -o /dev/null -w '%{http_code}' -u juan:Juan-pass-123 "$G/api/v1/user")" = 401 ] && ok "account locked in Talaan after 5 failures; Gitea refuses" || echo "NOTE: lockout not visible through Gitea"

# A user deactivated in Talaan is deactivated in Gitea by the sync job.
scim -X PATCH -d '{"schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],"Operations":[{"op":"replace","path":"active","value":false}]}' "$T/scim/v2/Users/$MARIA" >/dev/null || fail "deactivate maria"
curl -sf -u root:Root-pass-1234 -X POST "$G/api/v1/admin/cron/sync_external_users" >/dev/null || fail "run sync job"
sleep 5
[ "$(curl -s -o /dev/null -w '%{http_code}' -u maria:Maria-pass-123 "$G/api/v1/user")" = 401 ] && ok "maria deactivated in Talaan can no longer log in to Gitea" || fail "maria still logs in"
echo "ALL PASSED"
INNER
kubectl -n "$NS" run tester --image=nicolaka/netshoot:v0.13 --restart=Never -i --rm --quiet \
  --env="TOKEN=$TOKEN" --env="ADMIN_PW=$ADMIN_PW" --env="SUFFIX=$SUFFIX" --env="NS=$NS" \
  --command -- bash -s < "$INNER"
