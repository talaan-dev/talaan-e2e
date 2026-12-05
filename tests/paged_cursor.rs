//! Paged results (RFC 2696) against a real server, through a real LDAP client: the snapshot a
//! search pins at page 1 holds for every later page, and a cookie that was edited, or that is
//! reused for another request, is refused with unwillingToPerform (53).

use ldap3::controls::PagedResults;
use ldap3::{Ldap, LdapConnAsync, Scope, SearchEntry};
use std::collections::HashSet;
use std::path::Path;
use talaan::{config::Config, server};
use talaan_core::{Entry, Principal};

const PW: &str = "correct-horse-battery";
const TOKEN: &str = "0123456789abcdef0123456789abcdef";
const BASE: &str = "dc=talaan,dc=test";
const PEOPLE: &str = "ou=people,dc=talaan,dc=test";
const ADMIN: &str = "cn=admin,dc=talaan,dc=test";
const PAGED_OID: &str = "1.2.840.113556.1.4.319";
const UNWILLING_TO_PERFORM: u32 = 53;
const FILTER: &str = "(objectClass=person)";

async fn boot(dir: &Path) -> server::Running {
    let mut cfg = Config {
        suffix: BASE.into(),
        data_dir: dir.into(),
        ..Config::default()
    };
    cfg.ldap.listen = "127.0.0.1:0".into();
    cfg.http.listen = "127.0.0.1:0".into();
    cfg.admin_password = Some(PW.into());
    cfg.api_token = Some(TOKEN.into());
    cfg.resolve().unwrap();
    server::start(&cfg).await.unwrap()
}

async fn admin_conn(srv: &server::Running) -> Ldap {
    let (conn, mut ld) = LdapConnAsync::new(&format!("ldap://{}", srv.ldap_addr))
        .await
        .unwrap();
    ldap3::drive!(conn);
    ld.simple_bind(ADMIN, PW).await.unwrap().success().unwrap();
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
}

/// One page: its DNs, the next cookie (empty on the last page) and the result code.
struct Page {
    dns: Vec<String>,
    cookie: Vec<u8>,
    rc: u32,
}

async fn search_page(
    ld: &mut Ldap,
    filter: &str,
    attrs: Vec<&str>,
    size: i32,
    cookie: Vec<u8>,
) -> Page {
    let found = ld
        .with_controls(PagedResults { size, cookie })
        .search(PEOPLE, Scope::OneLevel, filter, attrs)
        .await
        .unwrap();
    let (entries, res) = (found.0, found.1);
    let cookie = res
        .ctrls
        .iter()
        .find(|c| c.1.ctype == PAGED_OID)
        .map(|c| c.1.parse::<PagedResults>().cookie)
        .unwrap_or_default();
    Page {
        dns: entries
            .into_iter()
            .map(|e| SearchEntry::construct(e).dn)
            .collect(),
        cookie,
        rc: res.rc,
    }
}

#[tokio::test]
async fn three_pages_and_a_write_between_pages_is_not_visible() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot(tmp.path()).await;
    for i in 0..7 {
        srv.directory
            .add(&admin(), person(&format!("p{i}")))
            .unwrap();
    }
    let mut ld = admin_conn(&srv).await;
    // Page 1 pins the snapshot; then a write lands before page 2.
    let first = search_page(&mut ld, FILTER, vec!["uid"], 3, vec![]).await;
    assert_eq!(first.rc, 0);
    assert_eq!(first.dns.len(), 3);
    assert!(!first.cookie.is_empty());
    srv.directory.add(&admin(), person("late")).unwrap();
    srv.directory
        .delete(&admin(), &format!("uid=p6,{PEOPLE}"))
        .unwrap();
    let mut seen: Vec<String> = first.dns;
    let mut cookie = first.cookie;
    let mut pages = 1;
    loop {
        let p = search_page(&mut ld, FILTER, vec!["uid"], 3, cookie).await;
        assert_eq!(p.rc, 0);
        pages += 1;
        seen.extend(p.dns);
        cookie = p.cookie;
        if cookie.is_empty() {
            break;
        }
    }
    assert!(pages >= 3, "{pages} pages");
    let unique: HashSet<&String> = seen.iter().collect();
    assert_eq!(unique.len(), seen.len(), "no duplicates");
    assert_eq!(seen.len(), 7, "the snapshot of page 1: p0..p6, no late");
    assert!(
        !seen.iter().any(|dn| dn.contains("uid=late")),
        "late is after page 1"
    );
    assert!(
        seen.iter().any(|dn| dn.contains("uid=p6")),
        "p6 was deleted after page 1"
    );
}

#[tokio::test]
async fn an_edited_cookie_gets_53() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot(tmp.path()).await;
    for i in 0..7 {
        srv.directory
            .add(&admin(), person(&format!("p{i}")))
            .unwrap();
    }
    let mut ld = admin_conn(&srv).await;
    let first = search_page(&mut ld, FILTER, vec!["uid"], 3, vec![]).await;
    assert_eq!(first.rc, 0);
    // The cookie's last byte is inside its MAC: flipping it must not be answered.
    let mut edited = first.cookie.clone();
    *edited.last_mut().unwrap() ^= 0x01;
    let p = search_page(&mut ld, FILTER, vec!["uid"], 3, edited).await;
    assert_eq!(p.rc, UNWILLING_TO_PERFORM);
    assert!(p.dns.is_empty());
    // The unedited cookie still works: the refusal did not end the search.
    let p = search_page(&mut ld, FILTER, vec!["uid"], 3, first.cookie).await;
    assert_eq!(p.rc, 0);
    assert_eq!(p.dns.len(), 3);
}

#[tokio::test]
async fn a_changed_request_with_the_cookie_gets_53() {
    let tmp = tempfile::tempdir().unwrap();
    let srv = boot(tmp.path()).await;
    for i in 0..7 {
        srv.directory
            .add(&admin(), person(&format!("p{i}")))
            .unwrap();
    }
    let mut ld = admin_conn(&srv).await;
    let first = search_page(&mut ld, FILTER, vec!["uid"], 3, vec![]).await;
    assert_eq!(first.rc, 0);
    // Same cookie, different filter: the request context differs.
    let other_filter = search_page(&mut ld, "(uid=*)", vec!["uid"], 3, first.cookie.clone()).await;
    assert_eq!(other_filter.rc, UNWILLING_TO_PERFORM);
    // Same cookie, different attributes.
    let other_attrs = search_page(&mut ld, FILTER, vec!["cn"], 3, first.cookie).await;
    assert_eq!(other_attrs.rc, UNWILLING_TO_PERFORM);
}
