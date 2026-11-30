# talaan-e2e

End-to-end tests and the load test for [Talaan](https://github.com/talaan-dev/talaan).

## End-to-end tests

They start real Talaan servers in-process and drive them with real clients: LDAP (including
StartTLS with certificate checks, raw SASL PLAIN over LDAPS, paged results, Password Modify,
modify DN), HTTP and SCIM (including Entra/Okta-style PATCH). Covered: indexes at 5,000 entries,
renames with group references, access rules, login lockout and rate limits, a primary with a
read replica, several naming contexts, Keycloak's LDAP federation queries, independent webhook
receivers, time travel, history, metrics, backup with point-in-time restore, and a three-member
Raft cluster (formation, referrals, cluster-wide lockout).

## Integration tests on a real cluster

[`cluster/`](cluster) holds scripts that install Talaan from the published chart next to a real
tool in a throwaway namespace, check it end to end, and delete the namespace: Keycloak, SSSD,
Gitea, Grafana, Authentik and Nextcloud. See [cluster/README.md](cluster/README.md).

```sh
cargo test
```

The server under test is pinned in `Cargo.toml` (`talaan` git tag). To test a local checkout,
add to `.cargo/config.toml` (not committed):

```toml
[patch."https://github.com/talaan-dev/talaan"]
talaan = { path = "../talaan" }
```

## Load test

`bench` measures a running server over the network with a real LDAP client: durable adds,
concurrent searches, concurrent binds (Argon2id) and time-travel searches, with throughput and
p50/p95/p99 latency.

```sh
export TALAAN_ADMIN_PASSWORD='bench-admin-password'
TALAAN_DATA_DIR=$(mktemp -d) talaan &          # the server to measure
cargo run --release --bin bench -- --url ldap://127.0.0.1:3389 \
  --suffix dc=example,dc=org --users 1000 --with-passwords 50 --concurrency 16 --seconds 10
```

Use a fresh data directory each time: the test adds users named `bench0`, `bench1`, ...
Published results and the method: [Speed tests](https://github.com/talaan-dev/docs/blob/main/performance/benchmarks.md).

License: Apache-2.0
