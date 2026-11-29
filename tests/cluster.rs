//! A three-member Raft cluster of real servers in one process, over real HTTP: it forms by
//! itself, writes go through the leader, followers refer, and a lockout applies everywhere.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};
use talaan::{
    config::{ClusterConfig, ClusterMember, Config},
    server,
};

const BASE: &str = "dc=cluster,dc=test";
const PW: &str = "cluster-admin-pw";
const TOKEN: &str = "cluster-api-token-cluster-api-token";
const SECRET: &str = "cluster-secret-cluster-secret-0123";

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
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

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_cluster_forms_refers_writes_to_the_leader_and_locks_everywhere() {
    let ports: Vec<(u16, u16)> = (0..3).map(|_| (free_port(), free_port())).collect();
    let members: BTreeMap<String, ClusterMember> = ports
        .iter()
        .enumerate()
        .map(|(i, (http, ldap))| {
            (
                (i + 1).to_string(),
                ClusterMember {
                    raft_url: format!("http://127.0.0.1:{http}"),
                    ldap_url: format!("ldap://127.0.0.1:{ldap}"),
                    api_url: format!("http://127.0.0.1:{http}"),
                },
            )
        })
        .collect();
    let dirs: Vec<_> = (0..3).map(|_| tempfile::tempdir().unwrap()).collect();
    let mut running = vec![];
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
        cfg.cluster = Some(ClusterConfig {
            id: Some(i as u64 + 1),
            secret: Some(SECRET.into()),
            secret_file: None,
            snapshot_every: None,
            join: false,
            members: members.clone(),
        });
        cfg.resolve().unwrap();
        running.push(server::start(&cfg).await.unwrap());
    }
    let http = reqwest::Client::new();
    let url = |i: usize| format!("http://127.0.0.1:{}", ports[i].0);

    // It forms and elects a leader with no command run.
    let leader = until("a leader", async || {
        let r = http
            .get(format!("{}/raft/status", url(0)))
            .bearer_auth(SECRET)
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
