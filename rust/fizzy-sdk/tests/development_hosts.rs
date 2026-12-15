//! `ClientBuilder::development_http_hosts` lets the listed hosts use plain HTTP, as localhost
//! may, and nothing more: every same-origin rule still holds. The hosts here never resolve,
//! so every request is answered by a scripted transport that records what it was sent.

#![allow(clippy::unwrap_used, clippy::expect_used, missing_docs)]

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::http::{Body, HttpClient, Request, Response};
use fizzy_sdk::{
    AccountClient, Client, ClientBuilder, Config, DefaultExecutor, Error, ErrorCode, ExecutorError,
    ExecutorRequest, ExecutorResponse, MagicLinkFlow, RequestExecutor,
};

const DEV: &str = "fizzy.10.0.1.1.nip.io";
const STORAGE: &str = "storage.fizzy.10.0.1.1.nip.io";
const BASE: &str = "http://fizzy.10.0.1.1.nip.io:3006";

type Answer = (u16, Vec<(&'static str, String)>, String);

/// Answers each request with the next scripted answer, and keeps the URL and
/// `Authorization` of every request it was handed. Past the script it fails the test.
struct Scripted {
    answers: Mutex<VecDeque<Answer>>,
    sent: Mutex<Vec<(String, Option<String>)>>,
}

impl Scripted {
    fn new(answers: Vec<Answer>) -> Arc<Scripted> {
        Arc::new(Scripted {
            answers: Mutex::new(answers.into()),
            sent: Mutex::new(Vec::new()),
        })
    }

    fn sent(&self) -> Vec<(String, Option<String>)> {
        self.sent.lock().unwrap().clone()
    }
}

#[derive(Clone)]
struct Transport(Arc<Scripted>);

#[async_trait]
impl HttpClient for Transport {
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
        self.0.sent.lock().unwrap().push((
            request.uri().to_string(),
            request
                .headers()
                .get("authorization")
                .map(|value| value.to_str().unwrap().to_string()),
        ));
        let (status, headers, body) = self
            .0
            .answers
            .lock()
            .unwrap()
            .pop_front()
            .unwrap_or_else(|| panic!("unscripted request to {}", request.uri()));
        let mut response = Response::builder().status(status);
        for (name, value) in headers {
            response = response.header(name, value);
        }
        Ok(response.body(Body::from(Bytes::from(body))).unwrap())
    }
}

fn json(status: u16, body: &str) -> Answer {
    (
        status,
        vec![("content-type", "application/json".to_string())],
        body.to_string(),
    )
}

fn linked(next: &str, body: &str) -> Answer {
    (
        200,
        vec![
            ("content-type", "application/json".to_string()),
            ("link", format!("<{next}>; rel=\"next\"")),
        ],
        body.to_string(),
    )
}

fn board(base: &str) -> String {
    format!(
        r#"[{{"id": "1", "name": "Board 1", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "{base}/999/boards/1"}}]"#
    )
}

fn builder(base_url: &str, hosts: &[&str], script: &Arc<Scripted>) -> ClientBuilder {
    Client::builder(Config::default().with_base_url(base_url))
        .access_token("test-token")
        .http_client(Transport(script.clone()))
        .max_attempts(1)
        .development_http_hosts(hosts.iter().copied())
}

fn account(base_url: &str, hosts: &[&str], script: &Arc<Scripted>) -> AccountClient {
    builder(base_url, hosts, script)
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
}

fn refused(base_url: &str, hosts: &[&str]) {
    let script = Scripted::new(vec![]);
    let error = builder(base_url, hosts, &script)
        .build()
        .err()
        .unwrap_or_else(|| panic!("{base_url} with {hosts:?} was accepted"));
    assert_eq!(error.code(), ErrorCode::Usage, "{base_url}");
    assert!(error.message().contains("must use HTTPS"), "{error}");
}

#[tokio::test]
async fn a_listed_http_base_constructs_and_is_sent_to() {
    let script = Scripted::new(vec![json(200, "[]")]);
    let boards = account(BASE, &[DEV], &script)
        .boards()
        .list()
        .await
        .unwrap();
    assert!(boards.is_empty());
    assert_eq!(
        script.sent(),
        [(
            format!("{BASE}/999/boards.json"),
            Some("Bearer test-token".to_string())
        )]
    );
}

#[test]
fn the_match_is_exact_case_insensitive_and_at_any_port() {
    let script = Scripted::new(vec![]);
    for (base, hosts) in [
        ("http://FIZZY.10.0.1.1.nip.io:3006", &[DEV][..]),
        (
            "http://fizzy.10.0.1.1.nip.io",
            &["Fizzy.10.0.1.1.NIP.io"][..],
        ),
        ("http://fizzy.10.0.1.1.nip.io:8080/", &[DEV][..]),
        ("http://192.168.1.5:3000", &["192.168.1.5"][..]),
    ] {
        assert!(
            builder(base, hosts, &script).build().is_ok(),
            "{base} with {hosts:?}"
        );
    }
    // No list, or another host listed: still HTTPS or localhost only.
    refused("http://evil.example.com", &[]);
    refused("http://evil.example.com", &[DEV]);
    refused(BASE, &[]);
    refused(BASE, &[STORAGE]);
    // A subdomain of a listed host is another host.
    refused(&format!("http://{STORAGE}:3006"), &[DEV]);
    // The host the transport dials is the one compared, not the userinfo.
    refused(&format!("http://{DEV}@evil.example.com/"), &[DEV]);
    // Localhost and HTTPS are untouched by a list.
    assert!(
        builder("http://localhost:3000", &[DEV], &script)
            .build()
            .is_ok()
    );
    assert!(builder("https://fizzy.do", &[DEV], &script).build().is_ok());
}

/// An executor nothing reaches in these tests.
struct Refusing;

#[async_trait]
impl RequestExecutor for Refusing {
    async fn execute(&self, _request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        panic!("nothing is executed")
    }
}

#[test]
fn a_malformed_entry_is_refused_at_build() {
    for entry in [
        "",
        "http://a.test",
        "a.test:3006",
        "a.test:80",
        "a.test/path",
        "user@a.test",
        "*",
        "*.a.test",
    ] {
        let script = Scripted::new(vec![]);
        // On an https base, so the entry is the only thing wrong.
        let error = builder("https://fizzy.do", &[DEV, entry], &script)
            .build()
            .err()
            .unwrap_or_else(|| panic!("{entry:?} was accepted"));
        assert_eq!(error.code(), ErrorCode::Usage, "{entry:?}");
        assert!(error.message().contains("development HTTP host"), "{error}");
        // On an executor-built client too.
        let error = Client::builder(Config::default())
            .executor(Refusing)
            .development_http_hosts([entry])
            .build()
            .err()
            .unwrap_or_else(|| panic!("{entry:?} was accepted beside an executor"));
        assert_eq!(error.code(), ErrorCode::Usage, "{entry:?}");
        assert!(error.message().contains("development HTTP host"), "{error}");
    }
}

#[tokio::test]
async fn an_absolute_url_on_the_listed_base_origin_is_sent_to() {
    let script = Scripted::new(vec![json(200, "[]")]);
    let client = builder(BASE, &[DEV], &script).build().unwrap();
    let url = format!("{BASE}/999/boards.json");
    client.get(&url).await.unwrap();
    assert_eq!(script.sent()[0].0, url);
}

#[tokio::test]
async fn an_absolute_url_on_another_listed_host_is_refused() {
    let script = Scripted::new(vec![]);
    let client = builder(BASE, &[DEV, STORAGE], &script).build().unwrap();
    let error = client
        .get(&format!("http://{STORAGE}:3006/999/boards.json"))
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(
        error.message().contains("must be on the Fizzy origin"),
        "{error}"
    );
    assert!(script.sent().is_empty(), "the second host is never reached");
}

#[tokio::test]
async fn a_link_on_the_listed_base_origin_is_followed() {
    let script = Scripted::new(vec![
        linked(&format!("{BASE}/999/boards.json?page=2"), &board(BASE)),
        json(200, "[]"),
    ]);
    let items = account(BASE, &[DEV], &script)
        .get_all("/boards.json")
        .await
        .unwrap();
    assert_eq!(items.len(), 1);
    let sent = script.sent();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1].0, format!("{BASE}/999/boards.json?page=2"));
    assert_eq!(sent[1].1.as_deref(), Some("Bearer test-token"));
}

#[tokio::test]
async fn a_link_to_another_listed_host_is_not_followed() {
    let next = format!("http://{STORAGE}:3006/999/boards.json?page=2");
    // A walk.
    let script = Scripted::new(vec![linked(&next, &board(BASE))]);
    let error = account(BASE, &[DEV, STORAGE], &script)
        .get_all("/boards.json")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.message().contains("different origin"), "{error}");
    assert_eq!(script.sent().len(), 1, "the second host is never reached");
    // A page read, and the next page asked for.
    let script = Scripted::new(vec![linked(&next, &board(BASE))]);
    let account = account(BASE, &[DEV, STORAGE], &script);
    let first = account.boards().list().await.unwrap();
    let error = account.client().next_page(&first).await.unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.message().contains("different origin"), "{error}");
    assert_eq!(script.sent().len(), 1, "the second host is never reached");
}

#[tokio::test]
async fn a_refused_link_names_its_origin_and_nothing_after_it() {
    // The server chooses the Link URL; its path and query can carry anything.
    let next = "https://evil.example.com/link-path-marker/boards.json?cursor=link-query-marker";
    let assert_origin_only = |error: &Error| {
        assert_eq!(error.code(), ErrorCode::Usage, "{error}");
        assert!(
            error.message().contains("https://evil.example.com"),
            "{error}"
        );
        for marker in ["link-path-marker", "link-query-marker", "boards.json"] {
            assert!(!error.message().contains(marker), "{marker} in {error}");
            assert!(
                !format!("{error:?}").contains(marker),
                "{marker} in {error:?}"
            );
        }
    };
    // A walk.
    let script = Scripted::new(vec![linked(next, &board("https://fizzy.do"))]);
    let error = account("https://fizzy.do", &[], &script)
        .get_all("/boards.json")
        .await
        .unwrap_err();
    assert_origin_only(&error);
    // A page read, and the next page asked for.
    let script = Scripted::new(vec![linked(next, &board("https://fizzy.do"))]);
    let account = account("https://fizzy.do", &[], &script);
    let first = account.boards().list().await.unwrap();
    let error = account.client().next_page(&first).await.unwrap_err();
    assert_origin_only(&error);
}

#[tokio::test]
async fn an_https_base_does_not_follow_a_link_down_to_a_listed_http_host() {
    let script = Scripted::new(vec![linked(
        &format!("http://{DEV}/999/boards.json?page=2"),
        &board("https://fizzy.do"),
    )]);
    let error = account("https://fizzy.do", &[DEV], &script)
        .get_all("/boards.json")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.message().contains("different origin"), "{error}");
    assert_eq!(script.sent().len(), 1);
}

#[tokio::test]
async fn an_https_base_does_not_follow_a_redirect_down_to_a_listed_http_host() {
    let script = Scripted::new(vec![(
        302,
        vec![("location", format!("http://{DEV}/999/boards.json"))],
        String::new(),
    )]);
    let error = account("https://fizzy.do", &[DEV], &script)
        .boards()
        .list()
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    // Refused by the origin check, which the listed host passes the HTTPS check to reach.
    assert!(error.message().contains("off the Fizzy origin"), "{error}");
    assert_eq!(script.sent().len(), 1);
}

#[tokio::test]
async fn a_redirect_on_the_listed_base_origin_is_followed_and_one_to_another_listed_host_is_not() {
    let script = Scripted::new(vec![
        (
            302,
            vec![("location", format!("{BASE}/999/boards.json?moved=1"))],
            String::new(),
        ),
        json(200, "[]"),
    ]);
    account(BASE, &[DEV], &script)
        .boards()
        .list()
        .await
        .unwrap();
    assert_eq!(
        script.sent()[1].0,
        format!("{BASE}/999/boards.json?moved=1")
    );

    let script = Scripted::new(vec![(
        302,
        vec![("location", format!("http://{STORAGE}:3006/999/boards.json"))],
        String::new(),
    )]);
    let error = account(BASE, &[DEV, STORAGE], &script)
        .boards()
        .list()
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.message().contains("off the Fizzy origin"), "{error}");
    assert_eq!(script.sent().len(), 1);
}

/// Hands every request to the default stack, after pointing it at `host` when one is given.
struct Redirecting(DefaultExecutor, Option<&'static str>);

#[async_trait]
impl RequestExecutor for Redirecting {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        if let Some(host) = self.1 {
            request.url.set_host(Some(host)).unwrap();
        }
        self.0.execute(request).await
    }
}

fn on_executor(script: &Arc<Scripted>, hosts: &[&str], to: Option<&'static str>) -> AccountClient {
    let stack = builder(BASE, hosts, script).build().unwrap();
    Client::builder(Config::default().with_base_url(BASE))
        .executor(Redirecting(stack.default_executor().unwrap(), to))
        .development_http_hosts(hosts.iter().copied())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
}

#[tokio::test]
async fn the_default_executor_sends_to_a_listed_base() {
    let script = Scripted::new(vec![json(200, "[]")]);
    on_executor(&script, &[DEV], None)
        .boards()
        .list()
        .await
        .unwrap();
    assert_eq!(
        script.sent(),
        [(
            format!("{BASE}/999/boards.json"),
            Some("Bearer test-token".to_string())
        )]
    );
}

#[tokio::test]
async fn the_default_executor_attaches_no_credential_for_another_listed_host() {
    let script = Scripted::new(vec![]);
    let error = on_executor(&script, &[DEV, STORAGE], Some(STORAGE))
        .boards()
        .list()
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.message().contains("different origin"), "{error}");
    assert!(script.sent().is_empty(), "nothing was sent");
}

#[tokio::test]
async fn the_magic_link_flow_signs_in_to_a_listed_host() {
    let script = Scripted::new(vec![
        json(201, r#"{"pending_authentication_token": "pend-1"}"#),
        json(
            200,
            r#"{"session_token": "sess-1", "requires_signup_completion": false}"#,
        ),
    ]);
    let flow = MagicLinkFlow::from_builder(
        Client::builder(Config::default().with_base_url(BASE))
            .http_client(Transport(script.clone()))
            .development_http_hosts([DEV]),
    )
    .unwrap();
    flow.create_session("jane@example.com").await.unwrap();
    let session = flow.redeem("ABC123").await.unwrap();
    assert_eq!(session.session_token.expose(), "sess-1");
    let sent = script.sent();
    assert_eq!(sent[0].0, format!("{BASE}/session.json"));
    assert_eq!(sent[1].0, format!("{BASE}/session/magic_link.json"));

    // Without the host listed, or with only another one, the flow is refused like a client.
    for hosts in [&[][..], &[STORAGE][..]] {
        let error = MagicLinkFlow::from_builder(
            Client::builder(Config::default().with_base_url(BASE))
                .http_client(Transport(script.clone()))
                .development_http_hosts(hosts.iter().copied()),
        )
        .err()
        .unwrap();
        assert_eq!(error.code(), ErrorCode::Usage, "{error}");
        assert!(error.message().contains("must use HTTPS"), "{error}");
    }
    let resumed = MagicLinkFlow::resume_from_builder(
        Client::builder(Config::default().with_base_url(BASE))
            .http_client(Transport(script.clone()))
            .development_http_hosts([DEV]),
        "pend-2",
    );
    assert!(resumed.is_ok());
}
