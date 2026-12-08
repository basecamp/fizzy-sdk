//! The SDK-owned cache policy (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads",
//! §17 "ETag Caching"): how a read under each [`CachePolicy`] uses the response cache, what
//! it asks of a transport and an app executor without one, and how the cache keys and
//! drops what it holds. Ported from basecamp-sdk's Go `etag_store_test.go` and
//! `executor_test.go`, onto Fizzy's boards.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::cache::{InMemoryCache, ResponseCache};
use fizzy_sdk::http::{Body, HeaderMap, HttpClient, Request, ReqwestClient, Response, StatusCode};
use fizzy_sdk::models::{CreateBoardRequestContent, UpdateBoardRequestContent};
use fizzy_sdk::observability::{Hooks, RequestInfo, RequestResult};
use fizzy_sdk::{
    AccountClient, AuthStrategy, CachePolicy, Client, Config, DefaultExecutor, Error, ErrorCode,
    ExecutorError, ExecutorRequest, ExecutorResponse, RequestExecutor, RequestOptions,
};
use serde_json::json;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

fn board(id: u32) -> serde_json::Value {
    json!({"id": id.to_string(), "name": format!("Board {id}"), "all_access": true,
           "created_at": "2026-01-01T00:00:00Z", "url": format!("https://fizzy.do/999/boards/{id}")})
}

/// One store shared by several clients, each under its own identity.
struct SharedCache(Arc<dyn ResponseCache>);

impl ResponseCache for SharedCache {
    fn get(&self, key: &str) -> Option<fizzy_sdk::cache::CachedResponse> {
        self.0.get(key)
    }
    fn set(&self, key: &str, response: fizzy_sdk::cache::CachedResponse) {
        self.0.set(key, response);
    }
    fn invalidate(&self, key: &str) {
        self.0.invalidate(key);
    }
    fn clear(&self) {
        self.0.clear();
    }
}

fn policy(policy: CachePolicy) -> RequestOptions {
    RequestOptions::new().value(policy)
}

/// Board 7 under a validator the test can move: a 304 to the current one, else the board
/// with it.
#[derive(Clone)]
struct Versioned(Arc<Mutex<String>>);

impl Versioned {
    fn new() -> Versioned {
        Versioned(Arc::new(Mutex::new("\"v1\"".into())))
    }

    fn set(&self, etag: &str) {
        *self.0.lock().unwrap() = etag.into();
    }
}

impl wiremock::Respond for Versioned {
    fn respond(&self, request: &wiremock::Request) -> ResponseTemplate {
        let etag = self.0.lock().unwrap().clone();
        if request
            .headers
            .get("if-none-match")
            .is_some_and(|value| *value == *etag)
        {
            return ResponseTemplate::new(304);
        }
        ResponseTemplate::new(200)
            .insert_header("ETag", etag.as_str())
            .set_body_json(board(7))
    }
}

async fn board_server() -> (MockServer, Versioned) {
    let server = MockServer::start().await;
    let versioned = Versioned::new();
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(versioned.clone())
        .mount(&server)
        .await;
    (server, versioned)
}

fn cached_account(server: &MockServer) -> AccountClient {
    support::builder(server)
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
}

async fn sent(server: &MockServer) -> Vec<wiremock::Request> {
    server.received_requests().await.unwrap()
}

fn header(request: &wiremock::Request, name: &str) -> Option<String> {
    request
        .headers
        .get(name)
        .map(|value| value.to_str().unwrap().to_string())
}

#[tokio::test]
async fn cache_only_answers_from_the_store_sending_nothing() {
    let (server, _) = board_server().await;
    let account = cached_account(&server);
    account.boards().get("7").await.unwrap();
    account.get("/boards/7").await.unwrap();
    let before = sent(&server).await.len();

    let cached = account.with_request_options(policy(CachePolicy::CacheOnly));
    let typed = cached.boards().get("7").await.unwrap();
    let raw = cached.get("/boards/7").await.unwrap();

    assert_eq!(typed.name, "Board 7");
    assert!(raw.from_cache);
    assert_eq!(raw.status, 200);
    assert_eq!(
        sent(&server).await.len(),
        before,
        "cache-only reads sent nothing"
    );
}

/// A walk answered from the store resolves its pages as the network walk did: the entry
/// keeps each page's `Link`, and the page siblings read from it too.
#[tokio::test]
async fn a_cache_only_walk_and_page_read_follow_the_stored_links() {
    let server = MockServer::start().await;
    for page in 1..=2u32 {
        let mut answer = ResponseTemplate::new(200)
            .insert_header("ETag", format!("\"p{page}\"").as_str())
            .insert_header("X-Total-Count", "2")
            .set_body_json(json!([board(page)]));
        if page == 1 {
            answer = answer.insert_header("Link", "</999/boards.json?page=2>; rel=\"next\"");
        }
        let mock = Mock::given(method("GET")).and(path("/999/boards.json"));
        let mock = if page == 1 {
            mock.and(wiremock::matchers::query_param_is_missing("page"))
        } else {
            mock.and(wiremock::matchers::query_param("page", "2"))
        };
        mock.respond_with(answer).mount(&server).await;
    }
    let account = cached_account(&server);
    let first = account.boards().list().await.unwrap();
    account.client().next_page(&first).await.unwrap().unwrap();
    let before = sent(&server).await.len();

    let cached = account.with_request_options(policy(CachePolicy::CacheOnly));
    let first = cached.boards().list().await.unwrap();
    // Walked by the unscoped client: the page carries the call's policy.
    let second = account.client().next_page(&first).await.unwrap().unwrap();
    let page = cached.boards().list_page(None).await.unwrap();
    let continued = cached.boards().list_page(page.next()).await.unwrap();

    assert_eq!(first[0].name, "Board 1");
    assert_eq!(first.total_count(), Some(2));
    assert_eq!(second[0].name, "Board 2");
    assert!(account.client().next_page(&second).await.unwrap().is_none());
    assert_eq!(continued[0].name, "Board 2");
    assert_eq!(
        sent(&server).await.len(),
        before,
        "the cache-only walk sent nothing"
    );
}

/// A cache-only walk whose next page was never stored is `cache_miss` there, sending
/// nothing; and a cache-only read never answers from another identity's entry.
#[tokio::test]
async fn a_cache_only_walk_misses_on_a_page_not_stored_and_never_crosses_identities() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"p1\"")
                .insert_header("Link", "</999/boards.json?page=2>; rel=\"next\"")
                .set_body_json(json!([board(1)])),
        )
        .mount(&server)
        .await;
    let cache: Arc<dyn ResponseCache> = Arc::new(InMemoryCache::new());
    let on = |token: &str| {
        support::builder(&server)
            .access_token(token.to_string())
            .cache(SharedCache(cache.clone()))
            .build()
            .unwrap()
            .for_account("999")
            .unwrap()
    };
    let (alice, bob) = (on("alice"), on("bob"));
    alice.boards().list().await.unwrap();
    let before = sent(&server).await.len();

    let cached = alice.with_request_options(policy(CachePolicy::CacheOnly));
    let first = cached.boards().list().await.unwrap();
    let error = alice.client().next_page(&first).await.unwrap_err();
    assert_eq!(error.code(), ErrorCode::CacheMiss);
    let error = bob
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .list()
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::CacheMiss, "bob read alice's entry");
    assert_eq!(sent(&server).await.len(), before);
}

/// Cache-only with nothing stored, or with the store stepped aside for a caller header or
/// a `configure` hook, is `cache_miss`, not retryable, and sends nothing.
#[tokio::test]
async fn a_cache_only_miss_sends_nothing() {
    for (name, options) in [
        ("no entry", policy(CachePolicy::CacheOnly)),
        (
            "caller header",
            policy(CachePolicy::CacheOnly).header("Accept-Language", "fr"),
        ),
        (
            "caller Cache-Control",
            policy(CachePolicy::CacheOnly).header("Cache-Control", "max-age=60"),
        ),
        (
            "configure",
            policy(CachePolicy::CacheOnly).configure(|_| {}),
        ),
    ] {
        let (server, _) = board_server().await;
        let account = cached_account(&server);
        if name != "no entry" {
            account.boards().get("7").await.unwrap();
        }
        let before = sent(&server).await.len();
        let scoped = account.with_request_options(options);
        for error in [
            scoped.boards().get("7").await.unwrap_err(),
            scoped.get("/boards/7").await.unwrap_err(),
        ] {
            assert_eq!(error.code(), ErrorCode::CacheMiss, "{name}");
            assert!(!error.is_retryable(), "{name}");
        }
        assert_eq!(
            sent(&server).await.len(),
            before,
            "{name}: a miss sent nothing"
        );
    }
}

/// Network-only goes to the origin with the stored validator and `no-cache`, and stores the
/// answer.
#[tokio::test]
async fn network_only_revalidates_and_stores() {
    let (server, versioned) = board_server().await;
    let account = cached_account(&server);
    account.boards().get("7").await.unwrap();
    versioned.set("\"v2\"");

    account
        .with_request_options(policy(CachePolicy::NetworkOnly))
        .boards()
        .get("7")
        .await
        .unwrap();
    account.boards().get("7").await.unwrap();

    let requests = sent(&server).await;
    assert_eq!(
        header(&requests[1], "if-none-match").as_deref(),
        Some("\"v1\"")
    );
    assert_eq!(
        header(&requests[1], "cache-control").as_deref(),
        Some("no-cache")
    );
    assert_eq!(
        header(&requests[2], "if-none-match").as_deref(),
        Some("\"v2\""),
        "the network-only answer was stored"
    );
    assert_eq!(header(&requests[2], "cache-control"), None);
}

/// A write under cache-only, with a store, is sent and carries no directive.
#[tokio::test]
async fn a_write_under_cache_only_is_sent() {
    let server = MockServer::start().await;
    Mock::given(method("PATCH"))
        .and(path("/999/boards/7"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(7)))
        .mount(&server)
        .await;
    let account = cached_account(&server);
    let update: UpdateBoardRequestContent = serde_json::from_value(json!({"name": "B"})).unwrap();
    account
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .update("7", &update)
        .await
        .unwrap();
    let requests = sent(&server).await;
    assert_eq!(requests.len(), 1);
    assert_eq!(header(&requests[0], "cache-control"), None);
}

/// An app transport: records the policy each request's options carried.
#[derive(Clone, Default)]
struct PolicyTransport {
    inner: ReqwestClient,
    seen: Arc<Mutex<Vec<Option<CachePolicy>>>>,
}

#[async_trait]
impl HttpClient for PolicyTransport {
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
        self.seen.lock().unwrap().push(None);
        self.inner.send(request).await
    }

    async fn send_with_options(
        &self,
        request: Request<Bytes>,
        options: &RequestOptions,
    ) -> Result<Response<Body>, Error> {
        self.seen
            .lock()
            .unwrap()
            .push(options.get::<CachePolicy>().copied());
        self.inner.send(request).await
    }
}

/// Without a store a GET carries the policy's directive, set before the caller's headers,
/// and the transport gets the policy with the options; a write carries none.
#[tokio::test]
async fn without_a_store_the_policy_is_a_directive_and_reaches_the_transport() {
    for (name, options, write, want) in [
        ("default", policy(CachePolicy::Default), false, None),
        (
            "cache-only",
            policy(CachePolicy::CacheOnly),
            false,
            Some("only-if-cached"),
        ),
        (
            "network-only",
            policy(CachePolicy::NetworkOnly),
            false,
            Some("no-cache"),
        ),
        (
            "caller's own wins",
            policy(CachePolicy::CacheOnly).header("Cache-Control", "max-age=0"),
            false,
            Some("max-age=0"),
        ),
        ("write", policy(CachePolicy::CacheOnly), true, None),
    ] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/999/boards/7"))
            .respond_with(ResponseTemplate::new(200).set_body_json(board(7)))
            .mount(&server)
            .await;
        Mock::given(method("POST"))
            .and(path("/999/boards.json"))
            .respond_with(ResponseTemplate::new(201).set_body_json(board(7)))
            .mount(&server)
            .await;
        let transport = PolicyTransport::default();
        let set = options.get::<CachePolicy>().copied();
        let account = support::builder(&server)
            .http_client(transport.clone())
            .build()
            .unwrap()
            .for_account("999")
            .unwrap()
            .with_request_options(options);
        if write {
            let body: CreateBoardRequestContent =
                serde_json::from_value(json!({"name": "B"})).unwrap();
            account.boards().create(&body).await.unwrap();
        } else {
            account.boards().get("7").await.unwrap();
        }
        let requests = sent(&server).await;
        assert_eq!(requests.len(), 1, "{name}");
        assert_eq!(
            header(&requests[0], "cache-control").as_deref(),
            want,
            "{name}"
        );
        assert_eq!(*transport.seen.lock().unwrap(), [set], "{name}");
    }
}

/// An app's executor: answers 200 (201 for a POST) and records what it was handed.
#[derive(Clone, Default)]
struct Recording(Arc<Mutex<Vec<ExecutorRequest>>>);

#[async_trait]
impl RequestExecutor for Recording {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let status = if request.method == fizzy_sdk::http::Method::POST {
            StatusCode::CREATED
        } else {
            StatusCode::OK
        };
        self.0.lock().unwrap().push(request);
        Ok(ExecutorResponse::new(
            status,
            HeaderMap::new(),
            serde_json::to_vec(&board(7)).unwrap(),
        ))
    }
}

/// Under an app executor the policy reaches `execute` in the options and as the directive;
/// a write's options carry `Default` and no directive.
#[tokio::test]
async fn the_policy_reaches_an_app_executor_and_a_write_carries_default() {
    let executor = Recording::default();
    let account = Client::builder(Config::default().with_base_url("https://fizzy.example"))
        .executor(executor.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(policy(CachePolicy::CacheOnly));
    account.boards().get("7").await.unwrap();
    let body: CreateBoardRequestContent = serde_json::from_value(json!({"name": "B"})).unwrap();
    account.boards().create(&body).await.unwrap();

    let seen = executor.0.lock().unwrap().clone();
    let (read, write) = (&seen[0], &seen[1]);
    assert_eq!(
        read.request_options.get::<CachePolicy>(),
        Some(&CachePolicy::CacheOnly)
    );
    assert_eq!(read.headers.get("cache-control").unwrap(), "only-if-cached");
    assert_eq!(
        write.request_options.get::<CachePolicy>(),
        Some(&CachePolicy::Default)
    );
    assert!(write.headers.get("cache-control").is_none());
}

/// An app executor over a default executor with a store: hands it the request as given.
struct Wrapping(DefaultExecutor);

#[async_trait]
impl RequestExecutor for Wrapping {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.0.execute(request).await
    }
}

fn wrapped_account(server: &MockServer) -> AccountClient {
    let stack = support::builder(server)
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    Client::builder(Config::default().with_base_url(server.uri()))
        .executor(Wrapping(stack.default_executor().unwrap()))
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
}

/// The request's options govern the default executor: cache-only through a wrapper is
/// answered from its store, and a caller header makes the store step aside.
#[tokio::test]
async fn a_wrapped_default_executor_reads_the_policy_from_the_request() {
    let (server, _) = board_server().await;
    let account = wrapped_account(&server);
    account.boards().get("7").await.unwrap();
    let before = sent(&server).await.len();

    let board = account
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap();
    assert_eq!(board.name, "Board 7");
    assert_eq!(
        sent(&server).await.len(),
        before,
        "cache-only through a wrapper sent nothing"
    );

    account
        .with_request_options(RequestOptions::new().header("Accept-Language", "fr"))
        .boards()
        .get("7")
        .await
        .unwrap();
    let requests = sent(&server).await;
    assert_eq!(
        header(requests.last().unwrap(), "if-none-match"),
        None,
        "a caller header through a wrapper still sent the stored validator"
    );
}

/// The request's options are what the default executor obeys: a wrapper that rewrites the
/// policy and drops the directive is obeyed over what the call carried.
#[tokio::test]
async fn a_default_executor_obeys_the_requests_options() {
    struct Rewriting(DefaultExecutor);

    #[async_trait]
    impl RequestExecutor for Rewriting {
        async fn execute(
            &self,
            mut request: ExecutorRequest,
        ) -> Result<ExecutorResponse, ExecutorError> {
            request.request_options = request.request_options.value(CachePolicy::NetworkOnly);
            request.headers.remove("cache-control");
            self.0.execute(request).await
        }
    }

    let (server, _) = board_server().await;
    let stack = support::builder(&server)
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    let board = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(Rewriting(stack.default_executor().unwrap()))
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap();
    assert_eq!(board.name, "Board 7");
    let requests = sent(&server).await;
    assert_eq!(requests.len(), 1, "the rewritten policy went to the origin");
    assert_eq!(
        header(&requests[0], "cache-control").as_deref(),
        Some("no-cache")
    );
}

/// A cache-only miss on the default executor is `cache_miss`, not a retryable 504, even
/// when the caller's own `Cache-Control` replaced `only-if-cached`.
#[tokio::test]
async fn a_default_executor_cache_only_miss_under_a_caller_cache_control_is_cache_miss() {
    let (server, _) = board_server().await;
    let error = wrapped_account(&server)
        .with_request_options(policy(CachePolicy::CacheOnly).header("Cache-Control", "max-age=60"))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::CacheMiss);
    assert!(!error.is_retryable());
    assert!(sent(&server).await.is_empty());
}

#[derive(Default)]
struct Paired {
    starts: AtomicUsize,
    ends: AtomicUsize,
}

impl Hooks for Paired {
    fn on_request_start(&self, _info: &RequestInfo) {
        self.starts.fetch_add(1, Ordering::SeqCst);
    }

    fn on_request_end(&self, _info: &RequestInfo, _result: &RequestResult<'_>) {
        self.ends.fetch_add(1, Ordering::SeqCst);
    }
}

/// A cache-only read sends nothing, so no request hook fires for it, and every request
/// start still has its end.
#[tokio::test]
async fn a_cache_only_read_fires_no_request_hooks() {
    let (server, _) = board_server().await;
    let hooks = Arc::new(Paired::default());
    let account = support::builder(&server)
        .cache(InMemoryCache::new())
        .hooks(hooks.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("7").await.unwrap();
    let warm = hooks.starts.load(Ordering::SeqCst);

    let cached = account.with_request_options(policy(CachePolicy::CacheOnly));
    cached.boards().get("7").await.unwrap();
    cached.get("/boards/7").await.unwrap();
    cached.boards().get("8").await.unwrap_err();
    cached.get("/boards/8").await.unwrap_err();

    assert_eq!(hooks.starts.load(Ordering::SeqCst), warm);
    assert_eq!(hooks.ends.load(Ordering::SeqCst), warm);
}

/// 401, 403, 404 and 410 remove the entry: a cache-only read after one is a miss.
#[tokio::test]
async fn an_evicting_status_removes_the_entry() {
    for status in [401, 403, 404, 410] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/999/boards/7"))
            .respond_with(
                ResponseTemplate::new(200)
                    .insert_header("ETag", "\"v1\"")
                    .set_body_json(board(7)),
            )
            .up_to_n_times(1)
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/999/boards/7"))
            .respond_with(ResponseTemplate::new(status))
            .mount(&server)
            .await;
        let account = cached_account(&server);
        account.boards().get("7").await.unwrap();
        let cached = account.with_request_options(policy(CachePolicy::CacheOnly));
        cached.boards().get("7").await.unwrap();

        let error = account.boards().get("7").await.unwrap_err();
        assert_eq!(error.http_status(), Some(status), "{status}");
        let requests = sent(&server).await;
        assert_eq!(
            header(&requests[1], "if-none-match").as_deref(),
            Some("\"v1\"")
        );
        let after = cached.boards().get("7").await.unwrap_err();
        assert_eq!(
            after.code(),
            ErrorCode::CacheMiss,
            "{status} left the entry"
        );
    }
}

/// An auth strategy that sets the headers it is given, as a custom one may.
struct Headers(Vec<(&'static str, &'static str)>);

#[async_trait]
impl AuthStrategy for Headers {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        for (name, value) in &self.0 {
            request.headers_mut().append(*name, value.parse().unwrap());
        }
        Ok(())
    }
}

/// Answers 304 to `If-None-Match: "v1"`; else the board named for the request's
/// `X-Api-Key` and `Cookie`.
struct BoardOfIdentity;

impl wiremock::Respond for BoardOfIdentity {
    fn respond(&self, request: &wiremock::Request) -> ResponseTemplate {
        if header(request, "if-none-match").as_deref() == Some("\"v1\"") {
            return ResponseTemplate::new(304);
        }
        let who = format!(
            "{}/{}",
            header(request, "x-api-key").unwrap_or_default(),
            header(request, "cookie").unwrap_or_default()
        );
        ResponseTemplate::new(200)
            .insert_header("ETag", "\"v1\"")
            .set_body_json(json!({"id": "7", "name": who, "all_access": true,
                                  "created_at": "2026-01-01T00:00:00Z"}))
    }
}

/// The store keys on every credential the request carries, by name and value: the same
/// `Authorization` beside two cookies, or a header of the strategy's own, never shares an
/// entry, and is still cached for each identity.
#[tokio::test]
async fn every_credential_the_strategy_sets_keys_the_store() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(BoardOfIdentity)
        .mount(&server)
        .await;
    let cache: Arc<dyn ResponseCache> = Arc::new(InMemoryCache::new());
    let on = |headers: Vec<(&'static str, &'static str)>| {
        Client::builder(Config::default().with_base_url(server.uri()))
            .auth_strategy(Headers(headers))
            .cache(SharedCache(cache.clone()))
            .build()
            .unwrap()
            .for_account("999")
            .unwrap()
    };
    let alice = on(vec![
        ("authorization", "Bearer shared"),
        ("cookie", "session_token=alice"),
    ]);
    let bob = on(vec![
        ("authorization", "Bearer shared"),
        ("cookie", "session_token=bob"),
    ]);
    let carol = on(vec![("x-api-key", "carol")]);
    let dave = on(vec![("x-api-key", "dave")]);

    for _ in 0..2 {
        for (account, want) in [
            (&alice, "/session_token=alice"),
            (&bob, "/session_token=bob"),
            (&carol, "carol/"),
            (&dave, "dave/"),
        ] {
            assert_eq!(account.boards().get("7").await.unwrap().name, want);
        }
    }
    let validators = sent(&server)
        .await
        .iter()
        .map(|request| header(request, "if-none-match"))
        .collect::<Vec<_>>();
    let v1 = Some("\"v1\"".to_string());
    assert_eq!(
        validators,
        [
            None,
            None,
            None,
            None,
            v1.clone(),
            v1.clone(),
            v1.clone(),
            v1
        ],
        "each identity has its own entry, and each is revalidated"
    );
}

/// An auth strategy that sets its tenant over whatever the request carried.
struct Tenant(&'static str);

#[async_trait]
impl AuthStrategy for Tenant {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        let headers = request.headers_mut();
        headers.insert("authorization", "Bearer shared".parse().unwrap());
        headers.insert("x-tenant", self.0.parse().unwrap());
        Ok(())
    }
}

/// An app executor that hands the default executor a tenant of its own.
struct HandsTenant(DefaultExecutor, &'static str);

#[async_trait]
impl RequestExecutor for HandsTenant {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        request.headers.insert("x-tenant", self.1.parse().unwrap());
        self.0.execute(request).await
    }
}

/// Board 7 named for the request's `X-Tenant`, under a validator of that tenant's.
struct BoardOfTenant;

impl wiremock::Respond for BoardOfTenant {
    fn respond(&self, request: &wiremock::Request) -> ResponseTemplate {
        let tenant = header(request, "x-tenant").unwrap_or_default();
        ResponseTemplate::new(200)
            .insert_header("ETag", format!("\"{tenant}\"").as_str())
            .set_body_json(json!({"id": "7", "name": tenant, "all_access": true,
                                  "created_at": "2026-01-01T00:00:00Z"}))
    }
}

/// The default executor keys the store on the headers it sends: a wrapper that hands its own
/// value for a header the auth strategy sets is answered for that value, and the answer is
/// never stored where a read under the strategy's own value would find it.
#[tokio::test]
async fn a_wrapped_default_executor_keys_on_the_headers_it_sends() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(BoardOfTenant)
        .mount(&server)
        .await;
    let cache: Arc<dyn ResponseCache> = Arc::new(InMemoryCache::new());
    let stack = Client::builder(Config::default().with_base_url(server.uri()))
        .auth_strategy(Tenant("a"))
        .cache(SharedCache(cache.clone()))
        .build()
        .unwrap();
    let wrapped = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(HandsTenant(stack.default_executor().unwrap(), "b"))
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();

    assert_eq!(wrapped.boards().get("7").await.unwrap().name, "b");
    assert_eq!(
        header(&sent(&server).await[0], "x-tenant").as_deref(),
        Some("b")
    );

    let error = stack
        .for_account("999")
        .unwrap()
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(
        error.code(),
        ErrorCode::CacheMiss,
        "tenant a read tenant b's entry"
    );
    let own = wrapped
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap();
    assert_eq!(own.name, "b", "tenant b's answer is stored under tenant b");
    assert_eq!(sent(&server).await.len(), 1);
}

/// A transport answering board 7 with a validator first, then a 403 whose body breaks off.
#[derive(Clone, Default)]
struct ForbiddenBreaksOff(Arc<AtomicUsize>);

#[async_trait]
impl HttpClient for ForbiddenBreaksOff {
    async fn send(&self, _request: Request<Bytes>) -> Result<Response<Body>, Error> {
        let response = if self.0.fetch_add(1, Ordering::SeqCst) == 0 {
            Response::builder()
                .status(200)
                .header("etag", "\"v1\"")
                .header("content-type", "application/json")
                .body(Body::from(Bytes::from(
                    serde_json::to_vec(&board(7)).unwrap(),
                )))
        } else {
            let chunks: Vec<Result<Bytes, Error>> = vec![
                Ok(Bytes::from_static(b"{\"error\":")),
                Err(Error::network(std::io::Error::other("connection reset"))),
            ];
            Response::builder()
                .status(403)
                .header("content-type", "application/json")
                .body(Body::from_stream(futures_util::stream::iter(chunks), None))
        };
        Ok(response.unwrap())
    }
}

/// The entry is removed on an evicting status before its body is read: a 403 whose body
/// breaks off still leaves a cache-only read a miss.
#[tokio::test]
async fn an_evicting_status_whose_body_breaks_off_still_removes_the_entry() {
    let server = MockServer::start().await;
    let transport = ForbiddenBreaksOff::default();
    let account = support::builder(&server)
        .http_client(transport.clone())
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("7").await.unwrap();
    account.boards().get("7").await.unwrap_err();
    let sends = transport.0.load(Ordering::SeqCst);

    let error = account
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::CacheMiss, "the 403 left the entry");
    assert_eq!(transport.0.load(Ordering::SeqCst), sends);
}

/// Board 7's URL across a redirect chain that comes back to it: first the board under
/// `"v1"`, then twice a redirect to board 8, which redirects back, answered at board 7 once
/// with a 304 and once with a new board under `"v2"`.
#[derive(Clone, Default)]
struct BackAgain(Arc<AtomicUsize>);

impl wiremock::Respond for BackAgain {
    fn respond(&self, request: &wiremock::Request) -> ResponseTemplate {
        if request.url.path() == "/999/boards/8" {
            return ResponseTemplate::new(302).insert_header("Location", "/999/boards/7");
        }
        match self.0.fetch_add(1, Ordering::SeqCst) {
            0 => ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_json(board(7)),
            1 | 3 => ResponseTemplate::new(302).insert_header("Location", "/999/boards/8"),
            2 => ResponseTemplate::new(304),
            _ => ResponseTemplate::new(200)
                .insert_header("ETag", "\"v2\"")
                .set_body_json(json!({"id": "7", "name": "Moved", "all_access": true,
                                      "created_at": "2026-01-01T00:00:00Z"})),
        }
    }
}

/// A redirect chain that ends back at the URL it left is still redirected: its 304 does not
/// replay the entry whose validator the first hop left behind, and its 200 is not stored.
#[tokio::test]
async fn a_redirect_back_to_the_same_url_is_neither_answered_from_nor_stored() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .respond_with(BackAgain::default())
        .mount(&server)
        .await;
    let account = cached_account(&server);
    account.boards().get("7").await.unwrap();

    let replayed = account.boards().get("7").await;
    assert!(
        replayed.is_err(),
        "a 304 at the end of a redirect replayed the entry"
    );
    assert_eq!(account.boards().get("7").await.unwrap().name, "Moved");
    let cached = account
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap();
    assert_eq!(cached.name, "Board 7", "the redirected answer was stored");
    let requests = sent(&server).await;
    assert_eq!(
        header(&requests[1], "if-none-match").as_deref(),
        Some("\"v1\"")
    );
    // Each chain sends the validator on its first request only, never on a hop.
    let hops = [&requests[2], &requests[3], &requests[5], &requests[6]];
    assert!(
        hops.iter()
            .all(|request| header(request, "if-none-match").is_none())
    );
}

/// An app executor over a default executor whose retry policy resends a 403.
struct RetriesForbidden(DefaultExecutor);

#[async_trait]
impl RequestExecutor for RetriesForbidden {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let mut policy = request.retry_policy();
        policy.attempts = 2;
        policy.base_delay = std::time::Duration::ZERO;
        policy.retry_on = vec![403].into();
        self.0.execute(request.with_retry_policy(policy)).await
    }
}

/// An evicting status is evicted on the attempt that drew it, even when a retry policy
/// resends it, and the resend carries no validator of the evicted entry.
#[tokio::test]
async fn an_evicting_status_a_retry_policy_resends_is_evicted_first() {
    let server = MockServer::start().await;
    let calls = Arc::new(AtomicUsize::new(0));
    let counter = calls.clone();
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(
            move |_: &wiremock::Request| match counter.fetch_add(1, Ordering::SeqCst) {
                0 => ResponseTemplate::new(200)
                    .insert_header("ETag", "\"v1\"")
                    .set_body_json(board(7)),
                1 => ResponseTemplate::new(403),
                _ => ResponseTemplate::new(200).set_body_json(board(7)),
            },
        )
        .mount(&server)
        .await;
    let stack = support::builder(&server)
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(RetriesForbidden(stack.default_executor().unwrap()))
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("7").await.unwrap();
    account.boards().get("7").await.unwrap();

    let requests = sent(&server).await;
    assert_eq!(requests.len(), 3);
    assert_eq!(
        header(&requests[1], "if-none-match").as_deref(),
        Some("\"v1\"")
    );
    assert_eq!(
        header(&requests[2], "if-none-match"),
        None,
        "the resend after a 403 carried the evicted entry's validator"
    );
    let error = account
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(
        error.code(),
        ErrorCode::CacheMiss,
        "the retried 403 left the entry"
    );
    assert_eq!(sent(&server).await.len(), 3);
}

/// One tenant, set per call, that a strategy and a wrapper both send.
#[derive(Clone)]
struct CurrentTenant(Arc<Mutex<&'static str>>);

#[async_trait]
impl AuthStrategy for CurrentTenant {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        let tenant = *self.0.lock().unwrap();
        let headers = request.headers_mut();
        headers.insert("authorization", "Bearer shared".parse().unwrap());
        headers.insert("x-tenant", tenant.parse().unwrap());
        Ok(())
    }
}

/// An app executor that hands the default executor the same tenant its strategy sets.
struct HandsCurrentTenant(DefaultExecutor, CurrentTenant);

#[async_trait]
impl RequestExecutor for HandsCurrentTenant {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        let tenant = *(self.1).0.lock().unwrap();
        request.headers.insert("x-tenant", tenant.parse().unwrap());
        self.0.execute(request).await
    }
}

/// A header the strategy writes keys the store even when it writes the value the wrapper
/// handed: tenants a and b, each agreed by wrapper and strategy, never share an entry.
#[tokio::test]
async fn a_strategy_header_keys_the_store_when_the_wrapper_hands_the_same_value() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(BoardOfTenant)
        .mount(&server)
        .await;
    let tenant = CurrentTenant(Arc::new(Mutex::new("a")));
    let stack = Client::builder(Config::default().with_base_url(server.uri()))
        .auth_strategy(tenant.clone())
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(HandsCurrentTenant(
            stack.default_executor().unwrap(),
            tenant.clone(),
        ))
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    assert_eq!(account.boards().get("7").await.unwrap().name, "a");

    *tenant.0.lock().unwrap() = "b";
    let error = account
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(
        error.code(),
        ErrorCode::CacheMiss,
        "tenant b read tenant a's entry"
    );
    assert_eq!(sent(&server).await.len(), 1);
    assert_eq!(account.boards().get("7").await.unwrap().name, "b");
    let requests = sent(&server).await;
    assert_eq!(header(&requests[1], "x-tenant").as_deref(), Some("b"));
    assert_eq!(
        header(&requests[1], "if-none-match"),
        None,
        "b sent a's validator"
    );
}

/// A strategy that writes its tenant into `Content-Type`, as a wrapper also hands it.
#[derive(Clone)]
struct TypedTenant(Arc<Mutex<&'static str>>);

impl TypedTenant {
    fn value(&self) -> String {
        format!("application/vnd.tenant-{}+json", *self.0.lock().unwrap())
    }
}

#[async_trait]
impl AuthStrategy for TypedTenant {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        let headers = request.headers_mut();
        headers.insert("authorization", "Bearer shared".parse().unwrap());
        headers.insert("content-type", self.value().parse().unwrap());
        Ok(())
    }
}

struct HandsTypedTenant(DefaultExecutor, TypedTenant);

#[async_trait]
impl RequestExecutor for HandsTypedTenant {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        request
            .headers
            .insert("content-type", self.1.value().parse().unwrap());
        self.0.execute(request).await
    }
}

/// A handed header is keyed by name, so a strategy writing the handed `Content-Type`'s own
/// value cannot hide it: tenants a and b never share an entry.
#[tokio::test]
async fn a_handed_content_type_the_strategy_writes_alike_keys_the_store() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_json(board(7)),
        )
        .mount(&server)
        .await;
    let tenant = TypedTenant(Arc::new(Mutex::new("a")));
    let stack = Client::builder(Config::default().with_base_url(server.uri()))
        .auth_strategy(tenant.clone())
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(HandsTypedTenant(
            stack.default_executor().unwrap(),
            tenant.clone(),
        ))
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("7").await.unwrap();

    *tenant.0.lock().unwrap() = "b";
    let error = account
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(
        error.code(),
        ErrorCode::CacheMiss,
        "tenant b read tenant a's entry"
    );
    assert_eq!(sent(&server).await.len(), 1);
}

/// A strategy that records the headers it is handed to authenticate.
#[derive(Clone, Default)]
struct Witness(Arc<Mutex<Vec<HeaderMap>>>);

#[async_trait]
impl AuthStrategy for Witness {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        self.0.lock().unwrap().push(request.headers().clone());
        request
            .headers_mut()
            .insert("authorization", "Bearer shared".parse().unwrap());
        Ok(())
    }
}

struct HandsApp(DefaultExecutor);

#[async_trait]
impl RequestExecutor for HandsApp {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        request.headers.insert("x-app", "1".parse().unwrap());
        self.0.execute(request).await
    }
}

/// The auth strategy authenticates the request the default executor sends: the handed
/// headers are on it, on a read and a write, with or without a store.
#[tokio::test]
async fn the_strategy_sees_the_handed_headers_through_the_default_executor() {
    for store in [false, true] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/999/boards/7"))
            .respond_with(ResponseTemplate::new(200).set_body_json(board(7)))
            .mount(&server)
            .await;
        Mock::given(method("POST"))
            .and(path("/999/boards.json"))
            .respond_with(ResponseTemplate::new(201).set_body_json(board(7)))
            .mount(&server)
            .await;
        let witness = Witness::default();
        let mut builder = Client::builder(Config::default().with_base_url(server.uri()))
            .auth_strategy(witness.clone());
        if store {
            builder = builder.cache(InMemoryCache::new());
        }
        let stack = builder.build().unwrap();
        let account = Client::builder(Config::default().with_base_url(server.uri()))
            .executor(HandsApp(stack.default_executor().unwrap()))
            .build()
            .unwrap()
            .for_account("999")
            .unwrap();
        account.boards().get("7").await.unwrap();
        let body: CreateBoardRequestContent = serde_json::from_value(json!({"name": "B"})).unwrap();
        account.boards().create(&body).await.unwrap();

        let seen = witness.0.lock().unwrap().clone();
        assert_eq!(seen.len(), 2, "store {store}");
        for headers in &seen {
            assert_eq!(headers.get("x-app").unwrap(), "1", "store {store}");
            assert!(headers.get("accept").is_some(), "store {store}");
            assert!(headers.get("user-agent").is_some(), "store {store}");
        }
    }
}

/// A raw call's own headers are caller headers: the store steps aside for them. It sends no
/// validator of its own over the caller's, stores nothing, and under cache-only is an unsent
/// `cache_miss`.
#[tokio::test]
async fn a_raw_calls_own_headers_step_the_store_aside() {
    let (server, versioned) = board_server().await;
    let account = cached_account(&server);
    account.boards().get("7").await.unwrap();
    versioned.set("\"v2\"");

    let mut raw = account
        .scope()
        .operation(&fizzy_sdk::routes::GET_BOARD, &[&"7"])
        .unwrap();
    raw.header(
        "if-none-match".parse().unwrap(),
        "\"mine\"".parse().unwrap(),
    );
    let board: serde_json::Value = account.client().send(raw).await.unwrap();
    assert_eq!(board["name"], "Board 7");
    account.boards().get("7").await.unwrap();
    let requests = sent(&server).await;
    assert_eq!(
        header(&requests[1], "if-none-match").as_deref(),
        Some("\"mine\"")
    );
    assert_eq!(
        header(&requests[2], "if-none-match").as_deref(),
        Some("\"v1\""),
        "the raw call's answer was stored"
    );

    let before = requests.len();
    let cached = account.with_request_options(policy(CachePolicy::CacheOnly));
    let mut raw = cached
        .scope()
        .operation(&fizzy_sdk::routes::GET_BOARD, &[&"7"])
        .unwrap();
    raw.header("x-trace".parse().unwrap(), "1".parse().unwrap());
    let error = cached
        .client()
        .send::<serde_json::Value>(raw)
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::CacheMiss);
    assert_eq!(sent(&server).await.len(), before);
}

/// Without a store, a raw call's own `Cache-Control` wins over the policy's directive.
#[tokio::test]
async fn a_raw_calls_own_cache_control_wins_over_the_policy() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(ResponseTemplate::new(200).set_body_json(board(7)))
        .mount(&server)
        .await;
    let account = support::builder(&server)
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(policy(CachePolicy::CacheOnly));
    let mut raw = account
        .scope()
        .operation(&fizzy_sdk::routes::GET_BOARD, &[&"7"])
        .unwrap();
    raw.header(
        "cache-control".parse().unwrap(),
        "max-age=0".parse().unwrap(),
    );
    account
        .client()
        .send::<serde_json::Value>(raw)
        .await
        .unwrap();
    let requests = sent(&server).await;
    let values: Vec<_> = requests[0]
        .headers
        .get_all("cache-control")
        .iter()
        .map(|value| value.to_str().unwrap().to_string())
        .collect();
    assert_eq!(values, ["max-age=0"]);
}

/// A strategy that cannot authenticate, and counts its attempts.
#[derive(Clone, Default)]
struct Failing(Arc<AtomicUsize>);

#[async_trait]
impl AuthStrategy for Failing {
    async fn authenticate(&self, _request: &mut Request<Bytes>) -> Result<(), Error> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Err(Error::usage("no credentials"))
    }
}

/// A cache-only call the store steps aside for is a miss whoever asks, so it is decided
/// before the strategy runs: a failing strategy never stands in for the `cache_miss`.
#[tokio::test]
async fn a_stepped_aside_cache_only_miss_runs_no_auth_strategy() {
    let server = MockServer::start().await;
    let failing = Failing::default();
    let error = Client::builder(Config::default().with_base_url(server.uri()))
        .auth_strategy(failing.clone())
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(policy(CachePolicy::CacheOnly).header("Accept-Language", "fr"))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::CacheMiss);
    assert_eq!(failing.0.load(Ordering::SeqCst), 0);
    assert!(sent(&server).await.is_empty());
}

/// An app executor that answers 504, as a cache with nothing stored would, and records what
/// it was handed.
#[derive(Clone, Default)]
struct GatewayTimeout(Arc<Mutex<Vec<ExecutorRequest>>>);

#[async_trait]
impl RequestExecutor for GatewayTimeout {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.0.lock().unwrap().push(request);
        Ok(ExecutorResponse::new(
            StatusCode::GATEWAY_TIMEOUT,
            HeaderMap::new(),
            Vec::new(),
        ))
    }
}

/// Under an app executor, a raw call's own `Cache-Control` wins over the policy's directive:
/// the executor is handed the caller's alone, with the policy still in the options, and its
/// 504 is the gateway's error, not `cache_miss`.
#[tokio::test]
async fn a_raw_calls_own_cache_control_wins_under_an_app_executor() {
    let executor = GatewayTimeout::default();
    let account = Client::builder(Config::default().with_base_url("https://fizzy.example"))
        .executor(executor.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(policy(CachePolicy::CacheOnly));
    let mut raw = account
        .scope()
        .operation(&fizzy_sdk::routes::GET_BOARD, &[&"7"])
        .unwrap();
    raw.header(
        "cache-control".parse().unwrap(),
        "max-age=0".parse().unwrap(),
    );
    let error = account
        .client()
        .send::<serde_json::Value>(raw)
        .await
        .unwrap_err();

    let seen = executor.0.lock().unwrap().clone();
    assert_eq!(seen.len(), 1);
    let values: Vec<_> = seen[0].headers.get_all("cache-control").iter().collect();
    assert_eq!(values, ["max-age=0"]);
    assert_eq!(
        seen[0].request_options.get::<CachePolicy>(),
        Some(&CachePolicy::CacheOnly)
    );
    assert_ne!(error.code(), ErrorCode::CacheMiss);
    assert_eq!(error.http_status(), Some(504));
}

/// The default executor, with no store, sends the directive of the policy in a hand-built
/// request's options when its headers carry none, and a handed `Cache-Control` instead when
/// they carry one. The 504 comes back as the answer, as for any request the executor is
/// handed: the client that built the request reads it as `cache_miss` from what it handed.
#[tokio::test]
async fn a_default_executor_without_a_store_sends_the_options_directive() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(ResponseTemplate::new(504))
        .mount(&server)
        .await;
    let executor = support::builder(&server)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let url: url::Url = format!("{}/999/boards/7", server.uri()).parse().unwrap();
    let cases = [
        (CachePolicy::CacheOnly, None, "only-if-cached"),
        (CachePolicy::NetworkOnly, None, "no-cache"),
        (CachePolicy::CacheOnly, Some("max-age=0"), "max-age=0"),
    ];
    for (index, (policy_set, handed, want)) in cases.into_iter().enumerate() {
        let info = fizzy_sdk::observability::OperationInfo {
            service: "Boards".into(),
            operation: "GetBoard".into(),
            resource_type: "board".into(),
            is_mutation: false,
            resource_id: None,
        };
        let mut request = ExecutorRequest::new(info, fizzy_sdk::http::Method::GET, url.clone());
        request.request_options = policy(policy_set);
        if let Some(value) = handed {
            request
                .headers
                .insert("cache-control", value.parse().unwrap());
        }
        let answer = executor.execute(request).await.unwrap();
        assert_eq!(answer.status, StatusCode::GATEWAY_TIMEOUT);
        let requests = sent(&server).await;
        let values: Vec<_> = requests[index]
            .headers
            .get_all("cache-control")
            .iter()
            .map(|value| value.to_str().unwrap().to_string())
            .collect();
        assert_eq!(values, [want], "{policy_set:?} {handed:?}");
    }
    assert_eq!(
        sent(&server).await.len(),
        3,
        "a 504 to only-if-cached was resent"
    );
}

/// A strategy that writes the bearer every client shares, and its own client's
/// `User-Agent`, the value already on the request.
struct AgentAndBearer(&'static str);

#[async_trait]
impl AuthStrategy for AgentAndBearer {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        let headers = request.headers_mut();
        headers.insert("authorization", "Bearer shared".parse().unwrap());
        headers.insert("user-agent", self.0.parse().unwrap());
        Ok(())
    }
}

/// A header on the request before the strategy runs is keyed by name, so a strategy writing
/// the value already there cannot hide it: clients that differ only in the `User-Agent` their
/// strategies write never share an entry, though they share a store and a bearer.
#[tokio::test]
async fn a_strategy_writing_the_user_agent_already_set_keys_the_store() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/7"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_json(board(7)),
        )
        .mount(&server)
        .await;
    let cache: Arc<dyn ResponseCache> = Arc::new(InMemoryCache::new());
    let on = |agent: &'static str| {
        Client::builder(Config::default().with_base_url(server.uri()))
            .user_agent(agent)
            .auth_strategy(AgentAndBearer(agent))
            .cache(SharedCache(cache.clone()))
            .build()
            .unwrap()
            .for_account("999")
            .unwrap()
    };
    let (a, b) = (on("agent-a"), on("agent-b"));
    a.boards().get("7").await.unwrap();
    let hit = a
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await;
    assert!(hit.is_ok(), "a's own entry answers a's cache-only read");

    let error = b
        .with_request_options(policy(CachePolicy::CacheOnly))
        .boards()
        .get("7")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::CacheMiss, "b read a's entry");
    assert_eq!(sent(&server).await.len(), 1);
}
