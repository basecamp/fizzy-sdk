//! The request executor seam (basecamp-sdk SPEC §13 "Request Executor"): a client built on
//! an app's executor sends each request through it once and maps the answer; the default
//! executor is the SDK's own stack and passes the shipped conformance suite.

#![cfg(all(feature = "executor-conformance", feature = "reqwest"))]
#![allow(clippy::unwrap_used, missing_docs)]

use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::cache::InMemoryCache;
use fizzy_sdk::error::EXIT_CACHE_MISS;
use fizzy_sdk::executor_conformance;
use fizzy_sdk::http::{HeaderMap, HeaderValue, Method, ReqwestClient, StatusCode};
use fizzy_sdk::models::CreateBoardRequestContent;
use fizzy_sdk::observability::{
    Hooks, OperationInfo, OperationState, RequestInfo, RequestResult,
};
use fizzy_sdk::{
    AccountClient, Client, Config, Error, ErrorCode, ExecutorError, ExecutorRequest,
    ExecutorResponse, RequestExecutor, RequestOptions,
};
use futures_util::StreamExt;
use wiremock::matchers::{header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

const BOARD: &str = r#"{"id":"b1","name":"Board","all_access":true,"created_at":"2025-01-01T00:00:00Z"}"#;

/// What the app executor answers next.
enum Outcome {
    Answer(ExecutorResponse),
    Fail(ExecutorError),
}

fn answer(status: u16, body: &'static str) -> Outcome {
    Outcome::Answer(ExecutorResponse::new(
        StatusCode::from_u16(status).unwrap(),
        HeaderMap::new(),
        Bytes::from_static(body.as_bytes()),
    ))
}

/// An app's executor: answers from a script and records every request it is handed.
#[derive(Default)]
struct AppExecutor {
    script: Mutex<VecDeque<Outcome>>,
    seen: Mutex<Vec<ExecutorRequest>>,
    progress: bool,
}

impl AppExecutor {
    fn answering(outcomes: Vec<Outcome>) -> Arc<AppExecutor> {
        Arc::new(AppExecutor {
            script: Mutex::new(outcomes.into()),
            ..AppExecutor::default()
        })
    }

    fn calls(&self) -> usize {
        self.seen.lock().unwrap().len()
    }

    fn last(&self) -> ExecutorRequest {
        self.seen.lock().unwrap().last().cloned().unwrap()
    }
}

#[async_trait]
impl RequestExecutor for AppExecutor {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.seen.lock().unwrap().push(request);
        match self.script.lock().unwrap().pop_front() {
            Some(Outcome::Answer(response)) => Ok(response),
            Some(Outcome::Fail(error)) => Err(error),
            None => Ok(ExecutorResponse::new(StatusCode::OK, HeaderMap::new(), "[]")),
        }
    }

    fn supports_upload_progress(&self) -> bool {
        self.progress
    }
}

fn config() -> Config {
    Config::default().with_base_url("https://fizzy.example")
}

fn account_on(executor: Arc<AppExecutor>) -> AccountClient {
    Client::builder(config())
        .executor(executor)
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
}

/// The SDK's own stack, with backoffs short enough for a test.
fn quick_stack() -> Client {
    Client::builder(Config::default().with_base_url("http://127.0.0.1:9"))
        .access_token("token")
        .base_delay(std::time::Duration::from_millis(5))
        .max_jitter(std::time::Duration::ZERO)
        .build()
        .unwrap()
}

#[tokio::test]
async fn the_default_executor_passes_the_conformance_suite() {
    let client = quick_stack();
    let report = executor_conformance::run(client.default_executor().unwrap()).await;
    assert!(report.passed(), "{report}");
    assert_eq!(report.cases.len(), 8, "{report}");
}

/// Sends a POST twice: the mistake non-idempotent-once is there to catch.
struct RetriesPost<E>(E);

#[async_trait]
impl<E: RequestExecutor> RequestExecutor for RetriesPost<E> {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        if request.method == Method::POST {
            let _ = self.0.execute(request.clone()).await;
        }
        self.0.execute(request).await
    }
}

/// Keeps a validator of its own and hands the origin's 304 back raw: the mistake the
/// revalidation case is there to catch.
struct RawNotModified<E>(E);

#[async_trait]
impl<E: RequestExecutor> RequestExecutor for RawNotModified<E> {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        if request.method == Method::GET {
            request
                .headers
                .insert("if-none-match", HeaderValue::from_static("\"v1\""));
        }
        self.0.execute(request).await
    }
}

#[tokio::test]
async fn an_executor_that_breaks_a_rule_fails_the_case_that_names_it() {
    let client = quick_stack();

    let report = executor_conformance::run(RetriesPost(client.default_executor().unwrap())).await;
    assert!(!report.case("non-idempotent-once").unwrap().passed(), "{report}");

    let report =
        executor_conformance::run(RawNotModified(client.default_executor().unwrap())).await;
    assert!(!report.case("revalidation").unwrap().passed(), "{report}");
}

#[tokio::test]
async fn each_call_is_one_execute_whatever_the_status_and_maps_it() {
    for (status, code) in [
        (401, ErrorCode::AuthRequired),
        (403, ErrorCode::Forbidden),
        (404, ErrorCode::NotFound),
        (422, ErrorCode::Validation),
        (429, ErrorCode::RateLimit),
        (500, ErrorCode::ApiError),
        (503, ErrorCode::ApiError),
    ] {
        let executor = AppExecutor::answering(vec![answer(status, r#"{"error":"no"}"#)]);
        let error = account_on(executor.clone())
            .boards()
            .get("b1")
            .await
            .unwrap_err();
        assert_eq!(error.code(), code, "{status}");
        assert_eq!(error.http_status(), Some(status));
        assert_eq!(executor.calls(), 1, "{status} was resent");
    }
}

#[tokio::test]
async fn a_post_answered_503_is_one_execute_and_marked_not_idempotent() {
    let executor = AppExecutor::answering(vec![answer(503, "")]);
    let request = CreateBoardRequestContent {
        name: "New".into(),
        ..Default::default()
    };
    let error = account_on(executor.clone())
        .boards()
        .create(&request)
        .await
        .unwrap_err();
    assert_eq!(error.http_status(), Some(503));
    assert_eq!(executor.calls(), 1);
    let sent = executor.last();
    assert!(!sent.idempotent);
    assert_eq!(sent.retry_policy().attempts, 1);
}

#[tokio::test]
async fn a_status_outside_200_to_599_is_a_usage_error() {
    for status in [101, 199, 600] {
        let executor = AppExecutor::answering(vec![Outcome::Answer(ExecutorResponse::new(
            StatusCode::from_u16(status).unwrap(),
            HeaderMap::new(),
            Bytes::new(),
        ))]);
        let error = account_on(executor).boards().get("b1").await.unwrap_err();
        assert_eq!(error.code(), ErrorCode::Usage, "{status}");
    }
}

#[tokio::test]
async fn the_request_carries_the_descriptive_and_caller_headers_and_no_authorization() {
    let executor = AppExecutor::answering(vec![answer(200, BOARD)]);
    let client = Client::builder(config())
        .access_token("secret-token")
        .executor(executor.clone())
        .build()
        .unwrap();
    let account = client
        .for_account("999")
        .unwrap()
        .with_request_options(RequestOptions::new().header("X-Trace", "abc"));
    let board = account.boards().get("b1").await.unwrap();
    assert_eq!(board.name, "Board");

    let sent = executor.last();
    assert_eq!(sent.method, Method::GET);
    assert_eq!(sent.url.as_str(), "https://fizzy.example/999/boards/b1");
    assert_eq!(sent.operation.operation, "GetBoard");
    assert!(sent.headers.get("authorization").is_none());
    assert!(sent.headers.get("user-agent").is_some());
    assert_eq!(sent.headers["accept"], "application/json");
    assert_eq!(sent.headers["x-trace"], "abc");
    assert_eq!(
        sent.request_options.headers().next().map(|(name, _)| name),
        Some("X-Trace")
    );
    assert!(sent.idempotent);
    assert!(!format!("{sent:?}").contains("secret-token"));
}

#[tokio::test]
async fn a_json_body_reaches_the_executor_as_bytes() {
    let executor = AppExecutor::answering(vec![answer(201, BOARD)]);
    let request = CreateBoardRequestContent {
        name: "New".into(),
        ..Default::default()
    };
    account_on(executor.clone())
        .boards()
        .create(&request)
        .await
        .unwrap();
    let sent = executor.last();
    assert_eq!(sent.headers["content-type"], "application/json");
    let body = sent.body.unwrap();
    assert_eq!(body.content_type(), "application/json");
    let json: serde_json::Value = serde_json::from_slice(body.as_bytes().unwrap()).unwrap();
    assert_eq!(json["name"], "New");
}

#[tokio::test]
async fn an_owned_header_and_configure_are_refused_before_execute() {
    let executor = AppExecutor::answering(vec![]);
    let account = account_on(executor.clone());
    let error = account
        .with_request_options(RequestOptions::new().header("Authorization", "Bearer x"))
        .boards()
        .get("b1")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    let error = account
        .with_request_options(RequestOptions::new().configure(|_request| {}))
        .boards()
        .get("b1")
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    assert!(error.to_string().contains("configure"), "{error}");
    assert_eq!(executor.calls(), 0);
}

#[test]
fn construction_refuses_an_http_client_or_a_cache_beside_an_executor_and_needs_no_token() {
    let executor = AppExecutor::answering(vec![]);
    let error = Client::builder(config())
        .executor(executor.clone())
        .http_client(ReqwestClient::default())
        .build()
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    let error = Client::builder(config())
        .executor(executor.clone())
        .cache(InMemoryCache::new())
        .build()
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    let client = Client::builder(config()).executor(executor).build().unwrap();
    assert!(client.default_executor().is_none());
}

#[test]
fn upload_progress_is_the_executors_declaration_and_the_default_stacks_true() {
    let quiet = Client::builder(config())
        .executor(AppExecutor::answering(vec![]))
        .build()
        .unwrap();
    assert!(!quiet.supports_upload_progress());
    let reporting = Client::builder(config())
        .executor(Arc::new(AppExecutor {
            progress: true,
            ..AppExecutor::default()
        }))
        .build()
        .unwrap();
    assert!(reporting.supports_upload_progress());
    let own = Client::builder(config()).access_token("t").build().unwrap();
    assert!(own.supports_upload_progress());
    assert!(own.default_executor().unwrap().supports_upload_progress());
}

/// Counts each kind of hook call and the attempts the requests reported.
#[derive(Default)]
struct HookLog {
    operations: AtomicUsize,
    ended: AtomicUsize,
    attempts: Mutex<Vec<u32>>,
    ends: AtomicUsize,
    retries: AtomicUsize,
}

impl Hooks for HookLog {
    fn on_operation_start(&self, _op: &OperationInfo) -> OperationState {
        self.operations.fetch_add(1, Ordering::SeqCst);
        OperationState::default()
    }

    fn on_operation_end(
        &self,
        _op: &OperationInfo,
        _state: OperationState,
        _result: Result<(), &Error>,
        _duration: std::time::Duration,
    ) {
        self.ended.fetch_add(1, Ordering::SeqCst);
    }

    fn on_request_start(&self, info: &RequestInfo) {
        self.attempts.lock().unwrap().push(info.attempt);
    }

    fn on_request_end(&self, _info: &RequestInfo, _result: &RequestResult<'_>) {
        self.ends.fetch_add(1, Ordering::SeqCst);
    }

    fn on_retry(&self, _info: &RequestInfo, _next_attempt: u32, _cause: &Error) {
        self.retries.fetch_add(1, Ordering::SeqCst);
    }
}

#[tokio::test]
async fn hooks_fire_once_around_each_execute_with_attempt_one_and_never_retry() {
    let log = Arc::new(HookLog::default());
    let executor = AppExecutor::answering(vec![answer(503, ""), answer(200, BOARD)]);
    let account = Client::builder(config())
        .executor(executor.clone())
        .hooks(log.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("b1").await.unwrap_err();
    account.boards().get("b1").await.unwrap();
    assert_eq!(*log.attempts.lock().unwrap(), vec![1, 1]);
    assert_eq!(log.ends.load(Ordering::SeqCst), 2);
    assert_eq!(log.operations.load(Ordering::SeqCst), 2);
    assert_eq!(log.ended.load(Ordering::SeqCst), 2);
    assert_eq!(log.retries.load(Ordering::SeqCst), 0);
    assert_eq!(executor.calls(), 2);
}

#[tokio::test]
async fn each_page_of_a_walk_is_one_execute_carrying_the_options() {
    let mut first = HeaderMap::new();
    first.insert(
        "link",
        HeaderValue::from_static("<https://fizzy.example/999/boards?page=2>; rel=\"next\""),
    );
    let executor = AppExecutor::answering(vec![
        Outcome::Answer(ExecutorResponse::new(
            StatusCode::OK,
            first,
            format!("[{BOARD}]"),
        )),
        answer(200, "[]"),
    ]);
    let account =
        account_on(executor.clone()).with_request_options(RequestOptions::new().header("X-Walk", "1"));
    let first = account.boards().list().await.unwrap();
    let boards: Vec<_> = account.client().items(first).collect().await;
    assert_eq!(boards.len(), 1);
    assert_eq!(executor.calls(), 2);
    let seen = executor.seen.lock().unwrap();
    assert_eq!(seen[1].url.as_str(), "https://fizzy.example/999/boards?page=2");
    assert!(seen.iter().all(|request| request.headers["x-walk"] == "1"));
}

#[tokio::test]
async fn the_typed_outcomes_map_to_cache_miss_and_network() {
    let executor = AppExecutor::answering(vec![
        Outcome::Fail(ExecutorError::CacheMiss),
        Outcome::Fail(ExecutorError::Timeout),
    ]);
    let account = account_on(executor.clone());

    let miss = account.boards().get("b1").await.unwrap_err();
    assert_eq!(miss.code(), ErrorCode::CacheMiss);
    assert_eq!(miss.code().exit_code(), EXIT_CACHE_MISS);
    assert_eq!(EXIT_CACHE_MISS, 11);
    assert!(!miss.is_retryable());
    assert_eq!(miss.http_status(), None);

    let timeout = account.boards().get("b1").await.unwrap_err();
    assert_eq!(timeout.code(), ErrorCode::Network);
    assert!(timeout.is_retryable());
    assert!(timeout.is_timeout());
    assert_eq!(executor.calls(), 2);
}

#[tokio::test]
async fn a_504_answering_only_if_cached_is_cache_miss_and_otherwise_api_error() {
    let executor = AppExecutor::answering(vec![answer(504, ""), answer(504, "")]);
    let account = account_on(executor.clone());
    let miss = account
        .with_request_options(RequestOptions::new().header("Cache-Control", "only-if-cached"))
        .boards()
        .get("b1")
        .await
        .unwrap_err();
    assert_eq!(miss.code(), ErrorCode::CacheMiss);
    assert_eq!(miss.http_status(), Some(504));
    assert!(!miss.is_retryable());

    let plain = account.boards().get("b1").await.unwrap_err();
    assert_eq!(plain.code(), ErrorCode::ApiError);
    assert_eq!(plain.http_status(), Some(504));
    assert_eq!(executor.calls(), 2);
}

#[tokio::test]
async fn a_raw_304_from_an_executor_is_an_api_error() {
    let executor = AppExecutor::answering(vec![answer(304, "")]);
    let error = account_on(executor).boards().get("b1").await.unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.http_status(), Some(304));
}

/// An error type only this test can name.
#[derive(Debug)]
struct AppNetworkError(&'static str);

impl std::fmt::Display for AppNetworkError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "app transport failed with {}", self.0)
    }
}

impl std::error::Error for AppNetworkError {}

#[tokio::test]
async fn an_executors_own_error_reaches_the_caller_as_the_same_box_unrendered() {
    let own: Box<dyn std::error::Error + Send + Sync> = Box::new(AppNetworkError("token=hush"));
    let address = std::ptr::from_ref(&*own).cast::<()>().addr();
    let executor = AppExecutor::answering(vec![Outcome::Fail(ExecutorError::Other(own))]);
    let error = account_on(executor).boards().get("b1").await.unwrap_err();
    assert_eq!(error.code(), ErrorCode::Network);
    assert!(error.is_retryable());
    let carried = error.executor_error().unwrap();
    assert_eq!(std::ptr::from_ref(carried).cast::<()>().addr(), address);
    assert_eq!(
        carried.downcast_ref::<AppNetworkError>().unwrap().0,
        "token=hush"
    );
    assert!(!error.to_string().contains("hush"), "{error}");
    assert!(!format!("{error:?}").contains("hush"), "{error:?}");
}

#[test]
fn a_cause_chained_by_anyone_else_is_not_an_executor_error() {
    let error = Error::network(AppNetworkError("x"));
    assert!(error.executor_error().is_none());
    assert!(Error::usage("u").with_source(AppNetworkError("y")).executor_error().is_none());
}

#[test]
fn an_sdk_error_converts_to_its_typed_outcome() {
    assert!(matches!(
        ExecutorError::from(Error::cache_miss()),
        ExecutorError::CacheMiss
    ));
    assert!(matches!(
        ExecutorError::from(Error::network_timeout("slow")),
        ExecutorError::Timeout
    ));
    match ExecutorError::from(Error::usage("refused")) {
        ExecutorError::Other(cause) => {
            assert_eq!(cause.downcast_ref::<Error>().unwrap().code(), ErrorCode::Usage);
        }
        other => panic!("{other:?}"),
    }
}

#[tokio::test]
async fn the_default_executor_refuses_an_off_origin_url_before_sending() {
    let server = MockServer::start().await;
    let client = Client::builder(Config::default().with_base_url(server.uri()))
        .access_token("token")
        .build()
        .unwrap();
    let executor = client.default_executor().unwrap();
    let request = ExecutorRequest::new(
        OperationInfo {
            service: "Boards".into(),
            operation: "GetBoard".into(),
            resource_type: "board".into(),
            is_mutation: false,
            resource_id: None,
        },
        Method::GET,
        "https://elsewhere.example/999/boards/b1".parse().unwrap(),
    );
    let error = executor.execute(request).await.unwrap_err();
    match error {
        ExecutorError::Other(cause) => {
            assert_eq!(cause.downcast_ref::<Error>().unwrap().code(), ErrorCode::Usage);
        }
        other => panic!("{other:?}"),
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn a_wrapped_default_executor_authenticates_retries_and_keeps_the_given_headers() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .and(header("authorization", "Bearer token"))
        .respond_with(ResponseTemplate::new(503))
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .and(header("authorization", "Bearer token"))
        .respond_with(ResponseTemplate::new(200).set_body_string(BOARD))
        .mount(&server)
        .await;
    let own = Client::builder(Config::default().with_base_url(server.uri()))
        .access_token("token")
        .max_jitter(std::time::Duration::ZERO)
        .base_delay(std::time::Duration::from_millis(1))
        .build()
        .unwrap();
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(own.default_executor().unwrap())
        .user_agent("app/1.0")
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(RequestOptions::new().header("X-Trace", "abc"));
    let board = account.boards().get("b1").await.unwrap();
    assert_eq!(board.name, "Board");
    let received = server.received_requests().await.unwrap();
    assert_eq!(received.len(), 2);
    for request in &received {
        assert_eq!(request.headers.get_all("user-agent").iter().count(), 1);
        assert_eq!(request.headers["user-agent"], "app/1.0");
        assert_eq!(request.headers.get_all("accept").iter().count(), 1);
        assert_eq!(request.headers.get_all("x-trace").iter().count(), 1);
    }
}

#[tokio::test]
async fn a_magic_link_redeem_hands_its_pending_cookie_to_the_executor() {
    let executor = AppExecutor::answering(vec![
        answer(201, r#"{"pending_authentication_token":"pend-1"}"#),
        answer(200, r#"{"session_token":"sess-1"}"#),
    ]);
    let flow = fizzy_sdk::MagicLinkFlow::from_builder(
        Client::builder(config()).executor(executor.clone()),
    )
    .unwrap();
    flow.create_session("someone@example.com").await.unwrap();
    let session = flow.redeem("123456").await.unwrap();
    assert_eq!(session.session_token.expose(), "sess-1");
    let sent = executor.last();
    assert_eq!(sent.operation.operation, "MagicLinkRedeem");
    assert_eq!(
        sent.headers["cookie"],
        "pending_authentication_token=pend-1"
    );
    assert!(!format!("{sent:?}").contains("pend-1"));
}

#[tokio::test]
async fn cancellation_is_the_dropped_future() {
    struct Never;

    #[async_trait]
    impl RequestExecutor for Never {
        async fn execute(&self, _: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
            std::future::pending().await
        }
    }

    let account = Client::builder(config())
        .executor(Never)
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    let outcome = tokio::time::timeout(
        std::time::Duration::from_millis(20),
        account.boards().get("b1"),
    )
    .await;
    assert!(outcome.is_err());
}
