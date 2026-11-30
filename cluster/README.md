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
| `raft-test.sh` | Talaan itself: a 3-member Raft cluster (`cluster.enabled`) | forming, one leader seen by all, follower writes (SCIM 503, LDAP referral), a hard kill of the leader during writes (no acknowledged write lost), the PDB, a founder that lost its volume refusing on EVERY restart, the other two keep serving, then its replacement under a new id (`cluster.ordinalIds` + `talaan cluster add`) with the write pause measured and its data equal to the others'; with `PARTITION=1` (Talaan >= 0.4.3) the wiped founder is first cut off from its peers by a NetworkPolicy and must wait for a majority, never forming a cluster of its own |
| `migrate-openldap-test.sh` | OpenLDAP (Alpine slapd) → `talaan-migrate` (from crates.io) → Talaan | `{SSHA}`, `{CRYPT}$6$` and `{MD5}` users and a group; the dry-run report (password fates), the write and an idempotent re-run, logins with the old passwords, `{MD5}` refused, the hash upgraded to Argon2id at the first login, group members on the new suffix |

Settings: `NS` (namespace), `CHART_VERSION` (default: latest), `STORAGE_CLASS`. Every script also takes
`CHART` (a chart reference or a packaged `.tgz`, e.g. an unreleased chart); `raft-test.sh` and
`migrate-openldap-test.sh` also take `IMAGE_TAG`;
`migrate-openldap-test.sh` takes `MIGRATE_VERSION` (default 0.4.0) and builds it in a pod (2 GiB). `raft-test.sh` takes
`PARTITION=1` (Talaan >= 0.4.3) and `DNS_IP` (the node-local DNS cache the cut-off pod may still reach,
default `169.254.25.10`); `authentik-test.sh` takes `KEEP=1` (keep the namespace for inspection). `sssd-test.sh`
also needs `openssl` where it runs, and the cluster must reach Debian's package mirrors.

A new script follows the same shape: `trap cleanup EXIT` that deletes the namespace, the client
inside the cluster (service DNS names), `PASS:`/`FAIL:` lines, and `ALL PASSED` at the end.
Never point one at a namespace that holds anything real.
