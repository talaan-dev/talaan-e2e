# Integration tests on a real Kubernetes cluster

Each script installs Talaan from the published Helm chart and the tool under test into a
**throwaway namespace**, runs the checks from a pod inside the cluster, and deletes the
namespace at the end, pass or fail. Run them where `kubectl` and `helm` reach the cluster.

| Script | Tool | Checks |
|---|---|---|
| `keycloak-test.sh` | Keycloak 26 (LDAP user federation, writable) | connection, full and changed-users sync, group mapper, login and wrong password, user created in Keycloak lands in Talaan, password reset via Password Modify, edits written back with the actor in history |

Settings: `NS` (namespace), `CHART_VERSION` (default: latest), `STORAGE_CLASS`.

A new script follows the same shape: `trap cleanup EXIT` that deletes the namespace, the client
inside the cluster (service DNS names), `PASS:`/`FAIL:` lines, and `ALL PASSED` at the end.
Never point one at a namespace that holds anything real.
