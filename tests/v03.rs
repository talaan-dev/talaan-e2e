//! v0.3 features, end to end with real servers and clients.

use ldap3::{LdapConnAsync, Scope};
use std::path::Path;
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

async fn ldap(url: &str) -> ldap3::Ldap {
    let (conn, ld) = LdapConnAsync::new(url).await.unwrap();
    ldap3::drive!(conn);
    ld
}

fn admin() -> Principal {
    Principal::Admin(ADMIN.into())
}

fn person(uid: &str) -> Entry {
    Entry::new(format!("uid={uid},{PEOPLE}"))
        .with("objectClass", &["inetOrgPerson"])
        .with("cn", &[uid])
        .with("sn", &[uid])
        .with("userPassword", &[&format!("{uid}-password")])
}

async fn primary_and_replica(
    poll_ms: u64,
    long_poll: u64,
    lockout: u32,
) -> (server::Running, server::Running, Vec<tempfile::TempDir>) {
    let (pd, rd) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
    let primary = boot_with(pd.path(), |c| c.security.account_lockout_failures = lockout).await;
    let url = format!("http://{}", primary.http_addr.unwrap());
    let replica = boot_with(rd.path(), |c| {
        c.replication.role = "replica".into();
        c.replication.primary_url = Some(url.clone());
        c.replication.token = Some(TOKEN.into());
        c.replication.poll_interval_ms = poll_ms;
        c.replication.long_poll_seconds = long_poll;
        c.security.account_lockout_failures = lockout;
    })
    .await;
    // Wait for the initial copy.
    for _ in 0..200 {
        if replica.directory.store().head().unwrap() >= primary.directory.store().head().unwrap() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    (primary, replica, vec![pd, rd])
}

#[tokio::test]
async fn replicas_stream_changes_within_milliseconds() {
    // Polling every 60 s: only long-poll can deliver a change quickly.
    let (primary, replica, _dirs) = primary_and_replica(60_000, 25, 5).await;
    tokio::time::sleep(Duration::from_millis(300)).await; // the replica is now waiting on the primary
    let t = Instant::now();
    primary.directory.add(&admin(), person("quick")).unwrap();
    let target = primary.directory.store().head().unwrap();
    while replica.directory.store().head().unwrap() < target {
        assert!(
            t.elapsed() < Duration::from_secs(2),
            "change did not stream to the replica"
        );
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(
        t.elapsed() < Duration::from_secs(1),
        "streamed in {:?}",
        t.elapsed()
    );
}

#[tokio::test]
async fn failed_logins_on_a_replica_lock_the_account_everywhere() {
    let (primary, replica, _dirs) = primary_and_replica(50, 5, 3).await;
    primary.directory.add(&admin(), person("rio")).unwrap();
    let head = primary.directory.store().head().unwrap();
    while replica.directory.store().head().unwrap() < head {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let r_url = format!("ldap://{}", replica.ldap_addr);
    let dn = format!("uid=rio,{PEOPLE}");
    for _ in 0..3 {
        assert_eq!(
            ldap(&r_url)
                .await
                .simple_bind(&dn, "wrong")
                .await
                .unwrap()
                .rc,
            49
        );
    }
    // The reports reach the primary, which locks the account; the lock replicates back.
    let t = Instant::now();
    loop {
        let rc = ldap(&r_url)
            .await
            .simple_bind(&dn, "rio-password")
            .await
            .unwrap()
            .rc;
        if rc == 51 {
            break;
        }
        assert!(
            t.elapsed() < Duration::from_secs(5),
            "replica never saw the lock (rc {rc})"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let p_url = format!("ldap://{}", primary.ldap_addr);
    assert_eq!(
        ldap(&p_url)
            .await
            .simple_bind(&dn, "rio-password")
            .await
            .unwrap()
            .rc,
        51,
        "locked on the primary too"
    );
    // History shows who locked it (the lock is written right after the count trips).
    let t = Instant::now();
    loop {
        let hist = primary.directory.history(&admin(), &dn).unwrap();
        if hist.last().unwrap().actor == "cn=talaan" {
            assert!(
                hist.last()
                    .unwrap()
                    .entry
                    .as_ref()
                    .unwrap()
                    .get("talaanLockedUntil")
                    .is_some()
            );
            break;
        }
        assert!(
            t.elapsed() < Duration::from_secs(5),
            "the primary never wrote the lock"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let _ = (BASE, Scope::Base);
}

/// A throwaway CA, a server certificate for localhost and a client certificate for `cn`.
struct Pki {
    dir: std::path::PathBuf,
    ca_der: Vec<u8>,
    client_cert_der: Vec<u8>,
    client_key_der: Vec<u8>,
}

fn pki(dir: &Path, client_cn: &str) -> Pki {
    use rcgen::{
        BasicConstraints, CertificateParams, DnType, ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair,
    };
    let ca_key = KeyPair::generate().unwrap();
    let mut ca = CertificateParams::new(Vec::<String>::new()).unwrap();
    ca.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    ca.distinguished_name
        .push(DnType::CommonName, "Talaan test CA");
    let ca_cert = ca.self_signed(&ca_key).unwrap();
    let issuer = Issuer::new(ca, ca_key);
    let srv_key = KeyPair::generate().unwrap();
    let srv = CertificateParams::new(vec!["localhost".to_string()])
        .unwrap()
        .signed_by(&srv_key, &issuer)
        .unwrap();
    let cli_key = KeyPair::generate().unwrap();
    let mut cp = CertificateParams::new(Vec::<String>::new()).unwrap();
    cp.distinguished_name.push(DnType::CommonName, client_cn);
    cp.extended_key_usages = vec![ExtendedKeyUsagePurpose::ClientAuth];
    let cli = cp.signed_by(&cli_key, &issuer).unwrap();
    std::fs::write(dir.join("tls.crt"), srv.pem()).unwrap();
    std::fs::write(dir.join("tls.key"), srv_key.serialize_pem()).unwrap();
    std::fs::write(dir.join("ca.crt"), ca_cert.pem()).unwrap();
    Pki {
        dir: dir.into(),
        ca_der: ca_cert.der().to_vec(),
        client_cert_der: cli.der().to_vec(),
        client_key_der: cli_key.serialize_der(),
    }
}

#[tokio::test]
async fn sasl_external_logs_in_with_a_client_certificate() {
    use futures::{SinkExt, StreamExt};
    use ldap3_proto::proto::{
        LdapBindCred, LdapBindRequest, LdapExtendedRequest, LdapMsg, LdapOp, LdapResultCode,
        SaslCredentials,
    };
    use tokio_rustls::rustls::{
        self,
        pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName},
    };
    let tmp = tempfile::tempdir().unwrap();
    let p = pki(tmp.path(), "juan");
    let srv = boot_with(tmp.path(), |c| {
        c.ldap.tls_cert = Some(p.dir.join("tls.crt"));
        c.ldap.tls_key = Some(p.dir.join("tls.key"));
        c.ldap.client_ca = Some(p.dir.join("ca.crt"));
        c.ldap.ldaps_listen = Some("127.0.0.1:0".into());
    })
    .await;
    srv.directory.add(&admin(), person("juan")).unwrap();
    let mut roots = rustls::RootCertStore::empty();
    roots.add(CertificateDer::from(p.ca_der.clone())).unwrap();
    let cfg = rustls::ClientConfig::builder()
        .with_root_certificates(roots)
        .with_client_auth_cert(
            vec![CertificateDer::from(p.client_cert_der.clone())],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(p.client_key_der.clone())),
        )
        .unwrap();
    let tcp = tokio::net::TcpStream::connect(srv.ldaps_addr.unwrap())
        .await
        .unwrap();
    let tls = tokio_rustls::TlsConnector::from(std::sync::Arc::new(cfg))
        .connect(ServerName::try_from("localhost").unwrap(), tcp)
        .await
        .unwrap();
    let mut f = tokio_util::codec::Framed::new(tls, ldap3_proto::LdapCodec::default());
    f.send(LdapMsg {
        msgid: 1,
        op: LdapOp::BindRequest(LdapBindRequest {
            version: 3,
            dn: String::new(),
            cred: LdapBindCred::SASL(SaslCredentials {
                mechanism: "EXTERNAL".into(),
                credentials: vec![],
            }),
        }),
        ctrl: vec![],
    })
    .await
    .unwrap();
    match f.next().await.unwrap().unwrap().op {
        LdapOp::BindResponse(r) => {
            assert_eq!(r.res.code, LdapResultCode::Success, "{}", r.res.message)
        }
        o => panic!("{o:?}"),
    }
    f.send(LdapMsg {
        msgid: 2,
        op: LdapOp::ExtendedRequest(LdapExtendedRequest {
            name: "1.3.6.1.4.1.4203.1.11.3".into(),
            value: None,
        }),
        ctrl: vec![],
    })
    .await
    .unwrap();
    match f.next().await.unwrap().unwrap().op {
        LdapOp::ExtendedResponse(r) => assert_eq!(
            r.value.unwrap(),
            format!("dn:uid=juan,{PEOPLE}").to_lowercase().into_bytes()
        ),
        o => panic!("{o:?}"),
    }
    // Without a certificate, EXTERNAL is refused (and passwords still work).
    let mut plain = ldap(&format!("ldap://{}", srv.ldap_addr)).await;
    let r = plain.sasl_external_bind().await.unwrap();
    assert_eq!(r.rc, 48, "inappropriateAuthentication");
    plain
        .simple_bind(&format!("uid=juan,{PEOPLE}"), "juan-password")
        .await
        .unwrap()
        .success()
        .unwrap();
}

#[tokio::test]
async fn binary_values_referrals_and_schema() {
    use ldap3::{Mod, SearchEntry};
    use std::collections::HashSet;
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot_with(tmp.path(), |_| {}).await;
    let mut ld = ldap(&format!("ldap://{}", srv.ldap_addr)).await;
    ld.simple_bind(ADMIN, PW).await.unwrap().success().unwrap();
    // Binary: raw bytes (not UTF-8) in, the same bytes out.
    srv.directory.add(&admin(), person("pic")).unwrap();
    let photo: Vec<u8> = vec![
        0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0xfe, 0x80,
    ];
    ld.modify(
        &format!("uid=pic,{PEOPLE}"),
        vec![Mod::Replace(
            "jpegPhoto".as_bytes(),
            HashSet::from([photo.as_slice()]),
        )],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    let (rs, _) = ld
        .search(
            &format!("uid=pic,{PEOPLE}"),
            Scope::Base,
            "(objectClass=*)",
            vec!["jpegPhoto"],
        )
        .await
        .unwrap()
        .success()
        .unwrap();
    assert_eq!(
        SearchEntry::construct(rs[0].clone()).bin_attrs["jpegPhoto"][0],
        photo
    );
    // Schema: inetOrgPerson needs sn.
    let r = ld
        .add(
            &format!("uid=nosn,{PEOPLE}"),
            vec![
                ("objectClass", HashSet::from(["inetOrgPerson"])),
                ("cn", HashSet::from(["N"])),
            ],
        )
        .await
        .unwrap();
    assert_eq!(r.rc, 65, "objectClassViolation: {}", r.text);
    // Referral: a branch held by another server.
    ld.add(
        "ou=branch,dc=talaan,dc=test",
        vec![
            (
                "objectClass",
                HashSet::from(["referral", "extensibleObject"]),
            ),
            (
                "ref",
                HashSet::from(["ldap://branch.example.org/ou=branch,dc=talaan,dc=test"]),
            ),
        ],
    )
    .await
    .unwrap()
    .success()
    .unwrap();
    // `search()` in the ldap3 client drops references; the streaming API shows everything.
    let mut st = ld
        .streaming_search(BASE, Scope::Subtree, "(objectClass=*)", vec!["1.1"])
        .await
        .unwrap();
    let mut refs: Vec<String> = Vec::new();
    while let Some(r) = st.next().await.unwrap() {
        if r.is_ref() {
            refs.extend(ldap3::parse_refs(r.0));
        }
    }
    assert_eq!(st.finish().await.rc, 0);
    assert_eq!(
        refs,
        vec!["ldap://branch.example.org/ou=branch,dc=talaan,dc=test".to_string()]
    );
    let inside = ld
        .search(
            "uid=x,ou=branch,dc=talaan,dc=test",
            Scope::Base,
            "(objectClass=*)",
            vec!["1.1"],
        )
        .await
        .unwrap();
    assert_eq!(inside.1.rc, 10, "referral");
}
