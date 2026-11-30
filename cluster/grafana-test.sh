#!/usr/bin/env bash
# Throwaway integration test: Talaan (published Helm chart) + Grafana LDAP login and role mapping.
# Everything lives in namespace $NS and is deleted at the end, pass or fail.
# Run where kubectl and helm reach the cluster. CHART_VERSION picks the chart (default: latest);
# STORAGE_CLASS the volume class. Never point it at a namespace that holds anything real.
set -uo pipefail
NS=${NS:-talaan-grafana-test}
STORAGE_CLASS=${STORAGE_CLASS:-ceph-rbd-infra-k8s}
INNER=$(mktemp)
SUFFIX="dc=example,dc=org"
ADMIN_PW="grafana-test-admin-$(date +%s)"
TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
GF_PW="Gf-admin-$(date +%s)"
cleanup() {
  echo "--- grafana log (LDAP related):"; kubectl -n "$NS" logs deploy/grafana 2>/dev/null | grep -iE "ldap" | tail -12 | cut -c1-300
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

# Grafana's ldap.toml holds the bind password, so it goes in a Secret.
kubectl -n "$NS" create secret generic grafana-ldap --from-file=ldap.toml=/dev/stdin >/dev/null <<EOF || fail "ldap.toml secret"
[[servers]]
host = "talaan.$NS.svc"
port = 389
use_ssl = false
start_tls = false
bind_dn = "cn=admin,$SUFFIX"
bind_password = "$ADMIN_PW"
search_filter = "(uid=%s)"
search_base_dns = ["ou=people,$SUFFIX"]

[servers.attributes]
username = "uid"
name = "givenName"
surname = "sn"
email = "mail"
member_of = "memberOf"

[[servers.group_mappings]]
group_dn = "cn=grafana-admins,ou=groups,$SUFFIX"
org_role = "Admin"

[[servers.group_mappings]]
group_dn = "cn=grafana-editors,ou=groups,$SUFFIX"
org_role = "Editor"

[[servers.group_mappings]]
group_dn = "*"
org_role = "Viewer"
EOF
kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: { name: grafana }
spec:
  replicas: 1
  selector: { matchLabels: { app: grafana } }
  template:
    metadata: { labels: { app: grafana } }
    spec:
      containers:
        - name: grafana
          image: grafana/grafana:11.3.0
          env:
            - { name: GF_AUTH_LDAP_ENABLED, value: "true" }
            - { name: GF_AUTH_LDAP_CONFIG_FILE, value: /etc/grafana-ldap/ldap.toml }
            - { name: GF_AUTH_LDAP_ALLOW_SIGN_UP, value: "true" }
            - { name: GF_SECURITY_ADMIN_PASSWORD, value: "$GF_PW" }
            - { name: GF_LOG_FILTERS, value: "ldap:debug" }
          ports: [{ containerPort: 3000 }]
          volumeMounts: [{ name: ldap, mountPath: /etc/grafana-ldap, readOnly: true }]
          resources: { requests: { memory: 256Mi }, limits: { memory: 512Mi } }
      volumes: [{ name: ldap, secret: { secretName: grafana-ldap } }]
---
apiVersion: v1
kind: Service
metadata: { name: grafana }
spec:
  selector: { app: grafana }
  ports: [{ port: 3000, targetPort: 3000 }]
EOF
kubectl -n "$NS" rollout status statefulset/talaan --timeout=180s >/dev/null || fail "talaan did not start"
kubectl -n "$NS" rollout status deploy/grafana --timeout=300s >/dev/null || fail "grafana did not start"
ok "talaan $(kubectl -n "$NS" get pod talaan-0 -o jsonpath='{.spec.containers[0].image}') and grafana running"

cat > "$INNER" <<'INNER'
T=http://talaan:8080; G=http://grafana:3000
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "PASS: $*"; }
for i in $(seq 1 60); do curl -sf "$G/api/health" >/dev/null && break; sleep 2; done
scim() { curl -sf -H "Authorization: Bearer $TOKEN" -H 'content-type: application/scim+json' "$@"; }
JUAN=$(scim -d '{"userName":"juan","name":{"givenName":"Juan","familyName":"Dela Cruz"},"emails":[{"value":"juan@example.org"}],"password":"Juan-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed juan"
MARIA=$(scim -d '{"userName":"maria","name":{"givenName":"Maria","familyName":"Clara"},"emails":[{"value":"maria@example.org"}],"password":"Maria-pass-123"}' $T/scim/v2/Users | jq -r .id) || fail "seed maria"
ADMINS=$(scim -d "{\"displayName\":\"grafana-admins\",\"members\":[{\"value\":\"$MARIA\"}]}" $T/scim/v2/Groups | jq -r .id) || fail "seed admins"
scim -d "{\"displayName\":\"grafana-editors\",\"members\":[{\"value\":\"$JUAN\"}]}" $T/scim/v2/Groups >/dev/null || fail "seed editors"
ok "seeded juan (grafana-editors) and maria (grafana-admins) over SCIM"

# Grafana's own check: the LDAP server is reachable with the bind DN.
ST=$(curl -s -u "admin:$GF_PW" "$G/api/admin/ldap/status")
echo "$ST" | jq -e '.[0].available == true' >/dev/null && ok "Grafana LDAP status: available" || fail "ldap status: $ST"

role() { curl -s -u "$1:$2" "$G/api/user/orgs" | jq -r '.[0].role // empty'; }
U=$(curl -s -u juan:Juan-pass-123 "$G/api/user")
[ "$(echo "$U" | jq -r .login)" = juan ] && ok "login as juan (basic auth checked against Talaan)" || fail "login juan: $U"
[ "$(echo "$U" | jq -r .email)" = juan@example.org ] && ok "mail mapped" || fail "email: $U"
[ "$(echo "$U" | jq -r .name)" = "Juan Dela Cruz" ] && ok "name mapped from givenName + sn" || echo "NOTE: name is '$(echo "$U" | jq -r .name)'"
[ "$(role juan Juan-pass-123)" = Editor ] && ok "juan is Editor (grafana-editors via memberOf)" || fail "juan role: $(role juan Juan-pass-123)"
[ "$(role maria Maria-pass-123)" = Admin ] && ok "maria is Admin (grafana-admins via memberOf)" || fail "maria role"
[ "$(curl -s -o /dev/null -w '%{http_code}' -u juan:wrong-password "$G/api/user")" = 401 ] && ok "wrong password refused" || fail "wrong password accepted"

# Group changes in Talaan apply at the next login.
scim -X PATCH -d "{\"schemas\":[\"urn:ietf:params:scim:api:messages:2.0:PatchOp\"],\"Operations\":[{\"op\":\"remove\",\"path\":\"members[value eq \\\"$MARIA\\\"]\"}]}" "$T/scim/v2/Groups/$ADMINS" >/dev/null || fail "remove maria from admins"
[ "$(role maria Maria-pass-123)" = Viewer ] && ok "maria removed from grafana-admins in Talaan is Viewer at next login" || fail "maria role after removal: $(role maria Maria-pass-123)"

# Grafana's LDAP debug view reads the same user through Talaan.
D=$(curl -s -u "admin:$GF_PW" "$G/api/admin/ldap/juan")
echo "$D" | jq -e '.login.ldapValue == "juan"' >/dev/null && ok "Grafana admin LDAP lookup of juan" || echo "NOTE: ldap lookup answered: $(echo "$D" | head -c 300)"
echo "ALL PASSED"
INNER
kubectl -n "$NS" run tester --image=nicolaka/netshoot:v0.13 --restart=Never -i --rm --quiet \
  --env="TOKEN=$TOKEN" --env="ADMIN_PW=$ADMIN_PW" --env="SUFFIX=$SUFFIX" --env="NS=$NS" --env="GF_PW=$GF_PW" \
  --command -- bash -s < "$INNER"
