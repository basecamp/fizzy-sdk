//! Per-call request options (basecamp-sdk SPEC §13 "Per-Call Request Options"): what
//! reaches the transport on every request a call makes, and what is refused before anything
//! is sent.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::cache::InMemoryCache;
use fizzy_sdk::http::{Body, HttpClient, Request, ReqwestClient, Response};
use fizzy_sdk::models::CreateBoardRequestContent;
use fizzy_sdk::{
    AccountClient, Client, ClientBuilder, Config, Error, ErrorCode, MagicLinkFlow, RequestOptions,
    RetryOptions,
};
use futures_util::StreamExt;
use serde_json::json;
use wiremock::matchers::{header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

/// The application's own key: its transport reads it back.
#[derive(Debug, Clone, PartialEq)]
enum AppPolicy {
    CacheThenNetwork,
}

/// Which transport entry point a request came through, and the value it carried.
#[derive(Debug, Clone, PartialEq)]
enum Entry {
    Send,
    WithOptions(Option<AppPolicy>),
}

const CARRIED: Entry = Entry::WithOptions(Some(AppPolicy::CacheThenNetwork));

/// An application transport over the shipped one: records each request's entry point and
/// the value it carried, and can fail the first few requests as a network error would.
struct AppTransport {
    inner: ReqwestClient,
    seen: Mutex<Vec<Entry>>,
    failures: AtomicUsize,
}

#[derive(Clone)]
struct Shared(Arc<AppTransport>);

impl Shared {
    fn new() -> Shared {
        Shared::failing(0)
    }

    fn failing(failures: usize) -> Shared {
        Shared(Arc::new(AppTransport {
            inner: ReqwestClient::default(),
            seen: Mutex::new(Vec::new()),
            failures: AtomicUsize::new(failures),
        }))
    }

    fn seen(&self) -> Vec<Entry> {
        self.0.seen.lock().unwrap().clone()
    }

    async fn forward(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
        let left = self.0.failures.load(Ordering::SeqCst);
        if left > 0 {
            self.0.failures.store(left - 1, Ordering::SeqCst);
            return Err(Error::network(std::io::Error::other("connection reset")));
        }
        self.0.inner.send(request).await
    }
}

#[async_trait]
impl HttpClient for Shared {
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
        self.0.seen.lock().unwrap().push(Entry::Send);
        self.forward(request).await
    }

    async fn send_with_options(
        &self,
        request: Request<Bytes>,
        options: &RequestOptions,
    ) -> Result<Response<Body>, Error> {
        self.0
            .seen
            .lock()
            .unwrap()
            .push(Entry::WithOptions(options.get::<AppPolicy>().cloned()));
        self.forward(request).await
    }
}

fn builder(server: &MockServer, transport: &Shared) -> ClientBuilder {
    support::builder(server).http_client(transport.clone())
}

fn account(server: &MockServer, transport: &Shared) -> AccountClient {
    builder(server, transport)
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
}

fn tagged() -> RequestOptions {
    RequestOptions::new()
        .value(AppPolicy::CacheThenNetwork)
        .header("X-Request-Tag", "tag-1")
}

fn board(id: u32) -> serde_json::Value {
    json!({"id": id.to_string(), "name": format!("Board {id}"), "all_access": true,
           "created_at": "2026-01-01T00:00:00Z", "url": format!("https://fizzy.do/999/boards/{id}")})
}

async fn tags(server: &MockServer) -> Vec<Option<String>> {
    server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .map(|request| {
            request
                .headers
                .get("x-request-tag")
                .map(|value| value.to_str().unwrap().to_string())
        })
        .collect()
}

async fn mount_board(server: &MockServer) {
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(1)))
        .mount(server)
        .await;
}

/// Pages 1 to 3 of /999/boards.json, linked page to page, mounted to answer \`rounds\` walks.
async fn mount_pages(server: &MockServer) {
    for page in 1..=3u32 {
        let mut answer = ResponseTemplate::new(200).set_body_json(json!([board(page)]));
        if page < 3 {
            let link = format!("</999/boards.json?page={}>; rel=\"next\"", page + 1);
            answer = answer.insert_header("Link", link.as_str());
        }
        let mock = Mock::given(method("GET")).and(path("/999/boards.json"));
        let mock = if page == 1 {
            mock.and(wiremock::matchers::query_param_is_missing("page"))
        } else {
            mock.and(wiremock::matchers::query_param("page", page.to_string()))
        };
        mock.respond_with(answer).mount(server).await;
    }
}

#[tokio::test]
async fn every_retry_attempt_carries_the_options() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(ResponseTemplate::new(503))
        .up_to_n_times(1)
        .mount(&server)
        .await;
    mount_board(&server).await;
    // One network error first, then the 503, then the answer.
    let transport = Shared::failing(1);
    let configured = Arc::new(AtomicUsize::new(0));
    let counter = configured.clone();
    let options = tagged().configure(move |_| {
        counter.fetch_add(1, Ordering::SeqCst);
    });
    account(&server, &transport)
        .with_request_options(options)
        .boards()
        .get("1")
        .await
        .unwrap();
    assert_eq!(
        transport.seen(),
        vec![CARRIED; 3],
        "a network-error retry and a status retry"
    );
    assert_eq!(tags(&server).await, vec![Some("tag-1".to_string()); 2]);
    assert_eq!(
        configured.load(Ordering::SeqCst),
        3,
        "configure runs on every attempt"
    );
}

#[tokio::test]
async fn every_page_of_a_walk_carries_the_first_pages_options_whichever_client_walks() {
    let server = MockServer::start().await;
    mount_pages(&server).await;
    let transport = Shared::new();
    let unscoped = account(&server, &transport);
    let scoped = unscoped.with_request_options(tagged());

    // next_page, each_page and pages, each walked by the client WITHOUT options.
    let first = scoped.boards().list().await.unwrap();
    let second = unscoped.client().next_page(&first).await.unwrap().unwrap();
    assert!(second.request_options().is_some());
    let first = scoped.boards().list().await.unwrap();
    unscoped.client().each_page(first, |_| true).await.unwrap();
    let first = scoped.boards().list().await.unwrap();
    let items: Vec<_> = unscoped.client().items(first).collect().await;
    assert_eq!(items.len(), 3);
    assert_eq!(transport.seen(), vec![CARRIED; 8]);
    assert_eq!(tags(&server).await, vec![Some("tag-1".to_string()); 8]);

    // And the other way round: a page read without options walks on without them,
    // even through a client that carries some.
    let plain = unscoped.boards().list().await.unwrap();
    scoped.client().next_page(&plain).await.unwrap().unwrap();
    assert_eq!(transport.seen()[8..], [Entry::Send, Entry::Send]);
}

#[tokio::test]
async fn page_siblings_and_the_raw_walk_carry_the_options() {
    let server = MockServer::start().await;
    mount_pages(&server).await;
    let transport = Shared::new();
    let scoped = account(&server, &transport).with_request_options(tagged());
    let first = scoped.boards().list_page(None).await.unwrap();
    let next = first.next().unwrap().to_string();
    let second = scoped.boards().list_page(Some(&next)).await.unwrap();
    assert_eq!(second.request_options().unwrap().headers().count(), 1);
    let all = scoped.get_all("/boards.json").await.unwrap();
    assert_eq!(all.len(), 3);
    assert_eq!(transport.seen(), vec![CARRIED; 5]);
    assert_eq!(tags(&server).await, vec![Some("tag-1".to_string()); 5]);
}

#[tokio::test]
async fn raw_verbs_on_a_scoped_client_carry_the_options() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/anything"))
        .respond_with(ResponseTemplate::new(201).set_body_json(json!({})))
        .mount(&server)
        .await;
    let transport = Shared::new();
    let scoped = account(&server, &transport).with_request_options(tagged());
    scoped
        .post_with("/anything", &json!({}), &RetryOptions::new().idempotent())
        .await
        .unwrap();
    assert_eq!(transport.seen(), vec![CARRIED]);
    assert_eq!(tags(&server).await, vec![Some("tag-1".to_string())]);
}

#[tokio::test]
async fn an_account_free_operation_carries_the_clients_options() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/my/identity.json"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            json!({"id": "1", "name": "Test User", "email_address": "t@example.com", "accounts": []}),
        ))
        .mount(&server)
        .await;
    let transport = Shared::new();
    let client = builder(&server, &transport).build().unwrap();
    client
        .with_request_options(tagged())
        .identity()
        .get_my_identity()
        .await
        .unwrap();
    assert_eq!(transport.seen(), vec![CARRIED]);
    assert_eq!(tags(&server).await, vec![Some("tag-1".to_string())]);
}

#[tokio::test]
async fn both_magic_link_calls_carry_the_options() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/session.json"))
        .and(header("x-request-tag", "tag-1"))
        .respond_with(
            ResponseTemplate::new(201)
                .set_body_json(json!({"pending_authentication_token": "pend-1"})),
        )
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/session/magic_link.json"))
        .and(header("x-request-tag", "tag-1"))
        .and(header("Cookie", "pending_authentication_token=pend-1"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(
                json!({"session_token": "sess-1", "requires_signup_completion": false}),
            ),
        )
        .expect(1)
        .mount(&server)
        .await;
    let transport = Shared::new();
    let flow = MagicLinkFlow::from_builder(
        ClientBuilder::new(Config::default().with_base_url(server.uri()))
            .http_client(transport.clone()),
    )
    .unwrap();
    let tagged_flow = flow.with_request_options(tagged());
    tagged_flow
        .create_session("jane@example.com")
        .await
        .unwrap();
    assert_eq!(
        flow.pending_token().unwrap().expose(),
        "pend-1",
        "the copies share the pending sign-in"
    );
    tagged_flow.redeem("ABC123").await.unwrap();
    assert_eq!(transport.seen(), vec![CARRIED; 2]);
    server.verify().await;
}

#[tokio::test]
async fn owned_headers_are_refused_before_any_request_under_either_auth() {
    let server = MockServer::start().await;
    for cookie_auth in [false, true] {
        for name in [
            "authorization",
            "User-Agent",
            "ACCEPT",
            "Content-Type",
            "Cookie",
            "cookie",
        ] {
            let transport = Shared::new();
            let builder = builder(&server, &transport);
            let builder = if cookie_auth {
                builder.session_token("sess")
            } else {
                builder
            };
            let error = builder
                .build()
                .unwrap()
                .for_account("999")
                .unwrap()
                .with_request_options(RequestOptions::new().header(name, "x"))
                .boards()
                .create(&CreateBoardRequestContent::default())
                .await
                .unwrap_err();
            assert_eq!(error.code(), ErrorCode::Usage, "{name}");
            assert!(transport.seen().is_empty(), "{name}: nothing sent");
        }
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn transport_and_unsendable_headers_are_refused_before_any_request() {
    let server = MockServer::start().await;
    let refused = [
        ("Host", "evil.example"),
        ("transfer-encoding", "chunked"),
        ("Content-Length", "1"),
        ("Connection", "close"),
        ("TE", "trailers"),
        ("X-Request-Tag", "a\r\nX-Injected: 1"),
        ("X-Request-Tag", "a\nb"),
        ("X-Request-Tag", "a\0b"),
        ("X Request Tag", "a"),
    ];
    for (name, value) in refused {
        let transport = Shared::new();
        let error = account(&server, &transport)
            .with_request_options(RequestOptions::new().header(name, value))
            .boards()
            .list()
            .await
            .unwrap_err();
        assert_eq!(error.code(), ErrorCode::Usage, "{name:?}: {value:?}");
        assert!(transport.seen().is_empty());
    }
    let transport = Shared::new();
    let error = account(&server, &transport)
        .with_request_options(
            RequestOptions::new()
                .header("X-Trace", "a")
                .header("x-trace", "b"),
        )
        .boards()
        .get("1")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    assert!(transport.seen().is_empty());
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn configure_that_moves_the_origin_or_method_is_refused_and_nothing_is_sent() {
    let server = MockServer::start().await;
    mount_board(&server).await;
    let base = server.uri();
    let port = server.address().port();
    let targets = [
        "https://elsewhere.example/999/boards/1".to_string(),
        format!("https://127.0.0.1:{port}/999/boards/1"),
        format!("http://127.0.0.1:{}/999/boards/1", port + 1),
        format!("http://localhost:{port}/999/boards/1"),
    ];
    for target in targets {
        let transport = Shared::new();
        let moved = target.clone();
        let options = tagged().configure(move |request| {
            *request.uri_mut() = moved.parse().unwrap();
        });
        let error = account(&server, &transport)
            .with_request_options(options)
            .boards()
            .get("1")
            .await
            .unwrap_err();
        assert_eq!(error.code(), ErrorCode::Usage, "{target} from {base}");
        assert!(transport.seen().is_empty(), "{target}: nothing sent");
    }
    let transport = Shared::new();
    let error = account(&server, &transport)
        .with_request_options(tagged().configure(|request| {
            *request.method_mut() = fizzy_sdk::http::Method::DELETE;
        }))
        .boards()
        .get("1")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    assert!(transport.seen().is_empty());
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn configure_may_move_the_path_and_the_answer_is_read_against_where_it_went() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/v2/boards.json"))
        .respond_with(
            ResponseTemplate::new(200)
                .set_body_json(json!([board(1)]))
                .insert_header("Link", "<boards.json?page=2>; rel=\"next\""),
        )
        .mount(&server)
        .await;
    let base = server.uri();
    let transport = Shared::new();
    let options = tagged().configure(move |request| {
        *request.uri_mut() = format!("{base}/999/v2/boards.json").parse().unwrap();
    });
    let page = account(&server, &transport)
        .with_request_options(options)
        .boards()
        .list()
        .await
        .unwrap();
    assert_eq!(transport.seen(), vec![CARRIED]);
    // The relative Link resolves against the path configure sent the request to.
    assert!(
        page.next().unwrap().ends_with("/999/v2/boards.json?page=2"),
        "{:?}",
        page.next()
    );
}

#[tokio::test]
async fn configure_runs_after_the_sdk_set_credentials_and_owned_headers() {
    let server = MockServer::start().await;
    Mock::given(method("DELETE"))
        .and(path("/999/boards/1"))
        .respond_with(ResponseTemplate::new(204))
        .mount(&server)
        .await;
    let transport = Shared::new();
    let seen_auth = Arc::new(Mutex::new(None));
    let record = seen_auth.clone();
    let options = RequestOptions::new()
        .header("X-Request-Tag", "tag-5")
        .configure(move |request| {
            *record.lock().unwrap() = request
                .headers()
                .get("authorization")
                .map(|value| value.to_str().unwrap().to_string());
            assert_eq!(request.headers()["x-request-tag"], "tag-5", "headers first");
            request
                .headers_mut()
                .insert("accept", "application/vnd.app+json".parse().unwrap());
        });
    account(&server, &transport)
        .with_request_options(options)
        .boards()
        .delete("1")
        .await
        .unwrap();
    assert_eq!(
        seen_auth.lock().unwrap().as_deref(),
        Some("Bearer test-token")
    );
    let received = server.received_requests().await.unwrap();
    assert_eq!(
        received[0].headers.get("accept").unwrap(),
        "application/vnd.app+json",
        "configure has the last word, owned headers included"
    );
    assert_eq!(transport.seen(), vec![Entry::WithOptions(None)]);
}

#[tokio::test]
async fn a_same_origin_redirect_hop_carries_the_options() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", "/999/boards/2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(2)))
        .mount(&server)
        .await;
    let transport = Shared::new();
    account(&server, &transport)
        .with_request_options(tagged())
        .boards()
        .get("1")
        .await
        .unwrap();
    assert_eq!(transport.seen(), vec![CARRIED; 2]);
    assert_eq!(tags(&server).await, vec![Some("tag-1".to_string()); 2]);
}

#[tokio::test]
async fn a_callers_validator_and_configure_go_along_every_same_origin_redirect_hop() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_json(board(1)),
        )
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", "/999/boards/2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/2"))
        .and(header("If-None-Match", "\"mine\""))
        .respond_with(ResponseTemplate::new(304))
        .mount(&server)
        .await;
    let transport = Shared::new();
    let account = builder(&server, &transport)
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    // Primes the cache, which the caller's own validator then steps aside.
    account.boards().get("1").await.unwrap();

    let hops = Arc::new(Mutex::new(Vec::new()));
    let seen = Arc::clone(&hops);
    let options = RequestOptions::new()
        .header("If-None-Match", "\"mine\"")
        .configure(move |request| {
            seen.lock().unwrap().push(request.uri().path().to_string());
        });
    let error = account
        .with_request_options(options)
        .boards()
        .get("1")
        .await
        .unwrap_err();
    // The 304 answers the caller's own validator, so it reaches the caller as it is.
    assert_eq!(error.http_status(), Some(304));
    assert_eq!(
        *hops.lock().unwrap(),
        vec!["/999/boards/1", "/999/boards/2"]
    );
    let received = server.received_requests().await.unwrap();
    let validators: Vec<_> = received[1..]
        .iter()
        .map(|request| request.headers.get("if-none-match").cloned())
        .collect();
    assert_eq!(
        validators,
        vec![Some("\"mine\"".parse().unwrap()); 2],
        "both hops carry the caller's validator, never the cache's"
    );
}

/// A board read at /999/boards/1 answered 302, then 307, then 308 on the same origin,
/// ending at a GET of /999/c that answers a board.
async fn mount_get_redirect_chain(server: &MockServer) {
    for (from, status, to) in [
        ("/999/boards/1", 302, "/999/a"),
        ("/999/a", 307, "/999/b"),
        ("/999/b", 308, "/999/c"),
    ] {
        Mock::given(method("GET"))
            .and(path(from))
            .respond_with(ResponseTemplate::new(status).insert_header("Location", to))
            .mount(server)
            .await;
    }
    Mock::given(method("GET"))
        .and(path("/999/c"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(1)))
        .mount(server)
        .await;
}

/// One hop as the server saw it: method, path, and every X-Hop-Count value.
type Hop = (String, String, Vec<String>);

async fn hops_received(server: &MockServer) -> Vec<Hop> {
    server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .map(|request| {
            let marks = request
                .headers
                .get_all("x-hop-count")
                .iter()
                .map(|value| value.to_str().unwrap().to_string())
                .collect();
            (
                request.method.to_string(),
                request.url.path().to_string(),
                marks,
            )
        })
        .collect()
}

/// A configure that derives a header from the one it finds, so a hop carrying configure's
/// output from the hop before shows it; it records what it was handed.
fn counting_hops(entered: &Arc<Mutex<Vec<(String, Option<String>)>>>) -> RequestOptions {
    let seen = Arc::clone(entered);
    RequestOptions::new().configure(move |request| {
        // Set by configure alone, so a hop carrying configure's output shows it here.
        let count = request
            .headers()
            .get("x-hop-count")
            .map(|value| value.to_str().unwrap().to_string());
        seen.lock()
            .unwrap()
            .push((request.method().to_string(), count.clone()));
        let derived = format!("{}+1", count.unwrap_or_default());
        request
            .headers_mut()
            .insert("x-hop-count", derived.parse().unwrap());
    })
}

#[tokio::test]
async fn configure_transforms_each_redirect_hop_once_from_the_sdks_request() {
    // A read through a 302, a 307 and a 308: each hop is rebuilt from the SDK's own request
    // and dressed afresh, so a configure that derives a header from the one it finds
    // transforms each hop exactly once, never its own output from the hop before.
    let server = MockServer::start().await;
    mount_get_redirect_chain(&server).await;
    let transport = Shared::new();
    let entered = Arc::new(Mutex::new(Vec::new()));
    let read = account(&server, &transport)
        .with_request_options(counting_hops(&entered))
        .boards()
        .get("1")
        .await
        .unwrap();
    assert_eq!(read.id, "1");

    assert_eq!(
        *entered.lock().unwrap(),
        vec![("GET".to_string(), None); 4],
        "configure sees the SDK's request on every hop, never its own output"
    );
    let hop = |at: &str| -> Hop { ("GET".into(), at.into(), vec!["+1".to_string()]) };
    assert_eq!(
        hops_received(&server).await,
        vec![
            hop("/999/boards/1"),
            hop("/999/a"),
            hop("/999/b"),
            hop("/999/c"),
        ],
        "each hop transformed exactly once"
    );
}

#[tokio::test]
async fn a_post_answered_307_is_not_followed_and_configure_runs_once() {
    // A write's redirect is the answer (basecamp-sdk SPEC §13 "Redirect Handling"): a 307
    // would resend the body to /999/a, so the call fails with the 307 after one request.
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/boards.json"))
        .respond_with(
            ResponseTemplate::new(307)
                .insert_header("Location", "/999/a")
                .insert_header("X-Request-Id", "req-307"),
        )
        .mount(&server)
        .await;
    Mock::given(path("/999/a"))
        .respond_with(ResponseTemplate::new(201).set_body_json(board(1)))
        .mount(&server)
        .await;
    let transport = Shared::new();
    let entered = Arc::new(Mutex::new(Vec::new()));
    let error = account(&server, &transport)
        .with_request_options(counting_hops(&entered))
        .boards()
        .create(&CreateBoardRequestContent {
            name: "B".to_string(),
            ..Default::default()
        })
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.http_status(), Some(307));
    assert_eq!(error.request_id(), Some("req-307"));
    assert_eq!(*entered.lock().unwrap(), vec![("POST".to_string(), None)]);
    assert_eq!(
        hops_received(&server).await,
        vec![(
            "POST".to_string(),
            "/999/boards.json".to_string(),
            vec!["+1".to_string()]
        )]
    );
}

#[tokio::test]
async fn configure_moves_a_redirect_hop_and_its_location_resolves_from_where_it_went() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", "/999/old/a"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/new/a"))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", "b"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/new/b"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(2)))
        .mount(&server)
        .await;
    let transport = Shared::new();
    let options = RequestOptions::new().configure(|request| {
        let moved = request.uri().to_string().replace("/999/old/", "/999/new/");
        *request.uri_mut() = moved.parse().unwrap();
    });
    account(&server, &transport)
        .with_request_options(options)
        .boards()
        .get("1")
        .await
        .unwrap();
    let paths: Vec<_> = server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .map(|request| request.url.path().to_string())
        .collect();
    assert_eq!(paths, vec!["/999/boards/1", "/999/new/a", "/999/new/b"]);
}

#[tokio::test]
async fn the_caches_validator_stays_behind_on_a_redirect() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_json(board(1)),
        )
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", "/999/boards/2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(2)))
        .mount(&server)
        .await;
    let transport = Shared::new();
    let account = builder(&server, &transport)
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("1").await.unwrap();
    // A value alone leaves the cache in use: its validator goes to the URL it is for only.
    account
        .with_request_options(RequestOptions::new().value(AppPolicy::CacheThenNetwork))
        .boards()
        .get("1")
        .await
        .unwrap();
    let received = server.received_requests().await.unwrap();
    let validators: Vec<_> = received
        .iter()
        .map(|request| request.headers.get("if-none-match").cloned())
        .collect();
    assert_eq!(
        validators,
        vec![None, Some("\"v1\"".parse().unwrap()), None]
    );
}

#[tokio::test]
async fn empty_options_change_nothing_and_options_do_not_outlive_their_scope() {
    let server = MockServer::start().await;
    mount_board(&server).await;
    let transport = Shared::new();
    let plain = account(&server, &transport);
    plain.boards().get("1").await.unwrap();
    plain
        .with_request_options(RequestOptions::new())
        .boards()
        .get("1")
        .await
        .unwrap();
    plain
        .with_request_options(tagged())
        .boards()
        .get("1")
        .await
        .unwrap();
    plain.boards().get("1").await.unwrap();
    assert_eq!(
        transport.seen(),
        vec![Entry::Send, Entry::Send, CARRIED, Entry::Send]
    );
    let received = server.received_requests().await.unwrap();
    assert_eq!(received[0].headers, received[1].headers);
    assert_eq!(received[0].url, received[1].url);
    assert!(received[3].headers.get("x-request-tag").is_none());
    assert!(plain.request_options().is_none());
}

#[tokio::test]
async fn a_caller_conditional_get_is_its_own_and_the_cache_steps_aside() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .and(header("If-None-Match", "\"mine\""))
        .respond_with(ResponseTemplate::new(304))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .and(header("If-None-Match", "\"v1\""))
        .respond_with(ResponseTemplate::new(304))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_json(board(1)),
        )
        .mount(&server)
        .await;
    let transport = Shared::new();
    let account = builder(&server, &transport)
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("1").await.unwrap();

    // The caller's own validator goes out, not the cache's, and its 304 is not answered
    // from the store: it is the generic non-2xx failure.
    let error = account
        .with_request_options(RequestOptions::new().header("If-None-Match", "\"mine\""))
        .boards()
        .get("1")
        .await
        .unwrap_err();
    assert_eq!(error.http_status(), Some(304));
    // Any caller header steps the cache aside: no validator of its own.
    account
        .with_request_options(RequestOptions::new().header("X-Request-Tag", "t"))
        .boards()
        .get("1")
        .await
        .unwrap();
    // A value alone leaves the cache in use: the 304 is answered from the store.
    let cached = account
        .with_request_options(RequestOptions::new().value(AppPolicy::CacheThenNetwork))
        .get("/boards/1")
        .await
        .unwrap();
    assert!(cached.from_cache);

    let received = server.received_requests().await.unwrap();
    let validators: Vec<_> = received
        .iter()
        .map(|request| {
            request
                .headers
                .get("if-none-match")
                .map(|value| value.to_str().unwrap().to_string())
        })
        .collect();
    assert_eq!(
        validators,
        vec![
            None,
            Some("\"mine\"".to_string()),
            None,
            Some("\"v1\"".to_string())
        ]
    );
}

/// Over the shipped transport, to a real socket: the caller's header arrives, the opaque
/// value does not.
#[tokio::test]
async fn values_never_reach_the_wire() {
    #[derive(Clone)]
    struct Secret(&'static str);

    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/1"))
        .and(header("x-request-tag", "tag-1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(1)))
        .expect(1)
        .mount(&server)
        .await;
    let options = tagged().value(Secret("must-not-be-sent"));
    assert_eq!(options.get::<Secret>().unwrap().0, "must-not-be-sent");
    support::account(&server)
        .with_request_options(options)
        .boards()
        .get("1")
        .await
        .unwrap();
    let received = server.received_requests().await.unwrap();
    let wire = format!("{:?}", received[0].headers);
    assert!(!wire.contains("must-not-be-sent"), "{wire}");
    assert!(!wire.to_lowercase().contains("cachethennetwork"), "{wire}");
    let mut names: Vec<String> = received[0]
        .headers
        .keys()
        .map(|name| name.as_str().to_string())
        .filter(|name| name != "x-request-tag")
        .collect();
    names.sort_unstable();
    assert!(
        names.iter().all(|name| [
            "accept",
            "accept-encoding",
            "authorization",
            "host",
            "user-agent"
        ]
        .contains(&name.as_str())),
        "{names:?}"
    );
}

/// Carrying options must not cost \`Operation\`, \`Page\` or the clients the auto traits they
/// had.
#[test]
fn carriers_stay_unwind_safe_and_send() {
    fn unwind_safe<T: std::panic::UnwindSafe + std::panic::RefUnwindSafe>() {}
    fn send_sync<T: Send + Sync>() {}
    unwind_safe::<fizzy_sdk::Operation>();
    unwind_safe::<fizzy_sdk::Page<Vec<i64>>>();
    send_sync::<Client>();
    send_sync::<AccountClient>();
    send_sync::<fizzy_sdk::Page<Vec<i64>>>();
}
