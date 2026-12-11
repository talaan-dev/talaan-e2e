//! A three-member Raft cluster of real servers in one process, over real HTTP: it forms by
//! itself, writes go through the leader, followers refer, and a lockout applies everywhere.

use std::time::{Duration, Instant};
use talaan::{
    config::{ClusterConfig, Config},
    server,
};

const BASE: &str = "dc=cluster,dc=test";
const PW: &str = "cluster-admin-pw";
const TOKEN: &str = "cluster-api-token-cluster-api-token";
const SECRET: &str = "cluster-secret-cluster-secret-0123";
/// Cluster mode needs `paging_key_file`: the same bytes on every member.
const PAGING_KEY: &str = "cluster-paging-key-cluster-paging-key-0123";

/// `n` distinct free ports. The probe listeners stay open until all are picked, so one call never
/// returns the same port twice. Another process can still take one before the server binds it:
/// `start_cluster` retries that case with fresh ports.
fn free_ports(n: usize) -> Vec<u16> {
    let held: Vec<_> = (0..n)
        .map(|_| std::net::TcpListener::bind("127.0.0.1:0").unwrap())
        .collect();
    held.iter()
        .map(|l| l.local_addr().unwrap().port())
        .collect()
}

async fn until<T>(what: &str, mut f: impl AsyncFnMut() -> Option<T>) -> T {
    let start = Instant::now();
    loop {
        if let Some(v) = f().await {
            return v;
        }
        assert!(
            start.elapsed() < Duration::from_secs(20),
            "timed out waiting for {what}"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// Three members on fresh ports. A cluster's members must know each other's addresses before any
/// starts, so the ports can't come from binding :0. If a port was taken between picking and
/// binding (talaan-e2e#11), try again with new ones; a partial attempt's members keep running on
/// their own ports and data directories, apart from the new cluster. Each attempt has its own
/// cluster secret: if a stale member's peer port is handed out again, its Raft traffic is refused.
async fn start_cluster() -> (
    Vec<(u16, u16)>,
    String,
    Vec<server::Running>,
    Vec<tempfile::TempDir>,
) {
    for attempt in 1..=3 {
        let p = free_ports(6);
        let ports: Vec<(u16, u16)> = (0..3).map(|i| (p[2 * i], p[2 * i + 1])).collect();
        let secret = format!("{SECRET}-{attempt}");
        match try_start(&ports, &secret).await {
            Ok((running, dirs)) => return (ports, secret, running, dirs),
            Err(e) if e.contains("in use") && attempt < 3 => {
                eprintln!("attempt {attempt}: a port was taken meanwhile ({e}); retrying");
            }
            Err(e) => panic!("cluster start: {e}"),
        }
    }
    unreachable!()
}

async fn try_start(
    ports: &[(u16, u16)],
    secret: &str,
) -> Result<(Vec<server::Running>, Vec<tempfile::TempDir>), String> {
    // Built through serde: ClusterConfig has grown fields that a struct literal would have to
    // list, and each one has its production default when a config leaves it out.
    let members: serde_json::Map<String, serde_json::Value> = ports
        .iter()
        .enumerate()
        .map(|(i, (http, ldap))| {
            (
                (i + 1).to_string(),
                serde_json::json!({
                    "raft_url": format!("http://127.0.0.1:{http}"),
                    "ldap_url": format!("ldap://127.0.0.1:{ldap}"),
                    "api_url": format!("http://127.0.0.1:{http}"),
                }),
            )
        })
        .collect();
    let dirs: Vec<_> = (0..3).map(|_| tempfile::tempdir().unwrap()).collect();
    let mut cfgs = vec![];
    for (i, (http, ldap)) in ports.iter().enumerate() {
        let mut cfg = Config {
            suffix: BASE.into(),
            data_dir: dirs[i].path().into(),
            ..Config::default()
        };
        cfg.ldap.listen = format!("127.0.0.1:{ldap}");
        cfg.http.listen = format!("127.0.0.1:{http}");
        cfg.admin_password = Some(PW.into());
        cfg.api_token = Some(TOKEN.into());
        cfg.security.account_lockout_failures = 3;
        let key = dirs[i].path().join("paging.key");
        std::fs::write(&key, PAGING_KEY).unwrap();
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600)).unwrap();
        }
        cfg.ldap.paging_key_file = Some(key);
        cfg.cluster = Some(
            serde_json::from_value::<ClusterConfig>(serde_json::json!({
                "id": i as u64 + 1,
                "secret": secret,
                "members": members,
                // Loopback test only: Raft over plain HTTP on the HTTP port, opted in knowingly.
                "legacy_raft_on_http_port": true,
                // This test checks the referral (503 / LDAP referral), not forwarding (the default).
                "forward_writes": false,
            }))
            .unwrap(),
        );
        cfg.resolve().unwrap();
        cfgs.push(cfg);
    }
    // Start together: a member refuses to found a cluster until a majority of the others answers.
    let running = futures::future::try_join_all(
        cfgs.iter()
            .map(|cfg| async move { server::start(cfg).await.map_err(|e| e.to_string()) }),
    )
    .await?;
    Ok((running, dirs))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_cluster_forms_refers_writes_to_the_leader_and_locks_everywhere() {
    let (ports, secret, running, _dirs) = start_cluster().await;
    let http = reqwest::Client::new();
    let url = |i: usize| format!("http://127.0.0.1:{}", ports[i].0);

    // It forms and elects a leader with no command run.
    let leader = until("a leader", async || {
        let r = http
            .get(format!("{}/raft/status", url(0)))
            .bearer_auth(&secret)
            .send()
            .await
            .ok()?;
        let st: serde_json::Value = r.json().await.ok()?;
        st["leader"].as_u64().map(|l| l as usize - 1)
    })
    .await;
    let follower = (leader + 1) % 3;
    // Every member gets the base entries, though only the leader could write them.
    for r in &running {
        let d = r.directory.clone();
        until("the base entries", async || {
            d.store()
                .get(&format!("ou=people,{BASE}"))
                .unwrap()
                .map(|_| ())
        })
        .await;
    }

    let add = async |i: usize, user: &str| {
        http.post(format!("{}/scim/v2/Users", url(i)))
            .bearer_auth(TOKEN)
            .header("content-type", "application/scim+json")
            .body(
                serde_json::json!({
                    "schemas": ["urn:ietf:params:scim:schemas:core:2.0:User"],
                    "userName": user,
                    "name": {"givenName": "A", "familyName": "B"},
                    "password": format!("{user}-password-1"),
                })
                .to_string(),
            )
            .send()
            .await
            .unwrap()
            .status()
            .as_u16()
    };
    assert_eq!(add(leader, "ana").await, 201);
    assert_eq!(
        add(follower, "bob").await,
        503,
        "a follower refers writes to the leader"
    );
    for r in &running {
        let d = r.directory.clone();
        until("ana on every member", async || {
            d.store()
                .get(&format!("uid=ana,ou=people,{BASE}"))
                .unwrap()
                .map(|_| ())
        })
        .await;
    }

    // Failed logins on a follower lock the account on every member.
    let login = async |i: usize, pw: &str| {
        http.get(format!("{}/api/v1/search", url(i)))
            .basic_auth("ana", Some(pw))
            .query(&[("base", BASE), ("filter", "(uid=ana)")])
            .send()
            .await
            .unwrap()
            .status()
            .as_u16()
    };
    assert_eq!(login(follower, "ana-password-1").await, 200);
    for _ in 0..3 {
        assert_eq!(login(follower, "wrong").await, 401);
    }
    for i in 0..3 {
        until("the lock on every member", async || {
            (login(i, "ana-password-1").await == 429).then_some(())
        })
        .await;
    }
    // Every member holds the same log.
    let logs: Vec<_> = running
        .iter()
        .map(|r| r.directory.store().events_after(0, 1000).unwrap())
        .collect();
    assert_eq!(logs[0], logs[1]);
    assert_eq!(logs[1], logs[2]);
}
