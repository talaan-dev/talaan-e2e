//! v0.2 features, end to end with real clients: indexes, renames, paged results, password
//! modify, StartTLS, SASL PLAIN, lockout, throttling, access rules, replication, several
//! naming contexts, and the query pattern Keycloak's LDAP federation uses.

use futures::{SinkExt, StreamExt};
use ldap3::adapters::{EntriesOnly, PagedResults};
use ldap3::exop::{PasswordModify, PasswordModifyResp, WhoAmI};
use ldap3::{Ldap, LdapConnAsync, LdapConnSettings, Mod, Scope, SearchEntry};
use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};
use talaan::{config::Config, server};
use talaan_core::{Entry, Principal};

const PW: &str = "correct-horse-battery";
const TOKEN: &str = "0123456789abcdef0123456789abcdef";
const BASE: &str = "dc=talaan,dc=test";
const PEOPLE: &str = "ou=people,dc=talaan,dc=test";
const ADMIN: &str = "cn=admin,dc=talaan,dc=test";

async fn boot_with(dir: &Path, f: impl FnOnce(&mut Config)) -> server::Running {
    let mut cfg = Config {
        suffix: BASE.into(),
        data_dir: dir.into(),
        ..Config::default()
    };
    cfg.ldap.listen = "127.0.0.1:0".into();
    cfg.http.listen = "127.0.0.1:0".into();
    cfg.admin_password = Some(PW.into());
    cfg.api_token = Some(TOKEN.into());
    f(&mut cfg);
    cfg.resolve().unwrap();
    server::start(&cfg).await.unwrap()
}

async fn connect(url: &str) -> Ldap {
    let (conn, ld) = LdapConnAsync::new(url).await.unwrap();
    ldap3::drive!(conn);
    ld
}

async fn admin_conn(srv: &server::Running) -> Ldap {
    let mut ld = connect(&format!("ldap://{}", srv.ldap_addr)).await;
    ld.simple_bind(ADMIN, PW).await.unwrap().success().unwrap();
    ld
}

fn set<'a>(v: &[&'a str]) -> HashSet<&'a str> {
    v.iter().copied().collect()
}

fn admin() -> Principal {
    Principal::Admin(ADMIN.into())
}

fn person(uid: &str) -> Entry {
    Entry::new(format!("uid={uid},{PEOPLE}"))
        .with("objectClass", &["inetOrgPerson"])
        .with("cn", &[&format!("User {uid}")])
        .with("sn", &[uid])
        .with("userPassword", &[&format!("{uid}-password")])
}

/// A self-signed certificate for `localhost`, written as PEM files.
fn tls_files(dir: &Path) -> (std::path::PathBuf, std::path::PathBuf, Vec<u8>) {
    let ck = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
    let (cert, key) = (dir.join("tls.crt"), dir.join("tls.key"));
    std::fs::write(&cert, ck.cert.pem()).unwrap();
    std::fs::write(&key, ck.signing_key.serialize_pem()).unwrap();
    (cert, key, ck.cert.der().to_vec())
}

/// A rustls client that trusts exactly that certificate (no verification shortcuts).
fn client_config(der: &[u8]) -> Arc<tokio_rustls::rustls::ClientConfig> {
    let mut roots = tokio_rustls::rustls::RootCertStore::empty();
    roots
        .add(tokio_rustls::rustls::pki_types::CertificateDer::from(
            der.to_vec(),
        ))
        .unwrap();
    Arc::new(
        tokio_rustls::rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth(),
    )
}

#[tokio::test]
async fn indexed_search_stays_fast_on_a_large_directory() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |_| {}).await;
    let d = srv.directory.clone();
    let n = 5_000;
    tokio::task::spawn_blocking(move || {
        for i in 0..n {
            let e = Entry::new(format!("uid=u{i},{PEOPLE}"))
                .with("objectClass", &["inetOrgPerson"])
                .with("cn", &["Test User"])
                .with("sn", &["S"])
                .with("mail", &[&format!("u{i}@x.test")]);
            d.add(&admin(), e).unwrap();
        }
    })
    .await
    .unwrap();
    let mut ld = admin_conn(&srv).await;
    let t = Instant::now();
    for i in (0..n).step_by(25) {
        let (rs, _) = ld
            .search(
                BASE,
                Scope::Subtree,
                &format!("(&(objectClass=inetOrgPerson)(uid=u{i}))"),
                vec!["mail"],
            )
            .await
            .unwrap()
            .success()
            .unwrap();
        assert_eq!(rs.len(), 1);
    }
    let per = t.elapsed() / (n / 25) as u32;
    // A full scan of 5,000 entries takes tens of milliseconds; the index answers in about one.
    assert!(
        per < Duration::from_millis(15),
        "indexed search took {per:?}"
    );
    // Unindexed attribute still works (scans the subtree), just slower.
    let (rs, _) = ld
        .search(PEOPLE, Scope::OneLevel, "(sn=S)", vec!["1.1"])
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), n);
}

#[tokio::test]
async fn modify_dn_moves_entries_and_fixes_group_members() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |_| {}).await;
    let mut ld = admin_conn(&srv).await;
    ld.add(
        &format!("uid=ana,{PEOPLE}"),
        vec![
            ("objectClass", set(&["inetOrgPerson"])),
            ("cn", set(&["Test User"])),
            ("sn", set(&["Reyes"])),
        ],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    ld.add(
        "ou=staff,dc=talaan,dc=test",
        vec![("objectClass", set(&["organizationalUnit"]))],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    ld.add(
        "cn=team,ou=groups,dc=talaan,dc=test",
        vec![
            ("objectClass", set(&["groupOfNames"])),
            ("member", set(&["uid=ana,ou=people,dc=talaan,dc=test"])),
        ],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    // Rename and move in one operation.
    ld.modifydn(
        &format!("uid=ana,{PEOPLE}"),
        "uid=ana.reyes",
        true,
        Some("ou=staff,dc=talaan,dc=test"),
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    let (rs, _) = ld
        .search(
            "ou=staff,dc=talaan,dc=test",
            Scope::OneLevel,
            "(uid=ana.reyes)",
            vec!["uid"],
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(
        SearchEntry::construct(rs[0].clone()).attrs["uid"],
        vec!["ana.reyes"],
        "old RDN value removed"
    );
    let (g, _) = ld
        .search(
            "cn=team,ou=groups,dc=talaan,dc=test",
            Scope::Base,
            "(objectClass=*)",
            vec!["member"],
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(
        SearchEntry::construct(g[0].clone()).attrs["member"],
        vec!["uid=ana.reyes,ou=staff,dc=talaan,dc=test"]
    );
    assert_eq!(
        ld.modifydn(&format!("uid=ghost,{PEOPLE}"), "uid=x", true, None)
            .await
            .unwrap()
            .rc,
        32
    );
}

#[tokio::test]
async fn paged_results_return_every_entry_once() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |_| {}).await;
    for i in 0..7 {
        srv.directory
            .add(&admin(), person(&format!("p{i}")))
            .unwrap();
    }
    let mut ld = admin_conn(&srv).await;
    let adapters: Vec<Box<dyn ldap3::adapters::Adapter<_, _>>> =
        vec![Box::new(EntriesOnly::new()), Box::new(PagedResults::new(3))];
    let mut stream = ld
        .streaming_search_with(
            adapters,
            PEOPLE,
            Scope::OneLevel,
            "(objectClass=person)",
            vec!["uid"],
        )
        .await
        .unwrap();
    let mut seen = HashSet::new();
    while let Some(e) = stream.next().await.unwrap() {
        assert!(
            seen.insert(SearchEntry::construct(e).dn),
            "no duplicates across pages"
        );
    }
    stream.finish().await.success().unwrap();
    assert_eq!(seen.len(), 7);
}

#[tokio::test]
async fn password_modify_extended_operation() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |_| {}).await;
    srv.directory.add(&admin(), person("ben")).unwrap();
    let url = format!("ldap://{}", srv.ldap_addr);
    // The user changes their own password (ldappasswd -A -S).
    let mut me = connect(&url).await;
    me.simple_bind(&format!("uid=ben,{PEOPLE}"), "ben-password")
        .await
        .unwrap()
        .success()
        .unwrap();
    me.extended(PasswordModify {
        user_id: None,
        old_pass: Some("ben-password"),
        new_pass: Some("ben-new-password"),
    })
    .await
    .unwrap()
    .success()
    .unwrap();
    let mut check = connect(&url).await;
    check
        .simple_bind(&format!("uid=ben,{PEOPLE}"), "ben-new-password")
        .await
        .unwrap()
        .success()
        .unwrap();
    // The admin resets it; the server generates the new one.
    let mut ad = admin_conn(&srv).await;
    let (exop, _) = ad
        .extended(PasswordModify {
            user_id: Some("uid=ben,ou=people,dc=talaan,dc=test"),
            old_pass: None,
            new_pass: None,
        })
        .await
        .unwrap()
        .success()
        .unwrap();
    let generated = exop.parse::<PasswordModifyResp>().gen_pass;
    assert!(generated.len() >= 20);
    connect(&url)
        .await
        .simple_bind(&format!("uid=ben,{PEOPLE}"), &generated)
        .await
        .unwrap()
        .success()
        .unwrap();
}

#[tokio::test]
async fn starttls_required_for_password_binds() {
    let tmp = tempfile::tempdir().unwrap();
    let (cert, key, der) = tls_files(tmp.path());
    let srv = boot_with(tmp.path(), |c| {
        c.ldap.tls_cert = Some(cert);
        c.ldap.tls_key = Some(key);
        c.security.require_tls_for_bind = true;
    })
    .await;
    let port = srv.ldap_addr.port();
    // Plain text: refused with confidentialityRequired.
    let mut plain = connect(&format!("ldap://127.0.0.1:{port}")).await;
    assert_eq!(plain.simple_bind(ADMIN, PW).await.unwrap().rc, 13);
    // StartTLS, verifying the certificate properly.
    let settings = LdapConnSettings::new()
        .set_starttls(true)
        .set_config(client_config(&der));
    let (conn, mut tls) =
        LdapConnAsync::with_settings(settings, &format!("ldap://localhost:{port}"))
            .await
            .unwrap();
    ldap3::drive!(conn);
    tls.simple_bind(ADMIN, PW).await.unwrap().success().unwrap();
    let (exop, _) = tls.extended(WhoAmI).await.unwrap().success().unwrap();
    assert_eq!(exop.val.unwrap(), format!("dn:{ADMIN}").into_bytes());
    // The root DSE advertises it.
    let (rs, _) = tls
        .search(
            "",
            Scope::Base,
            "(objectClass=*)",
            vec!["supportedExtension", "supportedSASLMechanisms"],
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    let dse = SearchEntry::construct(rs[0].clone());
    assert!(dse.attrs["supportedExtension"].contains(&"1.3.6.1.4.1.1466.20037".to_string()));
    assert_eq!(dse.attrs["supportedSASLMechanisms"], vec!["PLAIN"]);
}

#[tokio::test]
async fn sasl_plain_over_ldaps() {
    use ldap3_proto::proto::{
        LdapBindCred, LdapBindRequest, LdapMsg, LdapOp, LdapResultCode, SaslCredentials,
    };
    let tmp = tempfile::tempdir().unwrap();
    let (cert, key, der) = tls_files(tmp.path());
    let srv = boot_with(tmp.path(), |c| {
        c.ldap.tls_cert = Some(cert);
        c.ldap.tls_key = Some(key);
        c.ldap.ldaps_listen = Some("127.0.0.1:0".into());
    })
    .await;
    srv.directory.add(&admin(), person("cora")).unwrap();
    let tcp = tokio::net::TcpStream::connect(srv.ldaps_addr.unwrap())
        .await
        .unwrap();
    let name = tokio_rustls::rustls::pki_types::ServerName::try_from("localhost").unwrap();
    let tls = tokio_rustls::TlsConnector::from(client_config(&der))
        .connect(name, tcp)
        .await
        .unwrap();
    let mut framed = tokio_util::codec::Framed::new(tls, ldap3_proto::LdapCodec::default());
    let bind = |id, creds: &[u8]| LdapMsg {
        msgid: id,
        op: LdapOp::BindRequest(LdapBindRequest {
            version: 3,
            dn: String::new(),
            cred: LdapBindCred::SASL(SaslCredentials {
                mechanism: "PLAIN".into(),
                credentials: creds.to_vec(),
            }),
        }),
        ctrl: vec![],
    };
    let code = |m: LdapMsg| match m.op {
        LdapOp::BindResponse(r) => r.res.code,
        other => panic!("unexpected {other:?}"),
    };
    framed
        .send(bind(1, b"\0cora\0cora-password"))
        .await
        .unwrap();
    assert_eq!(
        code(framed.next().await.unwrap().unwrap()),
        LdapResultCode::Success
    );
    framed.send(bind(2, b"\0cora\0wrong")).await.unwrap();
    assert_eq!(
        code(framed.next().await.unwrap().unwrap()),
        LdapResultCode::InvalidCredentials
    );
}

#[tokio::test]
async fn failed_logins_lock_and_requests_are_throttled() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |c| {
        c.security.account_lockout_failures = 3;
        c.security.account_lockout_seconds = 60;
    })
    .await;
    srv.directory.add(&admin(), person("dan")).unwrap();
    let mut ld = connect(&format!("ldap://{}", srv.ldap_addr)).await;
    for _ in 0..3 {
        assert_eq!(
            ld.simple_bind(&format!("uid=dan,{PEOPLE}"), "wrong")
                .await
                .unwrap()
                .rc,
            49
        );
    }
    let locked = ld
        .simple_bind(&format!("uid=dan,{PEOPLE}"), "dan-password")
        .await
        .unwrap();
    assert_eq!(locked.rc, 51, "busy while locked: {}", locked.text);

    // Per-IP rate limit, shared by LDAP and HTTP.
    let tmp2 = tempfile::tempdir().unwrap();
    let limited = boot_with(tmp2.path(), |c| {
        c.limits.requests_per_second_per_ip = 1.0;
        c.limits.burst = 2.0;
    })
    .await;
    let http = reqwest::Client::new();
    let url = format!("http://{}/scim/v2/Users", limited.http_addr.unwrap());
    let codes: Vec<u16> =
        futures::future::join_all((0..4).map(|_| http.get(&url).bearer_auth(TOKEN).send()))
            .await
            .into_iter()
            .map(|r| r.unwrap().status().as_u16())
            .collect();
    assert!(codes.contains(&429), "{codes:?}");
    let r = http.get(&url).bearer_auth(TOKEN).send().await.unwrap();
    if r.status() == 429 {
        assert!(r.headers().get("retry-after").is_some());
    }
}

#[tokio::test]
async fn access_rules_from_config() {
    use talaan::config::AclRuleConfig;
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |c| {
        c.acl = vec![
            AclRuleConfig {
                subtree: PEOPLE.into(),
                who: "group:cn=helpdesk,ou=groups,dc=talaan,dc=test".into(),
                allow: vec!["write".into()],
                attributes: Some(vec!["telephoneNumber".into()]),
            },
            AclRuleConfig {
                subtree: PEOPLE.into(),
                who: "anonymous".into(),
                allow: vec!["read".into()],
                attributes: Some(vec!["cn".into()]),
            },
        ];
    })
    .await;
    srv.directory.add(&admin(), person("hd")).unwrap();
    srv.directory.add(&admin(), person("emp")).unwrap();
    srv.directory
        .add(
            &admin(),
            Entry::new("cn=helpdesk,ou=groups,dc=talaan,dc=test")
                .with("objectClass", &["groupOfNames"])
                .with("member", &[&format!("uid=hd,{PEOPLE}")]),
        )
        .unwrap();
    let url = format!("ldap://{}", srv.ldap_addr);
    let mut hd = connect(&url).await;
    hd.simple_bind(&format!("uid=hd,{PEOPLE}"), "hd-password")
        .await
        .unwrap()
        .success()
        .unwrap();
    hd.modify(
        &format!("uid=emp,{PEOPLE}"),
        vec![Mod::Replace("telephoneNumber", set(&["+63 2 8888 0000"]))],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    assert_eq!(
        hd.modify(
            &format!("uid=emp,{PEOPLE}"),
            vec![Mod::Replace("mail", set(&["x@y"]))]
        )
        .await
        .unwrap()
        .rc,
        50
    );
    // Anonymous: only cn, only under people.
    let mut anon = connect(&url).await;
    let (rs, _) = anon
        .search(PEOPLE, Scope::OneLevel, "(objectClass=*)", vec!["*"])
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 2);
    let e = SearchEntry::construct(rs[0].clone());
    assert!(e.attrs.contains_key("cn") && !e.attrs.contains_key("sn"));
}

#[tokio::test]
async fn read_replica_follows_the_primary_and_refers_writes() {
    let p_dir = tempfile::tempdir().unwrap();
    let primary = boot_with(p_dir.path(), |_| {}).await;
    primary.directory.add(&admin(), person("eli")).unwrap();
    let r_dir = tempfile::tempdir().unwrap();
    let primary_http = format!("http://{}", primary.http_addr.unwrap());
    let replica = boot_with(r_dir.path(), |c| {
        c.replication.role = "replica".into();
        c.replication.primary_url = Some(primary_http.clone());
        c.replication.token = Some(TOKEN.into());
        c.replication.poll_interval_ms = 50;
    })
    .await;
    let wait_for = |seq: u64| {
        let d = replica.directory.clone();
        async move {
            for _ in 0..100 {
                if d.store().head().unwrap() >= seq {
                    return;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            panic!("replica did not reach seq {seq}");
        }
    };
    wait_for(primary.directory.store().head().unwrap()).await;
    // Users log in and search on the replica.
    let url = format!("ldap://{}", replica.ldap_addr);
    let mut ld = connect(&url).await;
    ld.simple_bind(&format!("uid=eli,{PEOPLE}"), "eli-password")
        .await
        .unwrap()
        .success()
        .unwrap();
    // New changes on the primary arrive.
    primary.directory.add(&admin(), person("fay")).unwrap();
    wait_for(primary.directory.store().head().unwrap()).await;
    let (rs, _) = ld
        .search(PEOPLE, Scope::OneLevel, "(uid=fay)", vec!["uid"])
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 1);
    // Writes are referred to the primary.
    let mut ad = connect(&url).await;
    ad.simple_bind(ADMIN, PW).await.unwrap().success().unwrap();
    let r = ad
        .add(
            &format!("uid=nope,{PEOPLE}"),
            vec![("objectClass", set(&["person"])), ("sn", set(&["N"]))],
        )
        .await
        .unwrap();
    assert_eq!(r.rc, 10, "referral");
    assert!(
        r.refs
            .iter()
            .any(|u| u.starts_with("ldap://127.0.0.1:3389")),
        "{:?}",
        r.refs
    );
    // The replica reports itself up to date.
    let m = reqwest::get(format!("http://{}/metrics", replica.http_addr.unwrap()))
        .await
        .unwrap()
        .text()
        .await
        .unwrap();
    assert!(m.contains("talaan_replication_lag_events 0"), "{m}");
}

#[tokio::test]
async fn several_naming_contexts() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |c| {
        c.additional_suffixes = vec![
            "dc=branch,dc=talaan,dc=test".into(),
            "dc=partner,dc=org".into(),
        ]
    })
    .await;
    let mut ld = admin_conn(&srv).await;
    let (rs, _) = ld
        .search("", Scope::Base, "(objectClass=*)", vec!["namingContexts"])
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(
        SearchEntry::construct(rs[0].clone()).attrs["namingContexts"].len(),
        3
    );
    ld.add(
        "uid=pat,ou=people,dc=partner,dc=org",
        vec![
            ("objectClass", set(&["inetOrgPerson"])),
            ("cn", set(&["Test User"])),
            ("sn", set(&["P"])),
        ],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    let (rs, _) = ld
        .search(
            "dc=partner,dc=org",
            Scope::Subtree,
            "(uid=pat)",
            vec!["1.1"],
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 1);
    // The child domain is part of the parent tree too.
    let (rs, _) = ld
        .search(BASE, Scope::Subtree, "(ou=people)", vec!["1.1"])
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 2, "people under the parent and under the branch");
}

/// The queries Keycloak's LDAP user federation sends (vendor "Other", edit mode WRITABLE).
#[tokio::test]
async fn keycloak_ldap_federation_pattern() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |_| {}).await;
    let mut kc = admin_conn(&srv).await; // Keycloak binds as a service account.
    let users_filter = "(&(objectclass=inetOrgPerson)(objectclass=organizationalPerson))";
    let attrs = vec![
        "uid",
        "cn",
        "sn",
        "mail",
        "entryUUID",
        "createTimestamp",
        "modifyTimestamp",
    ];
    // Keycloak creates a user (register in the realm) with both classes, then sets the password.
    kc.add(
        &format!("uid=kc.user,{PEOPLE}"),
        vec![
            (
                "objectclass",
                set(&["inetOrgPerson", "organizationalPerson"]),
            ),
            ("uid", set(&["kc.user"])),
            ("cn", set(&["KC"])),
            ("sn", set(&["User"])),
        ],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    kc.extended(PasswordModify {
        user_id: Some("uid=kc.user,ou=people,dc=talaan,dc=test"),
        old_pass: None,
        new_pass: Some("kc-password-1"),
    })
    .await
    .unwrap()
    .success()
    .unwrap();
    // A user added elsewhere with only inetOrgPerson must still match Keycloak's filter.
    srv.directory.add(&admin(), person("plain")).unwrap();
    // Full sync: paged search for all users.
    let adapters: Vec<Box<dyn ldap3::adapters::Adapter<_, _>>> = vec![
        Box::new(EntriesOnly::new()),
        Box::new(PagedResults::new(100)),
    ];
    let mut st = kc
        .streaming_search_with(
            adapters,
            PEOPLE,
            Scope::Subtree,
            users_filter,
            attrs.clone(),
        )
        .await
        .unwrap();
    let mut uuids = vec![];
    while let Some(e) = st.next().await.unwrap() {
        let e = SearchEntry::construct(e);
        uuids.push(e.attrs["entryUUID"][0].clone());
        assert!(e.attrs.contains_key("modifyTimestamp"));
    }
    st.finish().await.success().unwrap();
    assert_eq!(uuids.len(), 2);
    // Login: find the user, then bind as them.
    let (rs, _) = kc
        .search(
            PEOPLE,
            Scope::Subtree,
            &format!("(&(uid=kc.user){users_filter})"),
            attrs.clone(),
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 1);
    connect(&format!("ldap://{}", srv.ldap_addr))
        .await
        .simple_bind(&format!("uid=kc.user,{PEOPLE}"), "kc-password-1")
        .await
        .unwrap()
        .success()
        .unwrap();
    // Changed-users sync.
    let (rs, _) = kc
        .search(
            PEOPLE,
            Scope::Subtree,
            &format!("(&{users_filter}(modifyTimestamp>=20000101000000Z))"),
            attrs.clone(),
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 2);
    // Lookup by UUID (Keycloak's "UUID LDAP attribute").
    let (rs, _) = kc
        .search(
            BASE,
            Scope::Subtree,
            &format!("(entryUUID={})", uuids[0]),
            attrs,
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 1);
    // Group mapper: groups under ou=groups with member.
    kc.add(
        "cn=kc-group,ou=groups,dc=talaan,dc=test",
        vec![
            ("objectclass", set(&["groupOfNames"])),
            ("member", set(&["uid=kc.user,ou=people,dc=talaan,dc=test"])),
        ],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    let (rs, _) = kc
        .search(
            "ou=groups,dc=talaan,dc=test",
            Scope::Subtree,
            "(&(objectclass=groupOfNames)(member=uid=kc.user,ou=people,dc=talaan,dc=test))",
            vec!["cn"],
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(rs.len(), 1);
}

/// What Microsoft Entra ID / Okta provisioning does over SCIM: create, deactivate, change,
/// rename, and manage group membership with PATCH.
#[tokio::test]
async fn scim_provisioning_with_patch() {
    use serde_json::{Value, json};
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |_| {}).await;
    let base = format!("http://{}/scim/v2", srv.http_addr.unwrap());
    let c = reqwest::Client::new();
    let send = |m: reqwest::Method, url: String, body: Value| {
        c.request(m, url)
            .bearer_auth(TOKEN)
            .header("content-type", "application/scim+json")
            .body(body.to_string())
            .send()
    };
    let user: Value = send(reqwest::Method::POST, format!("{base}/Users"), json!({"userName": "gil", "name": {"givenName": "Gil", "familyName": "Tan"}, "emails": [{"value": "gil@x.test", "type": "work"}], "password": "gil-password-1", "active": true}))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let id = user["id"].as_str().unwrap().to_string();
    assert_eq!(user["active"], true);
    let ldap = format!("ldap://{}", srv.ldap_addr);
    connect(&ldap)
        .await
        .simple_bind(&format!("uid=gil,{PEOPLE}"), "gil-password-1")
        .await
        .unwrap()
        .success()
        .unwrap();

    let patch = |v: Value| json!({"schemas": ["urn:ietf:params:scim:api:messages:2.0:PatchOp"], "Operations": v});
    // Deactivate: the login stops working.
    let r: Value = send(
        reqwest::Method::PATCH,
        format!("{base}/Users/{id}"),
        patch(json!([{"op": "Replace", "path": "active", "value": "False"}])),
    )
    .await
    .unwrap()
    .json()
    .await
    .unwrap();
    assert_eq!(r["active"], false);
    assert_eq!(
        connect(&ldap)
            .await
            .simple_bind(&format!("uid=gil,{PEOPLE}"), "gil-password-1")
            .await
            .unwrap()
            .rc,
        49
    );
    // Reactivate, change the work email, rename.
    let r: Value = send(
        reqwest::Method::PATCH,
        format!("{base}/Users/{id}"),
        patch(json!([
            {"op": "Replace", "path": "emails[type eq \"work\"].value", "value": "gil.tan@x.test"},
            {"op": "replace", "value": {"active": true, "userName": "gil.tan"}}
        ])),
    )
    .await
    .unwrap()
    .json()
    .await
    .unwrap();
    assert_eq!(
        (r["active"].clone(), r["userName"].clone(), r["id"].clone()),
        (json!(true), json!("gil.tan"), json!(id.clone()))
    );
    assert_eq!(r["emails"][0]["value"], "gil.tan@x.test");
    connect(&ldap)
        .await
        .simple_bind(&format!("uid=gil.tan,{PEOPLE}"), "gil-password-1")
        .await
        .unwrap()
        .success()
        .unwrap();
    // Groups: add, add again (no error), remove by filter.
    let g: Value = send(
        reqwest::Method::POST,
        format!("{base}/Groups"),
        json!({"displayName": "eng"}),
    )
    .await
    .unwrap()
    .json()
    .await
    .unwrap();
    let gid = g["id"].as_str().unwrap().to_string();
    for _ in 0..2 {
        let r = send(
            reqwest::Method::PATCH,
            format!("{base}/Groups/{gid}"),
            patch(json!([{"op": "add", "path": "members", "value": [{"value": id}]}])),
        )
        .await
        .unwrap();
        assert_eq!(r.status(), 200);
    }
    let r: Value = send(
        reqwest::Method::GET,
        format!("{base}/Groups/{gid}"),
        json!({}),
    )
    .await
    .unwrap()
    .json()
    .await
    .unwrap();
    assert_eq!(r["members"].as_array().unwrap().len(), 1);
    let r: Value = send(
        reqwest::Method::PATCH,
        format!("{base}/Groups/{gid}"),
        patch(json!([{"op": "remove", "path": format!("members[value eq \"{id}\"]")}])),
    )
    .await
    .unwrap()
    .json()
    .await
    .unwrap();
    assert!(r["members"].as_array().unwrap().is_empty());
    // An unsupported path is a clear 400, not silently ignored.
    let bad = send(
        reqwest::Method::PATCH,
        format!("{base}/Users/{id}"),
        patch(json!([{"op": "replace", "path": "nickName", "value": "g"}])),
    )
    .await
    .unwrap();
    assert_eq!(bad.status(), 400);
    let spc: Value = send(
        reqwest::Method::GET,
        format!("{base}/ServiceProviderConfig"),
        json!({}),
    )
    .await
    .unwrap()
    .json()
    .await
    .unwrap();
    assert_eq!(spc["patch"]["supported"], true);
}

/// A dead webhook receiver must not delay a healthy one (one queue per receiver).
#[tokio::test]
async fn webhook_receivers_are_independent() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    // A minimal HTTP receiver that answers 204 and reports each request body.
    let live = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let live_url = format!("http://{}/hook", live.local_addr().unwrap());
    let (tx, mut rx) = tokio::sync::mpsc::channel::<String>(8);
    tokio::spawn(async move {
        loop {
            let (mut s, _) = live.accept().await.unwrap();
            let tx = tx.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 65536];
                let n = s.read(&mut buf).await.unwrap_or(0);
                let _ = s
                    .write_all(b"HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n")
                    .await;
                let _ = tx
                    .send(String::from_utf8_lossy(&buf[..n]).to_string())
                    .await;
            });
        }
    });
    // A port with nothing listening: every attempt fails and is retried with backoff.
    let dead = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dead_url = format!("http://{}/hook", dead.local_addr().unwrap());
    drop(dead);
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |c| {
        c.webhooks = vec![
            talaan::config::WebhookConfig {
                url: dead_url,
                secret: None,
            },
            talaan::config::WebhookConfig {
                url: live_url,
                secret: Some("s3cret".into()),
            },
        ];
    })
    .await;
    // Bootstrap already produced events: the loop below skips anything that isn't hal's.
    let t = Instant::now();
    srv.directory.add(&admin(), person("hal")).unwrap();
    // A hang guard only: the timing assertion is the one below.
    let got = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let req = rx.recv().await.unwrap();
            if req.contains("uid=hal") {
                return req;
            }
        }
    })
    .await
    .expect("the live receiver got the event while the dead one was retrying");
    // Independent queues: had the live receiver waited behind the dead one, it would have waited at
    // least the dead one's first retry backoff (talaan-webhook: 2 s before attempt 2). Comparing
    // with that, not with a fixed 1 s, keeps the test meaningful on a slow runner (talaan-e2e#11).
    assert!(
        t.elapsed() < Duration::from_secs(2),
        "took {:?}: as long as the dead receiver's first retry backoff",
        t.elapsed()
    );
    assert!(
        got.to_ascii_lowercase()
            .contains("x-talaan-signature: sha256=")
    );
    assert!(got.contains("\"type\":\"talaan.entry.added\""));
}
