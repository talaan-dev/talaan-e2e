# Integration tests on a real Kubernetes cluster

Each script installs Talaan from the published Helm chart and the tool under test into a
**throwaway namespace**, runs the checks from a pod inside the cluster, and deletes the
namespace at the end, pass or fail. Run them where `kubectl` and `helm` reach the cluster.

| Script | Tool | Checks |
|---|---|---|
| `keycloak-test.sh` | Keycloak 26 (LDAP user federation, writable) | connection, full and changed-users sync, group mapper, login and wrong password, user created in Keycloak lands in Talaan, password reset via Password Modify, edits written back with the actor in history |
| `gitea-test.sh` | Gitea 1.22 (LDAP via BindDN, set up with `gitea admin auth add-ldap`) | login creates the account, mail and name mapped, admin through a `memberOf` filter, wrong password, Talaan's lockout reaches Gitea, a user deactivated in Talaan can't log in |
| `grafana-test.sh` | Grafana 11.3 (`ldap.toml`) | LDAP status, login over basic auth, mail and name, roles from groups via `memberOf` (Admin, Editor, else Viewer), wrong password, removal from a group lowers the role at the next login, admin LDAP lookup |
| `sssd-test.sh` | SSSD on Debian 12 (Linux logins) | Talaan refusing binds without TLS, StartTLS with a throwaway CA, posixAccount/posixGroup added over LDAP, `getent passwd`/`group`, `id`, PAM login and wrong password via `pamtester`, account check |
| `nextcloud-test.sh` | Nextcloud 30 (`user_ldap`, set up with `occ ldap:*`) | `occ ldap:test-config`, login with the uid as the Nextcloud user name and entryUUID as its id, mail and display name, group from Talaan, wrong password, admin search before first login, a user deactivated in Talaan can't log in |
| `authentik-test.sh` | Authentik 2024.12 (LDAP source, built-in mappings) | source created over the API, `ak ldap_sync`, user with mail, name and DN, group with its member, login through the default authentication flow (password checked against Talaan), wrong password |

Settings: `NS` (namespace), `CHART_VERSION` (default: latest), `STORAGE_CLASS`. `sssd-test.sh`
also needs `openssl` where it runs, and the cluster must reach Debian's package mirrors.

A new script follows the same shape: `trap cleanup EXIT` that deletes the namespace, the client
inside the cluster (service DNS names), `PASS:`/`FAIL:` lines, and `ALL PASSED` at the end.
Never point one at a namespace that holds anything real.
