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
use fizzy_sdk::observability::{Hooks, OperationInfo, OperationState, RequestInfo, RequestResult};
use fizzy_sdk::{
    AccountClient, Client, Config, Error, ErrorCode, ExecutorError, ExecutorRequest,
    ExecutorResponse, RequestExecutor, RequestOptions,
};
use futures_util::StreamExt;
use wiremock::matchers::{header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

const BOARD: &str =
    r#"{"id":"b1","name":"Board","all_access":true,"created_at":"2025-01-01T00:00:00Z"}"#;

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
            None => Ok(ExecutorResponse::new(
                StatusCode::OK,
                HeaderMap::new(),
                "[]",
            )),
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
    quick_builder("http://127.0.0.1:9").build().unwrap()
}

fn quick_builder(base_url: &str) -> fizzy_sdk::ClientBuilder {
    Client::builder(Config::default().with_base_url(base_url))
        .access_token("token")
        .base_delay(std::time::Duration::from_millis(5))
        .max_delay(std::time::Duration::from_millis(5))
        .max_retry_after(std::time::Duration::ZERO)
        .max_jitter(std::time::Duration::ZERO)
}

#[tokio::test]
async fn the_default_executor_passes_the_conformance_suite() {
    let client = quick_stack();
    let report = executor_conformance::run(client.default_executor().unwrap()).await;
    assert!(report.passed(), "{report}");
    let names: Vec<&str> = report.cases.iter().map(|case| case.name).collect();
    assert_eq!(
        names,
        [
            "sends-as-given",
            "statuses-pass-through",
            "non-idempotent-once",
            "write-redirect-not-followed",
            "cache-miss",
            "revalidation",
            "error-keeps-stored",
            "redirected-read-whole",
            "streaming-body",
            "cancellation",
            "read-your-writes",
            "errors-pass-through",
            "not-modified",
        ],
        "{report}"
    );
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
    assert!(
        !report.case("non-idempotent-once").unwrap().passed(),
        "{report}"
    );

    let report =
        executor_conformance::run(RawNotModified(client.default_executor().unwrap())).await;
    assert!(!report.case("revalidation").unwrap().passed(), "{report}");
}

/// Hedges the cancellation case's held GET: starts two sends of it together and, when the
/// call is dropped, abandons only the first, leaving the second running detached. The
/// abandoned send ends [`CANCEL_LAG`] after the drop, so both sends have reached the server
/// before either closes, whichever the scheduler started first: arrivals then outnumber
/// closes on every run, not only when the detached copy happens to arrive first. Only the
/// held boards paths are hedged, so every other case sees one send.
struct HedgesHeldGet {
    inner: Arc<fizzy_sdk::DefaultExecutor>,
    detached: Mutex<Vec<tokio::task::JoinHandle<()>>>,
}

/// How long the abandoned send outlives the dropped call: well inside the cancellation
/// case's wait for every held exchange to close.
const CANCEL_LAG: std::time::Duration = std::time::Duration::from_millis(500);

/// Held in the hedged call's future: dropping the call, which is how Rust cancels it, ends
/// the abandoned send [`CANCEL_LAG`] later. Disarmed once the send finishes on its own.
struct AbortAfterLag(Option<tokio::task::AbortHandle>);

impl Drop for AbortAfterLag {
    fn drop(&mut self) {
        if let Some(send) = self.0.take() {
            tokio::spawn(async move {
                tokio::time::sleep(CANCEL_LAG).await;
                send.abort();
            });
        }
    }
}

#[async_trait]
impl RequestExecutor for HedgesHeldGet {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        if !(request.method == Method::GET && request.url.path().starts_with("/999/boards/400")) {
            return self.inner.execute(request).await;
        }
        let (inner, hedge) = (self.inner.clone(), request.clone());
        self.detached.lock().unwrap().push(tokio::spawn(async move {
            let _ = inner.execute(hedge).await;
        }));
        let inner = self.inner.clone();
        let send = tokio::spawn(async move { inner.execute(request).await });
        let mut guard = AbortAfterLag(Some(send.abort_handle()));
        let outcome = send.await.unwrap();
        guard.0 = None;
        outcome
    }
}

/// Every held exchange must close, not just one: an executor that abandons one send of two
/// and leaves the other open at the server fails cancellation, and only cancellation.
#[tokio::test]
async fn cancellation_fails_an_executor_that_leaves_a_hedged_send_open() {
    let client = quick_stack();
    let executor = Arc::new(HedgesHeldGet {
        inner: Arc::new(client.default_executor().unwrap()),
        detached: Mutex::new(Vec::new()),
    });
    let report = executor_conformance::run(executor.clone()).await;
    let failing: Vec<&str> = report
        .cases
        .iter()
        .filter(|case| !case.passed())
        .map(|case| case.name)
        .collect();
    assert_eq!(failing, ["cancellation"], "{report}");
    let failures = &report.case("cancellation").unwrap().failures;
    assert!(
        failures
            .iter()
            .any(|failure| failure == "executor: dropping the call left the request open"),
        "{report}"
    );
    // The held reply outlives the run: reap the detached sends rather than leave them to
    // the runtime.
    let detached: Vec<_> = executor.detached.lock().unwrap().drain(..).collect();
    for send in detached {
        send.abort();
        let _ = send.await;
    }
}

/// A successful POST sent twice is still sent twice: sends-as-given counts the sends, not
/// only what the first one carried, so an executor that duplicates a send only after a
/// success, which non-idempotent-once's 503 never shows, still fails a case.
#[tokio::test]
async fn sends_as_given_fails_an_executor_that_sends_a_successful_post_twice() {
    let client = quick_stack();
    let report = executor_conformance::run(RetriesPost(client.default_executor().unwrap())).await;
    let case = report.case("sends-as-given").unwrap();
    assert!(
        case.failures
            .iter()
            .any(|failure| failure.contains("reached the server 2 times")),
        "{report}"
    );
}

/// Sends a streamed body twice, reopening it, and answers with the first send's response:
/// the mistake streaming-body's send count is there to catch.
struct StreamsTwice<E>(E);

#[async_trait]
impl<E: RequestExecutor> RequestExecutor for StreamsTwice<E> {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let streamed = request
            .body
            .as_ref()
            .is_some_and(|body| body.as_bytes().is_none() && body.path().is_none());
        let first = self.0.execute(request.clone()).await;
        if streamed {
            let _ = self.0.execute(request).await;
        }
        first
    }
}

#[tokio::test]
async fn streaming_body_fails_an_executor_that_uploads_the_stream_twice() {
    let client = quick_stack();
    let report = executor_conformance::run(StreamsTwice(client.default_executor().unwrap())).await;
    let case = report.case("streaming-body").unwrap();
    assert!(
        case.failures
            .iter()
            .any(|failure| failure.contains("the upload reached the server 2 times, not once")),
        "{report}"
    );
    // Broken in that one way only.
    assert!(
        report
            .cases
            .iter()
            .all(|other| other.name == "streaming-body" || other.passed()),
        "{report}"
    );
}

/// Drops `Retry-After` from every 429 it hands back: the mistake statuses-pass-through's
/// header checks are there to catch.
struct DropsRetryAfter<E>(E);

#[async_trait]
impl<E: RequestExecutor> RequestExecutor for DropsRetryAfter<E> {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let mut answer = self.0.execute(request).await?;
        if answer.status == StatusCode::TOO_MANY_REQUESTS {
            answer.headers.remove("retry-after");
        }
        Ok(answer)
    }
}

#[tokio::test]
async fn statuses_pass_through_fails_an_executor_that_drops_retry_after() {
    let client = quick_stack();
    let report =
        executor_conformance::run(DropsRetryAfter(client.default_executor().unwrap())).await;
    let case = report.case("statuses-pass-through").unwrap();
    for expected in [
        "429: the answer carried Retry-After None",
        "429: the client's error hints Some(\"Try again later\"), not Some(\"Try again in 1 seconds\"): Retry-After was lost",
    ] {
        assert!(
            case.failures
                .iter()
                .any(|failure| failure.contains(expected)),
            "{expected}\n{report}"
        );
    }
    assert!(
        report
            .cases
            .iter()
            .all(|other| other.name == "statuses-pass-through" || other.passed()),
        "{report}"
    );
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
    let client = Client::builder(config())
        .executor(executor)
        .build()
        .unwrap();
    assert!(client.default_executor().is_none());
}

#[test]
fn construction_refuses_config_cache_enabled_beside_an_executor() {
    let executor = AppExecutor::answering(vec![]);
    let error = Client::builder(config().with_cache_enabled(true))
        .executor(executor.clone())
        .build()
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    assert!(error.message().contains("cache_enabled"), "{error}");
    let client = Client::builder(config().with_cache_enabled(false))
        .executor(executor)
        .build();
    assert!(client.is_ok());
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

/// An executor that says it was entered, then never answers.
struct Stalls {
    entered: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
}

#[async_trait]
impl RequestExecutor for Stalls {
    async fn execute(&self, _request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        if let Some(entered) = self.entered.lock().unwrap().take() {
            let _ = entered.send(());
        }
        std::future::pending().await
    }
}

/// Records each request end's error.
#[derive(Default)]
struct EndLog {
    starts: AtomicUsize,
    ends: Mutex<Vec<Option<(ErrorCode, bool)>>>,
}

impl Hooks for EndLog {
    fn on_request_start(&self, _info: &RequestInfo) {
        self.starts.fetch_add(1, Ordering::SeqCst);
    }

    fn on_request_end(&self, _info: &RequestInfo, result: &RequestResult<'_>) {
        self.ends.lock().unwrap().push(
            result
                .error
                .map(|error| (error.code(), error.is_cancelled())),
        );
    }
}

#[tokio::test]
async fn a_call_dropped_mid_execute_still_ends_its_request() {
    let (entered, entered_rx) = tokio::sync::oneshot::channel();
    let log = Arc::new(EndLog::default());
    let account = Client::builder(config())
        .executor(Arc::new(Stalls {
            entered: Mutex::new(Some(entered)),
        }))
        .hooks(log.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();

    let boards = account.boards();
    let call = boards.get("b1");
    tokio::select! {
        _ = call => panic!("the stalled executor answered"),
        // Dropped only once execute is running, so the start has fired and the end is owed.
        _ = entered_rx => {}
    }

    assert_eq!(log.starts.load(Ordering::SeqCst), 1);
    assert_eq!(
        *log.ends.lock().unwrap(),
        vec![Some((ErrorCode::Network, true))],
        "one end, reporting the cancellation"
    );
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
    let account = account_on(executor.clone())
        .with_request_options(RequestOptions::new().header("X-Walk", "1"));
    let first = account.boards().list().await.unwrap();
    let boards: Vec<_> = account.client().items(first).collect().await;
    assert_eq!(boards.len(), 1);
    assert_eq!(executor.calls(), 2);
    let seen = executor.seen.lock().unwrap();
    assert_eq!(
        seen[1].url.as_str(),
        "https://fizzy.example/999/boards?page=2"
    );
    assert!(seen.iter().all(|request| request.headers["x-walk"] == "1"));
}

fn linking(next: &'static str) -> Outcome {
    let mut headers = HeaderMap::new();
    headers.insert("link", HeaderValue::from_static(next));
    Outcome::Answer(ExecutorResponse::new(
        StatusCode::OK,
        headers,
        format!("[{BOARD}]"),
    ))
}

#[tokio::test]
async fn continuation_pages_name_their_operation_to_the_executor() {
    let executor = AppExecutor::answering(vec![
        linking("<https://fizzy.example/999/boards.json?page=2>; rel=\"next\""),
        answer(200, "[]"),
        linking("<https://fizzy.example/999/boards.json?page=2>; rel=\"next\""),
        linking("<https://fizzy.example/999/boards.json?page=3>; rel=\"next\""),
        answer(200, "[]"),
    ]);
    let account = account_on(executor.clone());

    // A page sibling given page 1's continuation.
    let first = account.boards().list_page(None).await.unwrap();
    let continuation = first.next().unwrap().to_string();
    account
        .boards()
        .list_page(Some(&continuation))
        .await
        .unwrap();

    // A walk over three pages.
    let first = account.boards().list().await.unwrap();
    let pages: Vec<_> = account.client().pages(first).collect().await;
    assert_eq!(pages.len(), 3);
    assert!(pages.iter().all(Result::is_ok));

    let seen = executor.seen.lock().unwrap();
    assert_eq!(seen.len(), 5);
    assert_eq!(
        seen[1].url.as_str(),
        "https://fizzy.example/999/boards.json?page=2"
    );
    assert_eq!(
        seen[4].url.as_str(),
        "https://fizzy.example/999/boards.json?page=3"
    );
    let expected = OperationInfo {
        service: "Boards".into(),
        operation: "ListBoards".into(),
        resource_type: "board".into(),
        is_mutation: false,
        resource_id: None,
    };
    for (index, request) in seen.iter().enumerate() {
        assert_eq!(
            request.operation, expected,
            "request {index}: {}",
            request.url
        );
    }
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
    // The app's error gains no retry classification from the SDK: the app reads its own.
    assert!(!error.is_retryable());
    assert!(!error.is_timeout());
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
    assert!(
        Error::usage("u")
            .with_source(AppNetworkError("y"))
            .executor_error()
            .is_none()
    );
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
            assert_eq!(
                cause.downcast_ref::<Error>().unwrap().code(),
                ErrorCode::Usage
            );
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
            assert_eq!(
                cause.downcast_ref::<Error>().unwrap().code(),
                ErrorCode::Usage
            );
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
    assert!(
        executor
            .seen
            .lock()
            .unwrap()
            .iter()
            .all(|sent| sent.skip_auth),
        "both steps go out without the client's auth strategy"
    );
    let sent = executor.last();
    assert_eq!(sent.operation.operation, "MagicLinkRedeem");
    assert_eq!(
        sent.headers["cookie"],
        "pending_authentication_token=pend-1"
    );
    assert!(!format!("{sent:?}").contains("pend-1"));
}

#[tokio::test]
async fn a_magic_link_resumed_from_a_persisted_token_redeems_through_the_executor() {
    let executor = AppExecutor::answering(vec![answer(200, r#"{"session_token":"sess-2"}"#)]);
    let flow = fizzy_sdk::MagicLinkFlow::resume_from_builder(
        Client::builder(config()).executor(executor.clone()),
        "pend-persisted",
    )
    .unwrap();
    let session = flow.redeem("123456").await.unwrap();
    assert_eq!(session.session_token.expose(), "sess-2");
    assert_eq!(executor.calls(), 1);
    let sent = executor.last();
    assert_eq!(sent.operation.operation, "MagicLinkRedeem");
    assert!(sent.skip_auth);
    let cookies: Vec<_> = sent.headers.get_all("cookie").iter().collect();
    assert_eq!(cookies, ["pending_authentication_token=pend-persisted"]);
    assert_eq!(flow.pending_token(), None);
}

#[tokio::test]
async fn the_default_executor_with_its_cache_passes_and_answers_a_304_with_the_stored_200() {
    let cached = quick_builder("http://127.0.0.1:9")
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    let report = executor_conformance::run(cached.default_executor().unwrap()).await;
    assert!(report.passed(), "{report}");

    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .and(header("if-none-match", "\"v1\""))
        .respond_with(ResponseTemplate::new(304).insert_header("etag", "\"v1\""))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("etag", "\"v1\"")
                .set_body_string(BOARD),
        )
        .mount(&server)
        .await;
    let stack = quick_builder(&server.uri())
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    let executor = stack.default_executor().unwrap();
    let url: url::Url = format!("{}/999/boards/b1", server.uri()).parse().unwrap();
    for _ in 0..2 {
        let answer = executor
            .execute(ExecutorRequest::new(
                info("GetBoard"),
                Method::GET,
                url.clone(),
            ))
            .await
            .unwrap();
        assert_eq!(answer.status, StatusCode::OK);
        assert_eq!(answer.body.as_ref(), BOARD.as_bytes());
    }
    let received = server.received_requests().await.unwrap();
    assert_eq!(received.len(), 2);
    assert!(received[0].headers.get("if-none-match").is_none());
    assert_eq!(received[1].headers["if-none-match"], "\"v1\"");
}

fn info(operation: &'static str) -> OperationInfo {
    OperationInfo {
        service: "Boards".into(),
        operation: operation.into(),
        resource_type: "board".into(),
        is_mutation: false,
        resource_id: None,
    }
}

#[tokio::test]
async fn a_504_to_only_if_cached_is_sent_once_even_under_a_policy_that_retries_504() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(504))
        .mount(&server)
        .await;
    let executor = quick_builder(&server.uri())
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let url: url::Url = format!("{}/999/boards/b1", server.uri()).parse().unwrap();
    let send = |cache_only: bool| {
        let mut request = ExecutorRequest::new(info("GetBoard"), Method::GET, url.clone());
        let mut policy = request.retry_policy();
        policy.attempts = 3;
        policy.retry_on = std::borrow::Cow::Owned(vec![504]);
        request = request.with_retry_policy(policy);
        if cache_only {
            request
                .headers
                .insert("cache-control", HeaderValue::from_static("only-if-cached"));
        }
        executor.execute(request)
    };
    let answer = send(true).await.unwrap();
    assert_eq!(answer.status, StatusCode::GATEWAY_TIMEOUT);
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
    let answer = send(false).await.unwrap();
    assert_eq!(answer.status, StatusCode::GATEWAY_TIMEOUT);
    assert_eq!(server.received_requests().await.unwrap().len(), 4);
}

/// Progress reports, and the bytes the server received on a path.
async fn upload_through(
    executor: &fizzy_sdk::DefaultExecutor,
    server: &MockServer,
    target: &str,
    body: fizzy_sdk::RequestBody,
) -> Vec<u64> {
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    let body = body.on_progress(move |sent, _| log.lock().unwrap().push(sent));
    let url: url::Url = format!("{}{target}", server.uri()).parse().unwrap();
    let mut request = ExecutorRequest::new(info("Upload"), Method::POST, url);
    request.body = Some(body);
    let answer = executor.execute(request).await.unwrap();
    assert_eq!(answer.status, StatusCode::CREATED);
    seen.lock().unwrap().clone()
}

fn upload_server_answers() -> ResponseTemplate {
    ResponseTemplate::new(201).set_body_string("{}")
}

#[tokio::test]
async fn a_file_body_goes_out_whole_with_its_progress() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/upload"))
        .respond_with(upload_server_answers())
        .mount(&server)
        .await;
    let contents: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
    let file = std::env::temp_dir().join(format!("fizzy-executor-{}.bin", std::process::id()));
    std::fs::write(&file, &contents).unwrap();
    let executor = quick_builder(&server.uri())
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let body = fizzy_sdk::RequestBody::file("application/octet-stream", &file);
    assert_eq!(body.length(), Some(contents.len() as u64));
    let progress = upload_through(&executor, &server, "/999/upload", body).await;
    std::fs::remove_file(&file).unwrap();
    assert_eq!(progress.last().copied(), Some(contents.len() as u64));
    let received = server.received_requests().await.unwrap();
    assert_eq!(received[0].body, contents);
    assert_eq!(
        received[0].headers["content-type"],
        "application/octet-stream"
    );
}

/// An app transport that implements only `send`: a stream body reaches it collected.
struct SendOnly(ReqwestClient, Arc<AtomicUsize>);

#[async_trait]
impl fizzy_sdk::HttpClient for SendOnly {
    async fn send(
        &self,
        request: fizzy_sdk::http::Request<Bytes>,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, Error> {
        self.1.fetch_add(1, Ordering::SeqCst);
        self.0.send(request).await
    }
}

fn pieces() -> fizzy_sdk::RequestBody {
    fizzy_sdk::RequestBody::stream("application/octet-stream", || {
        futures_util::stream::iter(
            [&b"first "[..], b"second ", b"third"]
                .map(|piece| Ok::<_, std::io::Error>(Bytes::from_static(piece))),
        )
    })
    .with_length(18)
}

#[tokio::test]
async fn a_transport_without_send_stream_gets_the_stream_collected() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/upload"))
        .respond_with(upload_server_answers())
        .mount(&server)
        .await;
    let sends = Arc::new(AtomicUsize::new(0));
    let executor = quick_builder(&server.uri())
        .http_client(SendOnly(ReqwestClient::default(), sends.clone()))
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let progress = upload_through(&executor, &server, "/999/upload", pieces()).await;
    assert_eq!(progress.last().copied(), Some(18));
    assert_eq!(sends.load(Ordering::SeqCst), 1);
    let received = server.received_requests().await.unwrap();
    assert_eq!(received[0].body, b"first second third");
}

/// A 307 asks for the same method and body at its Location: following it would upload the
/// stream a second time somewhere the caller never chose. The default executor hands the 307
/// back, opens the stream once, and sends nothing to the Location.
#[tokio::test]
async fn a_307_answering_a_stream_upload_comes_back_unfollowed_and_the_stream_opens_once() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/moved"))
        .respond_with(
            ResponseTemplate::new(307)
                .insert_header("location", "/999/upload")
                .insert_header("x-request-id", "req-307"),
        )
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/999/upload"))
        .respond_with(upload_server_answers())
        .mount(&server)
        .await;
    let executor = quick_builder(&server.uri())
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let opened = Arc::new(AtomicUsize::new(0));
    let opens = opened.clone();
    let body = fizzy_sdk::RequestBody::stream("application/octet-stream", move || {
        opens.fetch_add(1, Ordering::SeqCst);
        futures_util::stream::iter(
            [&b"first "[..], b"second ", b"third"]
                .map(|piece| Ok::<_, std::io::Error>(Bytes::from_static(piece))),
        )
    })
    .with_length(18);
    let url: url::Url = format!("{}/999/moved", server.uri()).parse().unwrap();
    let mut request = ExecutorRequest::new(info("Upload"), Method::POST, url);
    request.body = Some(body);
    let answer = executor.execute(request).await.unwrap();
    assert_eq!(answer.status, StatusCode::TEMPORARY_REDIRECT);
    assert_eq!(answer.headers["x-request-id"], "req-307");
    assert_eq!(opened.load(Ordering::SeqCst), 1);
    let received = server.received_requests().await.unwrap();
    assert_eq!(received.len(), 1);
    assert_eq!(received[0].url.path(), "/999/moved");
    assert_eq!(received[0].body, b"first second third");
}

/// Through a client on a wrapped default executor, a write's same-origin redirect surfaces
/// as `api_error` with its status and request id: a 303 that would have become a GET, and a
/// 308 that would have resent the body. One execute, one request, nothing at the Location.
#[tokio::test]
async fn a_writes_redirect_through_a_wrapped_default_executor_is_api_error_with_one_request() {
    for status in [303_u16, 308] {
        let server = MockServer::start().await;
        Mock::given(method("POST"))
            .and(path("/999/boards.json"))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/999/boards/b1")
                    .insert_header("x-request-id", format!("req-{status}").as_str()),
            )
            .mount(&server)
            .await;
        Mock::given(path("/999/boards/b1"))
            .respond_with(ResponseTemplate::new(200).set_body_string(BOARD))
            .mount(&server)
            .await;
        let own = quick_builder(&server.uri()).build().unwrap();
        let account = Client::builder(Config::default().with_base_url(server.uri()))
            .executor(own.default_executor().unwrap())
            .build()
            .unwrap()
            .for_account("999")
            .unwrap();
        let error = account
            .boards()
            .create(&CreateBoardRequestContent {
                name: "New".into(),
                ..Default::default()
            })
            .await
            .unwrap_err();
        assert_eq!(error.code(), ErrorCode::ApiError, "{status}");
        assert_eq!(error.http_status(), Some(status));
        assert_eq!(error.request_id(), Some(format!("req-{status}").as_str()));
        let received = server.received_requests().await.unwrap();
        assert_eq!(received.len(), 1, "{status}");
        assert_eq!(received[0].method.as_str(), "POST");
    }
}

/// A default executor built on one loopback origin and handed a URL on another (a loopback
/// test server, which it lets through) follows a read's redirect within that URL's own
/// origin, and still refuses one that leaves it, for another loopback port included.
#[tokio::test]
async fn a_default_executor_follows_a_loopback_reads_redirect_only_within_its_own_origin() {
    let server = MockServer::start().await;
    let elsewhere = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/999/boards/b2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b2"))
        .respond_with(ResponseTemplate::new(200).set_body_string(BOARD))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/away"))
        .respond_with(
            ResponseTemplate::new(302)
                .insert_header("location", format!("{}/999/boards/b2", elsewhere.uri())),
        )
        .mount(&server)
        .await;
    let executor = quick_stack().default_executor().unwrap();
    let read = |at: &str| {
        let url: url::Url = format!("{}{at}", server.uri()).parse().unwrap();
        ExecutorRequest::new(info("GetBoard"), Method::GET, url)
    };
    let answer = executor.execute(read("/999/boards/b1")).await.unwrap();
    assert_eq!(answer.status, StatusCode::OK);
    assert_eq!(answer.body.as_ref(), BOARD.as_bytes());
    match executor
        .execute(read("/999/boards/away"))
        .await
        .unwrap_err()
    {
        ExecutorError::Other(cause) => {
            assert_eq!(
                cause.downcast_ref::<Error>().unwrap().code(),
                ErrorCode::Usage
            );
        }
        other => panic!("{other:?}"),
    }
    assert!(elsewhere.received_requests().await.unwrap().is_empty());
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

/// A cached board at `/999/boards/b1` that now redirects to `b2`, which answers 304 only to
/// the caller's own validator.
async fn redirecting_to_a_callers_304() -> MockServer {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("etag", "\"v1\"")
                .set_body_string(BOARD),
        )
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/999/boards/b2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b2"))
        .and(header("if-none-match", "\"mine\""))
        .respond_with(ResponseTemplate::new(304))
        .mount(&server)
        .await;
    server
}

/// The validators each request after the priming read carried, and where they went.
async fn validators_after_priming(server: &MockServer) -> Vec<(String, Option<String>)> {
    let received = server.received_requests().await.unwrap();
    assert_eq!(
        received.len(),
        3,
        "a priming read, then a redirect and its hop"
    );
    assert!(received[0].headers.get("if-none-match").is_none());
    received[1..]
        .iter()
        .map(|request| {
            (
                request.url.path().to_string(),
                request
                    .headers
                    .get("if-none-match")
                    .map(|value| value.to_str().unwrap().to_string()),
            )
        })
        .collect()
}

fn mine_on_both_hops() -> Vec<(String, Option<String>)> {
    vec![
        ("/999/boards/b1".to_string(), Some("\"mine\"".to_string())),
        ("/999/boards/b2".to_string(), Some("\"mine\"".to_string())),
    ]
}

#[tokio::test]
async fn a_callers_validator_goes_along_a_redirect_through_a_wrapped_default_executor() {
    let server = redirecting_to_a_callers_304().await;
    let own = quick_builder(&server.uri())
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    // Primes the default executor's cache, which the caller's validator then steps aside.
    own.for_account("999")
        .unwrap()
        .boards()
        .get("b1")
        .await
        .unwrap();
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(own.default_executor().unwrap())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(RequestOptions::new().header("If-None-Match", "\"mine\""));
    let error = account.boards().get("b1").await.unwrap_err();
    // The 304 answers the caller's own validator, so it reaches the caller as it is.
    assert_eq!(error.http_status(), Some(304));
    assert_eq!(validators_after_priming(&server).await, mine_on_both_hops());
}

#[tokio::test]
async fn a_validator_handed_to_the_default_executor_goes_along_a_redirect() {
    let server = redirecting_to_a_callers_304().await;
    let executor = quick_builder(&server.uri())
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let url: url::Url = format!("{}/999/boards/b1", server.uri()).parse().unwrap();
    let primed = executor
        .execute(ExecutorRequest::new(
            info("GetBoard"),
            Method::GET,
            url.clone(),
        ))
        .await
        .unwrap();
    assert_eq!(primed.status, StatusCode::OK);
    // In the request's own headers, with no request options: still the caller's, so the
    // cache neither replaces it nor answers the 304 from its entry.
    let mut request = ExecutorRequest::new(info("GetBoard"), Method::GET, url);
    request
        .headers
        .insert("if-none-match", HeaderValue::from_static("\"mine\""));
    let answer = executor.execute(request).await.unwrap();
    assert_eq!(answer.status, StatusCode::NOT_MODIFIED);
    assert_eq!(validators_after_priming(&server).await, mine_on_both_hops());
}

#[tokio::test]
async fn configure_runs_on_each_redirect_hop_a_default_executor_follows() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/999/boards/b2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b2"))
        .and(header("x-hop", "configured"))
        .respond_with(ResponseTemplate::new(200).set_body_string(BOARD))
        .mount(&server)
        .await;
    let executor = quick_builder(&server.uri())
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let hops = Arc::new(Mutex::new(Vec::new()));
    let seen = Arc::clone(&hops);
    let url: url::Url = format!("{}/999/boards/b1", server.uri()).parse().unwrap();
    let mut request = ExecutorRequest::new(info("GetBoard"), Method::GET, url);
    request.request_options = RequestOptions::new().configure(move |request| {
        seen.lock().unwrap().push(request.uri().path().to_string());
        request
            .headers_mut()
            .insert("x-hop", HeaderValue::from_static("configured"));
    });
    let answer = executor.execute(request).await.unwrap();
    assert_eq!(answer.status, StatusCode::OK);
    assert_eq!(
        *hops.lock().unwrap(),
        vec!["/999/boards/b1", "/999/boards/b2"]
    );
}

/// An auth strategy that also sets a header a caller may set: the default executor's
/// credentials go on first, and the caller's same-named header replaces its value.
struct TenantAuth;

#[async_trait]
impl fizzy_sdk::AuthStrategy for TenantAuth {
    async fn authenticate(
        &self,
        request: &mut fizzy_sdk::http::Request<Bytes>,
    ) -> Result<(), Error> {
        let headers = request.headers_mut();
        headers.insert("authorization", HeaderValue::from_static("Bearer token"));
        headers.insert("x-tenant", HeaderValue::from_static("auth"));
        Ok(())
    }
}

#[tokio::test]
async fn a_callers_header_wins_over_the_auth_strategys_on_a_retry_and_a_redirect_hop() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(503))
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/999/boards/b2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b2"))
        .respond_with(ResponseTemplate::new(200).set_body_string(BOARD))
        .mount(&server)
        .await;
    let own = Client::builder(Config::default().with_base_url(server.uri()))
        .auth_strategy(TenantAuth)
        .max_jitter(std::time::Duration::ZERO)
        .base_delay(std::time::Duration::from_millis(1))
        .build()
        .unwrap();
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(own.default_executor().unwrap())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
        .with_request_options(RequestOptions::new().header("X-Tenant", "caller"));
    let board = account.boards().get("b1").await.unwrap();
    assert_eq!(board.name, "Board");
    let received = server.received_requests().await.unwrap();
    let sent: Vec<(String, Vec<String>, usize)> = received
        .iter()
        .map(|request| {
            let tenants = request
                .headers
                .get_all("x-tenant")
                .iter()
                .map(|value| value.to_str().unwrap().to_string())
                .collect();
            let authorizations = request.headers.get_all("authorization").iter().count();
            (request.url.path().to_string(), tenants, authorizations)
        })
        .collect();
    let caller = || vec!["caller".to_string()];
    assert_eq!(
        sent,
        vec![
            ("/999/boards/b1".to_string(), caller(), 1),
            ("/999/boards/b1".to_string(), caller(), 1),
            ("/999/boards/b2".to_string(), caller(), 1),
        ]
    );
}

/// An auth strategy that writes credentials and also the descriptive headers the executor
/// request already carries.
struct DescribingAuth;

#[async_trait]
impl fizzy_sdk::AuthStrategy for DescribingAuth {
    async fn authenticate(
        &self,
        request: &mut fizzy_sdk::http::Request<Bytes>,
    ) -> Result<(), Error> {
        let headers = request.headers_mut();
        headers.insert("authorization", HeaderValue::from_static("Bearer token"));
        headers.insert("cookie", HeaderValue::from_static("session_token=auth"));
        headers.insert("accept", HeaderValue::from_static("application/xml"));
        headers.insert("user-agent", HeaderValue::from_static("strategy/1.0"));
        headers.insert("content-type", HeaderValue::from_static("text/plain"));
        Ok(())
    }
}

#[tokio::test]
async fn the_executor_requests_descriptive_headers_win_over_the_auth_strategys_and_a_303_is_not_followed()
 {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/boards.json"))
        .respond_with(ResponseTemplate::new(303).insert_header("location", "/999/boards/b1"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(200).set_body_string(BOARD))
        .mount(&server)
        .await;
    let own = Client::builder(Config::default().with_base_url(server.uri()))
        .auth_strategy(DescribingAuth)
        .build()
        .unwrap();
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(own.default_executor().unwrap())
        .user_agent("app/1.0")
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    let request = CreateBoardRequestContent {
        name: "New".into(),
        ..Default::default()
    };
    // A write's redirect is the answer, never a GET of its Location.
    let error = account.boards().create(&request).await.unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.http_status(), Some(303));
    let received = server.received_requests().await.unwrap();
    let values = |request: &wiremock::Request, name: &str| -> Vec<String> {
        request
            .headers
            .get_all(name)
            .iter()
            .map(|value| value.to_str().unwrap().to_string())
            .collect()
    };
    let sent: Vec<(String, String, [Vec<String>; 5])> = received
        .iter()
        .map(|request| {
            (
                request.method.to_string(),
                request.url.path().to_string(),
                [
                    values(request, "accept"),
                    values(request, "user-agent"),
                    values(request, "content-type"),
                    values(request, "authorization"),
                    values(request, "cookie"),
                ],
            )
        })
        .collect();
    let one = |value: &str| vec![value.to_string()];
    assert_eq!(
        sent,
        vec![(
            "POST".to_string(),
            "/999/boards.json".to_string(),
            [
                one("application/json"),
                one("app/1.0"),
                one("application/json"),
                one("Bearer token"),
                one("session_token=auth"),
            ],
        ),]
    );
}

/// A read moved by a redirect and answered 504, under a policy that retries 504, with
/// `configure` deciding per hop whether the request asks for a cache-only answer.
async fn hop_then_504(options: RequestOptions) -> (Result<fizzy_sdk::Response, Error>, usize) {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", "/999/boards/b2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b2"))
        .respond_with(ResponseTemplate::new(504))
        .mount(&server)
        .await;
    let client = quick_builder(&server.uri())
        .build()
        .unwrap()
        .with_request_options(options);
    let mut operation = client.request(Method::GET, "/999/boards/b1");
    let mut policy = fizzy_sdk::operation::RetryPolicy::none();
    policy.attempts = 3;
    policy.base_delay = std::time::Duration::from_millis(1);
    policy.retry_on = std::borrow::Cow::Owned(vec![504]);
    operation.retry(policy);
    let outcome = client.execute(operation).await;
    (outcome, server.received_requests().await.unwrap().len())
}

fn on_the_moved_hop(request: &fizzy_sdk::http::Request<Bytes>) -> bool {
    request.uri().path() == "/999/boards/b2"
}

#[tokio::test]
async fn only_if_cached_added_on_the_final_hop_makes_its_504_a_cache_miss_sent_once() {
    let options = RequestOptions::new().configure(|request| {
        if on_the_moved_hop(request) {
            request
                .headers_mut()
                .insert("cache-control", HeaderValue::from_static("only-if-cached"));
        }
    });
    let (outcome, sent) = hop_then_504(options).await;
    let error = outcome.unwrap_err();
    assert_eq!(sent, 2, "one attempt: the redirect and its hop");
    assert_eq!(error.code(), ErrorCode::CacheMiss);
    assert_eq!(error.exit_code(), EXIT_CACHE_MISS);
    assert_eq!(error.exit_code(), 11);
    assert!(!error.is_retryable());
}

#[tokio::test]
async fn only_if_cached_taken_off_the_final_hop_leaves_its_504_retried_as_api_error() {
    let options = RequestOptions::new()
        .header("Cache-Control", "only-if-cached")
        .configure(|request| {
            if on_the_moved_hop(request) {
                request.headers_mut().remove("cache-control");
            }
        });
    let (outcome, sent) = hop_then_504(options).await;
    let error = outcome.unwrap_err();
    assert_eq!(sent, 6, "three attempts of the redirect and its hop");
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.http_status(), Some(504));
}

#[tokio::test]
async fn an_sdk_error_an_executor_returns_keeps_its_own_classification() {
    let busy = Error::api(503, "busy").retryable();
    let executor = AppExecutor::answering(vec![Outcome::Fail(ExecutorError::from(busy))]);
    let error = account_on(executor).boards().get("b1").await.unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.message(), "busy");
    assert!(error.is_retryable());
    assert!(error.executor_error().is_none());
}

/// An app's executor that hands every request to the default executor it wraps.
struct Delegating(fizzy_sdk::DefaultExecutor);

#[async_trait]
impl RequestExecutor for Delegating {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.0.execute(request).await
    }
}

/// A [`Delegating`] executor that records each request's `skip_auth`.
struct Recording(Delegating, Arc<Mutex<Vec<bool>>>);
#[async_trait]
impl RequestExecutor for Recording {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.1.lock().unwrap().push(request.skip_auth);
        self.0.execute(request).await
    }
}

/// A default executor over a client signed in with `credential`, wrapped as an app's.
fn delegating(server: &MockServer, credential: &str) -> Delegating {
    let builder = Client::builder(Config::default().with_base_url(server.uri()));
    let own = match credential {
        "cookie" => builder.session_token("sess-ambient"),
        _ => builder.access_token("tok-ambient"),
    }
    .build()
    .unwrap();
    Delegating(own.default_executor().unwrap())
}

async fn mount_magic_link(server: &MockServer) {
    Mock::given(method("POST"))
        .and(path("/session.json"))
        .respond_with(
            ResponseTemplate::new(201)
                .set_body_json(serde_json::json!({"pending_authentication_token": "pend-1"})),
        )
        .mount(server)
        .await;
    Mock::given(method("POST"))
        .and(path("/session/magic_link.json"))
        .respond_with(ResponseTemplate::new(200).set_body_json(
            serde_json::json!({"session_token": "sess-new", "requires_signup_completion": false}),
        ))
        .mount(server)
        .await;
}

/// The credentials a request went out with: its `Cookie` values and its `Authorization`.
fn credentials_on(request: &wiremock::Request) -> (Vec<String>, Option<String>) {
    let cookies = request
        .headers
        .get_all("cookie")
        .iter()
        .map(|value| value.to_str().unwrap().to_string())
        .collect();
    let authorization = request
        .headers
        .get("authorization")
        .map(|value| value.to_str().unwrap().to_string());
    (cookies, authorization)
}

/// A magic-link flow run through an app executor that delegates to a default executor
/// carrying the ambient credential sends only its own: nothing on create, exactly the
/// pending cookie on redeem, fresh or resumed. The ambient credential never goes out.
async fn a_magic_link_flow_carries_no_ambient_credential(credential: &str) {
    let server = MockServer::start().await;
    mount_magic_link(&server).await;

    let flow = fizzy_sdk::MagicLinkFlow::from_builder(
        Client::builder(Config::default().with_base_url(server.uri()))
            .executor(delegating(&server, credential)),
    )
    .unwrap();
    flow.create_session("jane@example.com").await.unwrap();
    flow.redeem("ABC123").await.unwrap();
    let resumed = fizzy_sdk::MagicLinkFlow::resume_from_builder(
        Client::builder(Config::default().with_base_url(server.uri()))
            .executor(delegating(&server, credential)),
        "pend-resumed",
    )
    .unwrap();
    resumed.redeem("ABC123").await.unwrap();

    let received = server.received_requests().await.unwrap();
    let sent: Vec<_> = received
        .iter()
        .map(|request| (request.url.path().to_string(), credentials_on(request)))
        .collect();
    let none: Vec<String> = Vec::new();
    assert_eq!(
        sent,
        [
            ("/session.json".to_string(), (none, None)),
            (
                "/session/magic_link.json".to_string(),
                (
                    vec!["pending_authentication_token=pend-1".to_string()],
                    None
                )
            ),
            (
                "/session/magic_link.json".to_string(),
                (
                    vec!["pending_authentication_token=pend-resumed".to_string()],
                    None
                )
            ),
        ],
        "{credential} strategy"
    );
    for request in &received {
        let raw = format!("{:?}", request.headers);
        assert!(!raw.contains("ambient"), "{credential}: {raw}");
    }
}

#[tokio::test]
async fn a_magic_link_flow_through_a_cookie_session_default_executor_sends_only_its_own_cookie() {
    a_magic_link_flow_carries_no_ambient_credential("cookie").await;
}

#[tokio::test]
async fn a_magic_link_flow_through_a_bearer_default_executor_sends_no_authorization() {
    a_magic_link_flow_carries_no_ambient_credential("bearer").await;
}

/// The skip is the flow's alone: an ordinary generated call through the same wrapped default
/// executor still carries the strategy's credential, and its request says so.
#[tokio::test]
async fn a_generated_call_through_the_same_executor_still_carries_the_strategys_credential() {
    for credential in ["cookie", "bearer"] {
        let server = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path("/my/identity.json"))
            .respond_with(
                ResponseTemplate::new(200).set_body_json(serde_json::json!({"accounts": []})),
            )
            .mount(&server)
            .await;
        let seen = Arc::new(Mutex::new(Vec::new()));
        let client = Client::builder(Config::default().with_base_url(server.uri()))
            .executor(Recording(delegating(&server, credential), seen.clone()))
            .build()
            .unwrap();
        client.identity().get_my_identity().await.unwrap();

        assert_eq!(*seen.lock().unwrap(), [false], "{credential}");
        let received = server.received_requests().await.unwrap();
        assert_eq!(received.len(), 1);
        let (cookies, authorization) = credentials_on(&received[0]);
        if credential == "cookie" {
            assert_eq!(cookies, ["session_token=sess-ambient"]);
            assert_eq!(authorization, None);
        } else {
            assert!(cookies.is_empty());
            assert_eq!(authorization.as_deref(), Some("Bearer tok-ambient"));
        }
    }
}

/// `skip_auth` holds on every attempt and every redirect hop the default executor makes,
/// and the request's own `Cookie` goes along as given.
#[tokio::test]
async fn the_default_executor_skips_auth_on_every_attempt_and_hop_when_asked() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(503))
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(307).insert_header("Location", "/999/boards/b2"))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b2"))
        .respond_with(ResponseTemplate::new(200).set_body_string(BOARD))
        .mount(&server)
        .await;
    let own = quick_builder(&server.uri())
        .session_token("sess-ambient")
        .build()
        .unwrap();
    let url = url::Url::parse(&format!("{}/999/boards/b1", server.uri())).unwrap();
    let mut request = ExecutorRequest::new(info("GetBoard"), Method::GET, url);
    request.skip_auth = true;
    request
        .headers
        .insert("cookie", HeaderValue::from_static("own=1"));
    let response = own
        .default_executor()
        .unwrap()
        .execute(request)
        .await
        .unwrap();
    assert_eq!(response.status, StatusCode::OK);

    let received = server.received_requests().await.unwrap();
    assert_eq!(received.len(), 3, "a retry and a hop");
    for request in &received {
        assert_eq!(
            credentials_on(request),
            (vec!["own=1".to_string()], None),
            "{}",
            request.url
        );
    }
}

// basecamp-sdk SPEC §13 "Revalidated responses": an executor's not_modified flag.

fn marked(status: u16, body: &'static str) -> Outcome {
    Outcome::Answer(
        ExecutorResponse::new(
            StatusCode::from_u16(status).unwrap(),
            HeaderMap::new(),
            Bytes::from_static(body.as_bytes()),
        )
        .with_not_modified(),
    )
}

#[test]
fn a_response_is_not_a_revalidation_until_the_executor_says_so() {
    let response = ExecutorResponse::new(StatusCode::OK, HeaderMap::new(), "{}");
    assert!(!response.not_modified);
    assert!(response.with_not_modified().not_modified);
}

/// Records each request end's `from_cache`.
#[derive(Default)]
struct FromCacheLog(Mutex<Vec<bool>>);

impl Hooks for FromCacheLog {
    fn on_request_end(&self, _info: &RequestInfo, result: &RequestResult<'_>) {
        self.0.lock().unwrap().push(result.from_cache);
    }
}

impl FromCacheLog {
    fn seen(&self) -> Vec<bool> {
        self.0.lock().unwrap().clone()
    }
}

#[tokio::test]
async fn a_get_answered_2xx_and_marked_not_modified_reports_from_cache_and_nothing_else_does() {
    let executor = AppExecutor::answering(vec![
        marked(200, BOARD),
        answer(200, BOARD),
        marked(201, BOARD),
        marked(404, ""),
        marked(304, ""),
    ]);
    let log = Arc::new(FromCacheLog::default());
    let account = Client::builder(config())
        .executor(executor)
        .hooks(log.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("b1").await.unwrap();
    account.boards().get("b1").await.unwrap();
    // Read only on a GET: a write's answer is never a revalidation.
    let request = CreateBoardRequestContent {
        name: "New".into(),
        ..Default::default()
    };
    account.boards().create(&request).await.unwrap();
    // Read only on a 2xx, and a 304 handed back is api_error whatever the flag says.
    let missing = account.boards().get("b1").await.unwrap_err();
    assert_eq!(missing.http_status(), Some(404));
    let raw = account.boards().get("b1").await.unwrap_err();
    assert_eq!(raw.code(), ErrorCode::ApiError);
    assert_eq!(raw.http_status(), Some(304));
    assert_eq!(log.seen(), [true, false, false, false, false]);
}

/// A board at `/999/boards/b1` with an ETag, answered 304 to its own validator.
async fn revalidating_board() -> MockServer {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .and(header("if-none-match", "\"v1\""))
        .respond_with(ResponseTemplate::new(304).insert_header("etag", "\"v1\""))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("etag", "\"v1\"")
                .set_body_string(BOARD),
        )
        .mount(&server)
        .await;
    server
}

fn cached_stack(server: &MockServer) -> Client {
    quick_builder(&server.uri())
        .cache(InMemoryCache::new())
        .build()
        .unwrap()
}

fn board_request(server: &MockServer, path: &str) -> ExecutorRequest {
    let url: url::Url = format!("{}{path}", server.uri()).parse().unwrap();
    ExecutorRequest::new(info("GetBoard"), Method::GET, url)
}

#[tokio::test]
async fn the_default_executor_marks_the_304_its_cache_answered_and_not_a_cache_only_read() {
    let server = revalidating_board().await;
    let executor = cached_stack(&server).default_executor().unwrap();
    let first = executor
        .execute(board_request(&server, "/999/boards/b1"))
        .await
        .unwrap();
    assert_eq!(first.status, StatusCode::OK);
    assert!(!first.not_modified, "a fresh 200 is no revalidation");
    let second = executor
        .execute(board_request(&server, "/999/boards/b1"))
        .await
        .unwrap();
    assert_eq!(second.status, StatusCode::OK);
    assert_eq!(second.body.as_ref(), BOARD.as_bytes());
    assert!(second.not_modified, "the origin answered its validator 304");
    // A cache-only read is answered from the same entry without asking the origin: not a
    // revalidation, whatever the store answered it with.
    let mut offline = board_request(&server, "/999/boards/b1");
    offline.request_options = RequestOptions::new().value(fizzy_sdk::CachePolicy::CacheOnly);
    let third = executor.execute(offline).await.unwrap();
    assert_eq!(third.status, StatusCode::OK);
    assert_eq!(third.body.as_ref(), BOARD.as_bytes());
    assert!(
        !third.not_modified,
        "a cache-only answer never reached the origin"
    );
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
    // Without a cache there is nothing to revalidate, so nothing is ever marked.
    let bare = quick_builder(&server.uri())
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    for _ in 0..2 {
        let answer = bare
            .execute(board_request(&server, "/999/boards/b1"))
            .await
            .unwrap();
        assert!(!answer.not_modified);
    }
}

#[tokio::test]
async fn a_wrapper_returning_the_default_executors_answer_reports_from_cache_to_the_hooks() {
    let server = revalidating_board().await;
    let log = Arc::new(FromCacheLog::default());
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(Delegating(
            cached_stack(&server).default_executor().unwrap(),
        ))
        .hooks(log.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    for _ in 0..2 {
        let board = account.boards().get("b1").await.unwrap();
        assert_eq!(board.name, "Board");
    }
    assert_eq!(log.seen(), [false, true]);
}

/// A board cached at `/999/boards/b1` whose next read is redirected, and answered 304
/// on the hop whatever it carries. With `back`, the redirect comes back to `b1` by way of `bx`,
/// so the 304 arrives at the URL the request asked for.
async fn redirected_to_a_304(back: bool) -> MockServer {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("etag", "\"v1\"")
                .set_body_string(BOARD),
        )
        .up_to_n_times(1)
        .mount(&server)
        .await;
    let away = if back {
        "/999/boards/bx"
    } else {
        "/999/boards/b2"
    };
    Mock::given(method("GET"))
        .and(path("/999/boards/b1"))
        .respond_with(ResponseTemplate::new(302).insert_header("location", away))
        .up_to_n_times(1)
        .mount(&server)
        .await;
    if back {
        Mock::given(method("GET"))
            .and(path("/999/boards/bx"))
            .respond_with(ResponseTemplate::new(302).insert_header("location", "/999/boards/b1"))
            .mount(&server)
            .await;
        Mock::given(method("GET"))
            .and(path("/999/boards/b1"))
            .respond_with(ResponseTemplate::new(304).insert_header("etag", "\"v1\""))
            .mount(&server)
            .await;
    } else {
        Mock::given(method("GET"))
            .and(path("/999/boards/b2"))
            .respond_with(ResponseTemplate::new(304).insert_header("etag", "\"v1\""))
            .mount(&server)
            .await;
    }
    server
}

#[tokio::test]
async fn a_304_that_came_through_a_redirect_is_not_marked_not_modified() {
    for back in [false, true] {
        let server = redirected_to_a_304(back).await;
        let executor = cached_stack(&server).default_executor().unwrap();
        let first = executor
            .execute(board_request(&server, "/999/boards/b1"))
            .await
            .unwrap();
        assert_eq!(first.status, StatusCode::OK, "back {back}");
        // The redirected answer is never answered from the entry (basecamp-sdk SPEC §17), so
        // its 304 goes back raw, and unmarked: the store took no part in it.
        let second = executor
            .execute(board_request(&server, "/999/boards/b1"))
            .await
            .unwrap();
        assert_eq!(second.status, StatusCode::NOT_MODIFIED, "back {back}");
        assert!(!second.not_modified, "back {back}");
        assert_eq!(second.url.is_some(), !back, "back {back}");
        assert_eq!(
            server.received_requests().await.unwrap().len(),
            if back { 4 } else { 3 }
        );
    }
}

#[tokio::test]
async fn a_redirected_304_through_a_wrapped_default_executor_is_api_error_and_not_from_cache() {
    let server = redirected_to_a_304(false).await;
    let log = Arc::new(FromCacheLog::default());
    let account = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(Delegating(
            cached_stack(&server).default_executor().unwrap(),
        ))
        .hooks(log.clone())
        .build()
        .unwrap()
        .for_account("999")
        .unwrap();
    account.boards().get("b1").await.unwrap();
    let error = account.boards().get("b1").await.unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.http_status(), Some(304));
    assert_eq!(log.seen(), [false, false]);
}

/// Sends If-None-Match for what it stored, as a caching stack would; with `resolve`, answers
/// the 304 with the stored 200, and with `mark` marks what it answers the 304 with as a
/// revalidation.
struct Revalidates {
    inner: fizzy_sdk::DefaultExecutor,
    resolve: bool,
    mark: bool,
    stored: Mutex<std::collections::HashMap<String, (String, ExecutorResponse)>>,
    flagged: AtomicUsize,
}

impl Revalidates {
    fn new(resolve: bool, mark: bool) -> Revalidates {
        Revalidates {
            inner: quick_stack().default_executor().unwrap(),
            resolve,
            mark,
            stored: Mutex::default(),
            flagged: AtomicUsize::new(0),
        }
    }

    fn flagged(&self) -> usize {
        self.flagged.load(Ordering::SeqCst)
    }
}

#[async_trait]
impl RequestExecutor for Revalidates {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        let key = request.url.to_string();
        let get = request.method == Method::GET;
        let stored = if get {
            self.stored.lock().unwrap().get(&key).cloned()
        } else {
            None
        };
        if let Some((etag, _)) = &stored {
            request
                .headers
                .insert("if-none-match", HeaderValue::from_str(etag).unwrap());
        }
        let answer = self.inner.execute(request).await?;
        if answer.status == StatusCode::NOT_MODIFIED {
            // A 304 to a request it sent no validator for is the origin's own answer.
            let revalidated = stored.is_some();
            let answer = match (self.resolve, stored) {
                (true, Some((_, response))) => response,
                _ => answer,
            };
            return Ok(if self.mark && revalidated {
                self.flagged.fetch_add(1, Ordering::SeqCst);
                answer.with_not_modified()
            } else {
                answer
            });
        }
        if get
            && answer.status.is_success()
            && let Some(etag) = answer.headers.get("etag")
        {
            let etag = etag.to_str().unwrap().to_string();
            self.stored
                .lock()
                .unwrap()
                .insert(key, (etag, answer.clone()));
        }
        Ok(answer)
    }
}

#[tokio::test]
async fn the_suite_passes_an_executor_that_resolves_its_304s_marked_or_not() {
    // The flag is never required: one that resolves its 304s and never marks them passes.
    let unmarked = Arc::new(Revalidates::new(true, false));
    let report = executor_conformance::run(unmarked.clone()).await;
    assert!(report.passed(), "{report}");
    assert_eq!(unmarked.flagged(), 0);
    let marked = Arc::new(Revalidates::new(true, true));
    let report = executor_conformance::run(marked.clone()).await;
    assert!(report.passed(), "{report}");
    // The second client read, the second probe and the network-only probe were each a 304 it
    // answered, flagged; so were redirected-read-whole's second and third reads, whose stored
    // tag went along the redirect and drew the target's 304 during that execute.
    assert_eq!(marked.flagged(), 5);
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_the_304_it_hands_back() {
    let report = executor_conformance::run(Revalidates::new(false, true)).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures
            .iter()
            .any(|failure| failure
                .contains("came back as 304 Not Modified rather than the stored 200")),
        "{report}"
    );
}

/// Marks every 2xx GET as a revalidation, whatever the origin answered.
struct MarksFresh200s(fizzy_sdk::DefaultExecutor);

#[async_trait]
impl RequestExecutor for MarksFresh200s {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let get = request.method == Method::GET;
        let answer = self.0.execute(request).await?;
        Ok(if get && answer.status.is_success() {
            answer.with_not_modified()
        } else {
            answer
        })
    }
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_a_fresh_200_not_modified() {
    let report =
        executor_conformance::run(MarksFresh200s(quick_stack().default_executor().unwrap())).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures
            .iter()
            .any(|failure| failure.contains("answered its last request 200, not 304")),
        "{report}"
    );
}

/// Answers a stored GET from its cache without asking the origin, and marks it.
struct MarksCacheHits {
    inner: fizzy_sdk::DefaultExecutor,
    stored: Mutex<std::collections::HashMap<String, ExecutorResponse>>,
}

#[async_trait]
impl RequestExecutor for MarksCacheHits {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let key = request.url.to_string();
        let stored = self.stored.lock().unwrap().get(&key).cloned();
        if let Some(response) = stored {
            return Ok(response.with_not_modified());
        }
        let answer = self.inner.execute(request).await?;
        if answer.status.is_success() {
            self.stored.lock().unwrap().insert(key, answer.clone());
        }
        Ok(answer)
    }
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_a_response_it_never_revalidated() {
    let executor = MarksCacheHits {
        inner: quick_stack().default_executor().unwrap(),
        stored: Mutex::default(),
    };
    let report = executor_conformance::run(executor).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures
            .iter()
            .any(|failure| failure.contains("no request reached the server")),
        "{report}"
    );
}

/// Honest on ordinary reads (it marks only the 304s it resolves), but answers an only-if-cached
/// read from what it stored and marks that too. With `forward`, it first sends the read on with
/// the stored `ETag`, and ignores what the server answered.
struct MarksCacheOnlyHits {
    inner: Revalidates,
    forward: bool,
}

#[async_trait]
impl RequestExecutor for MarksCacheOnlyHits {
    async fn execute(
        &self,
        mut request: ExecutorRequest,
    ) -> Result<ExecutorResponse, ExecutorError> {
        let cache_only = request
            .headers
            .get("cache-control")
            .is_some_and(|value| value.to_str().unwrap().contains("only-if-cached"));
        let stored = self
            .inner
            .stored
            .lock()
            .unwrap()
            .get(request.url.as_str())
            .cloned();
        match stored {
            Some((etag, response)) if cache_only => {
                if self.forward {
                    request
                        .headers
                        .insert("if-none-match", HeaderValue::from_str(&etag).unwrap());
                    let _ = self.inner.inner.execute(request).await;
                }
                Ok(response.with_not_modified())
            }
            _ => self.inner.execute(request).await,
        }
    }
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_a_warm_cache_only_hit() {
    let executor = MarksCacheOnlyHits {
        inner: Revalidates::new(true, true),
        forward: false,
    };
    let report = executor_conformance::run(executor).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures.iter().any(|failure| failure.contains(
            "the cache-only probe was marked not_modified, but no request reached the server"
        )),
        "{report}"
    );
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_a_cache_only_read_the_server_answered_504() {
    let executor = MarksCacheOnlyHits {
        inner: Revalidates::new(true, true),
        forward: true,
    };
    let report = executor_conformance::run(executor).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures.iter().any(|failure| failure.contains(
            "the cache-only probe was marked not_modified, but the server answered its last request 504, not 304"
        )),
        "{report}"
    );
}

/// Honest on ordinary and cache-only reads (it marks only the 304s it resolves), but under
/// `no-cache` either answers from what it stored without sending anything, or (with `fresh`)
/// sends the read on with no validator and marks the origin's fresh 200.
struct MarksNetworkOnlyReads {
    inner: Revalidates,
    fresh: bool,
}

#[async_trait]
impl RequestExecutor for MarksNetworkOnlyReads {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let network_only = request
            .headers
            .get("cache-control")
            .is_some_and(|value| value.to_str().unwrap().contains("no-cache"));
        let stored = self
            .inner
            .stored
            .lock()
            .unwrap()
            .get(request.url.as_str())
            .cloned();
        match stored {
            Some((_, response)) if network_only => Ok(if self.fresh {
                self.inner.inner.execute(request).await?
            } else {
                response
            }
            .with_not_modified()),
            _ => self.inner.execute(request).await,
        }
    }
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_a_network_only_local_hit() {
    let executor = MarksNetworkOnlyReads {
        inner: Revalidates::new(true, true),
        fresh: false,
    };
    let report = executor_conformance::run(executor).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures.iter().any(|failure| failure.contains(
            "the network-only probe was marked not_modified, but no request reached the server"
        )),
        "{report}"
    );
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_a_network_only_fresh_200() {
    let executor = MarksNetworkOnlyReads {
        inner: Revalidates::new(true, true),
        fresh: true,
    };
    let report = executor_conformance::run(executor).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures.iter().any(|failure| failure.contains(
            "the network-only probe was marked not_modified, but the server answered its last request 200, not 304"
        )),
        "{report}"
    );
}

/// Honest about what it stores and sends (it sends its stored validator under `no-cache`
/// too), but marks every network-only success, the origin's fresh 200 for a changed resource
/// included.
struct MarksEveryNetworkOnlySuccess {
    inner: Revalidates,
}

#[async_trait]
impl RequestExecutor for MarksEveryNetworkOnlySuccess {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let network_only = request
            .headers
            .get("cache-control")
            .is_some_and(|value| value.to_str().unwrap().contains("no-cache"));
        let answer = self.inner.execute(request).await?;
        Ok(if network_only && answer.status.is_success() {
            answer.with_not_modified()
        } else {
            answer
        })
    }
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_marks_a_changed_network_only_read() {
    let executor = MarksEveryNetworkOnlySuccess {
        inner: Revalidates::new(true, true),
    };
    let report = executor_conformance::run(executor).await;
    let case = report.case("not-modified").unwrap();
    assert!(!case.passed(), "{report}");
    assert!(
        case.failures.iter().any(|failure| failure.contains(
            "the changed network-only probe was marked not_modified, but the server answered its last request 200, not 304"
        )),
        "{report}"
    );
}

// write-redirect-not-followed, error-keeps-stored, redirected-read-whole

/// Follows every redirect the default executor returns, writes included, with the same
/// method, headers and body: what a stack that hands back every hop does to a PATCH.
struct FollowsRedirects(fizzy_sdk::DefaultExecutor);

#[async_trait]
impl RequestExecutor for FollowsRedirects {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let mut current = request;
        let mut answer = self.0.execute(current.clone()).await?;
        for _ in 0..5 {
            if !answer.status.is_redirection() {
                break;
            }
            let Some(next) = answer
                .headers
                .get(fizzy_sdk::http::header::LOCATION)
                .and_then(|value| value.to_str().ok())
                .and_then(|location| current.url.join(location).ok())
            else {
                break;
            };
            current.url = next;
            answer = self.0.execute(current.clone()).await?;
        }
        Ok(answer)
    }
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_follows_a_writes_redirect() {
    let report =
        executor_conformance::run(FollowsRedirects(quick_stack().default_executor().unwrap()))
            .await;
    let failures = &report.case("write-redirect-not-followed").unwrap().failures;
    for prefix in ["PATCH answered 302", "POST answered 307", "client:"] {
        assert!(
            failures
                .iter()
                .any(|failure| failure.starts_with(prefix) && failure.contains("was followed")),
            "{prefix}: {report}"
        );
    }
}

/// A caller's retry policy can list a redirect status, but a write's 3xx is its answer and
/// final: an idempotent PATCH answered 302 and a PUT answered 307, under a policy that
/// resends both statuses three times, each reach the server once and come back unfollowed.
#[tokio::test]
async fn a_writes_redirect_is_never_retried_even_when_the_policy_lists_its_status() {
    let server = MockServer::start().await;
    for (verb, at, status) in [
        ("PATCH", "/999/boards/r1", 302_u16),
        ("PUT", "/999/boards/r2", 307),
    ] {
        Mock::given(method(verb))
            .and(path(at))
            .respond_with(
                ResponseTemplate::new(status)
                    .insert_header("location", "/999/boards/landed")
                    .insert_header("x-request-id", format!("req-{status}").as_str()),
            )
            .mount(&server)
            .await;
    }
    let executor = quick_builder(&server.uri())
        .max_attempts(3)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    for (verb, at, status) in [
        (Method::PATCH, "/999/boards/r1", 302_u16),
        (Method::PUT, "/999/boards/r2", 307),
    ] {
        let url: url::Url = format!("{}{at}", server.uri()).parse().unwrap();
        let mut request = ExecutorRequest::new(info("UpdateBoard"), verb.clone(), url);
        request.idempotent = true;
        let mut policy = request.retry_policy().clone();
        policy.attempts = 3;
        policy.retry_on = std::borrow::Cow::Owned(vec![302, 307]);
        let request = request.with_retry_policy(policy);

        let answer = executor.execute(request).await.unwrap();

        assert_eq!(answer.status.as_u16(), status, "{verb}");
        assert_eq!(
            answer.headers["x-request-id"],
            format!("req-{status}").as_str(),
            "{verb}"
        );
    }
    let received = server.received_requests().await.unwrap();
    let sent: Vec<(String, String)> = received
        .iter()
        .map(|request| (request.method.to_string(), request.url.path().to_string()))
        .collect();
    assert_eq!(
        sent,
        [
            ("PATCH".to_string(), "/999/boards/r1".to_string()),
            ("PUT".to_string(), "/999/boards/r2".to_string()),
        ]
    );
}

/// Returns a write's 3xx as the SDK's own `api_error` carrying it, as a wrapped default
/// stack's verdict would.
struct RejectsWriteRedirects(fizzy_sdk::DefaultExecutor);

#[async_trait]
impl RequestExecutor for RejectsWriteRedirects {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let method = request.method.clone();
        let answer = self.0.execute(request).await?;
        if method != Method::GET && answer.status.is_redirection() {
            return Err(Error::from_response(
                answer.status,
                &method,
                &answer.headers,
                &answer.body,
            )
            .into());
        }
        Ok(answer)
    }
}

#[tokio::test]
async fn an_executor_that_rejects_a_writes_redirect_with_the_sdks_api_error_passes() {
    let report = executor_conformance::run(RejectsWriteRedirects(
        quick_stack().default_executor().unwrap(),
    ))
    .await;
    assert!(
        report.case("write-redirect-not-followed").unwrap().passed(),
        "{report}"
    );
}

/// Drops `X-Request-Id` from every answer, so a write's 3xx comes back unfollowed but
/// without the id the server sent; with `reject`, it then returns that 3xx as the SDK's
/// own `api_error`, built from the stripped headers.
struct StripsRequestId {
    inner: fizzy_sdk::DefaultExecutor,
    reject: bool,
}

#[async_trait]
impl RequestExecutor for StripsRequestId {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let method = request.method.clone();
        let mut answer = self.inner.execute(request).await?;
        answer.headers.remove("x-request-id");
        if self.reject && method != Method::GET && answer.status.is_redirection() {
            return Err(Error::from_response(
                answer.status,
                &method,
                &answer.headers,
                &answer.body,
            )
            .into());
        }
        Ok(answer)
    }
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_drops_a_write_redirects_request_id() {
    for (reject, carried) in [
        (false, "the answer carried X-Request-Id None"),
        (true, "the api_error carried request id None"),
    ] {
        let report = executor_conformance::run(StripsRequestId {
            inner: quick_stack().default_executor().unwrap(),
            reject,
        })
        .await;
        let failures = &report.case("write-redirect-not-followed").unwrap().failures;
        for prefix in ["PATCH answered 302", "POST answered 307"] {
            assert!(
                failures
                    .iter()
                    .any(|failure| failure.starts_with(prefix) && failure.contains(carried)),
                "{prefix} ({carried}): {report}"
            );
        }
        assert!(
            failures.iter().any(|failure| failure
                == "client: the update's api_error carried request id None, not \"req-302\""),
            "client: {report}"
        );
        assert!(
            !failures
                .iter()
                .any(|failure| failure.contains("was followed")),
            "{report}"
        );
    }
}

/// A read's service, operation, resource type, resource id and idempotence.
type ReadMetadata = (String, String, String, Option<String>, bool);

/// Records the operation metadata of every request it sends to redirected-read-whole's read.
struct RecordsRedirectedReads {
    inner: fizzy_sdk::DefaultExecutor,
    seen: std::sync::Mutex<Vec<ReadMetadata>>,
}

#[async_trait]
impl RequestExecutor for RecordsRedirectedReads {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        if request.url.path() == "/999/boards/7000" {
            let operation = &request.operation;
            self.seen.lock().unwrap().push((
                operation.service.to_string(),
                operation.operation.to_string(),
                operation.resource_type.to_string(),
                operation.resource_id.clone(),
                request.idempotent,
            ));
        }
        self.inner.execute(request).await
    }
}

/// redirected-read-whole sends the request a generated `boards().get` builds, so an executor
/// keying its store by operation metadata sees GetBoard's own, not the suite's labels.
#[tokio::test]
async fn redirected_read_whole_sends_the_generated_get_boards_request() {
    let recorder = Arc::new(RecordsRedirectedReads {
        inner: quick_stack().default_executor().unwrap(),
        seen: std::sync::Mutex::new(Vec::new()),
    });
    let report = executor_conformance::run(recorder.clone()).await;
    assert!(
        report.case("redirected-read-whole").unwrap().passed(),
        "{report}"
    );
    let seen = recorder.seen.lock().unwrap();
    let expected = (
        "Boards".to_string(),
        "GetBoard".to_string(),
        "board".to_string(),
        Some("7000".to_string()),
        true,
    );
    assert_eq!(seen.len(), 3, "{seen:?}");
    assert!(seen.iter().all(|read| *read == expected), "{seen:?}");
}

/// redirected-read-whole's read and the target its redirect leads to.
const REDIRECTED_PATH: &str = "/999/boards/7000";
const REDIRECTED_TARGET_LOCATION: &str = "/999/boards/7001?sig=conformance";

/// Answers redirected-read-whole's read with a redirect other than the one the server sent:
/// a 302 to another path ending in the target's, a 302 dropping the signed query, a 307 to
/// the right one, or (`USERINFO`) a 302 to the right URL with userinfo added.
struct RewritesRedirect(StatusCode, &'static str);

const USERINFO: &str = "userinfo";

#[async_trait]
impl RequestExecutor for RewritesRedirect {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        if request.url.path() != REDIRECTED_PATH {
            return quick_stack()
                .default_executor()
                .unwrap()
                .execute(request)
                .await;
        }
        let location = if self.1 == USERINFO {
            let mut url = request.url.join(REDIRECTED_TARGET_LOCATION).unwrap();
            url.set_username("user").unwrap();
            url.to_string()
        } else {
            self.1.to_string()
        };
        let mut headers = HeaderMap::new();
        headers.insert(
            fizzy_sdk::http::header::LOCATION,
            HeaderValue::from_str(&location).unwrap(),
        );
        Ok(ExecutorResponse::new(self.0, headers, Bytes::new()))
    }
}

#[tokio::test]
async fn the_suite_catches_a_read_redirect_the_server_did_not_send() {
    for (status, location) in [
        (
            StatusCode::FOUND,
            "/elsewhere/999/boards/7001?sig=conformance",
        ),
        (StatusCode::FOUND, "/999/boards/7001"),
        (StatusCode::TEMPORARY_REDIRECT, REDIRECTED_TARGET_LOCATION),
    ] {
        let report = executor_conformance::run(RewritesRedirect(status, location)).await;
        let expected: Vec<String> = (1..=3)
            .map(|read| {
                format!(
                    "read {read}: returned {} with Location {location}, not the redirect the server sent",
                    status.as_u16()
                )
            })
            .collect();
        assert_eq!(
            report.case("redirected-read-whole").unwrap().failures,
            expected,
            "{report}"
        );
    }
    let report = executor_conformance::run(RewritesRedirect(StatusCode::FOUND, USERINFO)).await;
    let failures = &report.case("redirected-read-whole").unwrap().failures;
    assert_eq!(failures.len(), 3, "{report}");
    assert!(
        failures.iter().all(|failure| failure.contains("://user@")
            && failure.ends_with("not the redirect the server sent")),
        "{report}"
    );
}

/// The default executor for everything but a GET, which goes out once on the SDK's own
/// reqwest transport (built with no redirect policy) and comes back as it was answered, a
/// 3xx included: a stack that hands a read's redirect back, as basecamp-sdk's Rust default
/// executor does, so a store over it sees the 302 rather than where it leads.
struct HandsBackReadRedirects {
    default: fizzy_sdk::DefaultExecutor,
    http: ReqwestClient,
}

#[async_trait]
impl RequestExecutor for HandsBackReadRedirects {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        if request.method != Method::GET {
            return self.default.execute(request).await;
        }
        let mut outgoing = fizzy_sdk::http::Request::builder()
            .method(Method::GET)
            .uri(request.url.as_str())
            .body(Bytes::new())
            .unwrap();
        *outgoing.headers_mut() = request.headers.clone();
        let response = fizzy_sdk::HttpClient::send(&self.http, outgoing).await?;
        let (status, headers) = (response.status(), response.headers().clone());
        let body = response
            .into_body()
            .collect(4 * 1024 * 1024, || {
                Error::new(ErrorCode::ApiError, "too large")
            })
            .await?;
        Ok(ExecutorResponse::new(status, headers, body))
    }
}

/// What a [`StoringExecutor`] keeps of a GET's answer.
#[derive(Clone, Copy, PartialEq)]
enum Keeps {
    /// A 2xx or 3xx as the origin sent it; a 5xx leaves the entry.
    WhatTheOriginSent,
    /// Wrong: whatever came back, a 5xx included.
    EveryStatus,
    /// Wrong: removes the entry on any status but a 2xx or 3xx.
    DropsOnError,
    /// Wrong: a 3xx as a 200 with the 3xx's (empty) body.
    RedirectsAs200,
    /// Wrong: a 2xx's JSON body re-encoded, the same fields in other bytes.
    Reencodes,
}

/// An app executor with a store of its own, keyed by URL, over [`HandsBackReadRedirects`].
/// The policy is the request's `Cache-Control`, which the SDK sets from the call's
/// [`fizzy_sdk::CachePolicy`] on a client with no response cache: a GET carrying
/// `only-if-cached` (CacheOnly) is answered from the store or misses; one carrying
/// `no-cache` (NetworkOnly) goes to the origin; any other is answered from the store when it
/// holds the URL. What it stores is its mode's.
struct StoringExecutor {
    inner: HandsBackReadRedirects,
    keeps: Keeps,
    store: Mutex<std::collections::HashMap<String, ExecutorResponse>>,
    answered: Mutex<Vec<String>>,
}

impl StoringExecutor {
    fn new(keeps: Keeps) -> Arc<StoringExecutor> {
        Arc::new(StoringExecutor {
            inner: HandsBackReadRedirects {
                default: quick_stack().default_executor().unwrap(),
                http: ReqwestClient::default(),
            },
            keeps,
            store: Mutex::default(),
            answered: Mutex::default(),
        })
    }

    /// How many of the requests for `path` the store answered.
    fn store_answers(&self, path: &str) -> usize {
        self.answered
            .lock()
            .unwrap()
            .iter()
            .filter(|answered| *answered == path)
            .count()
    }
}

fn carries(request: &ExecutorRequest, directive: &str) -> bool {
    request
        .headers
        .get_all(fizzy_sdk::http::header::CACHE_CONTROL)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(','))
        .any(|candidate| candidate.trim().eq_ignore_ascii_case(directive))
}

#[async_trait]
impl RequestExecutor for StoringExecutor {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let get = request.method == Method::GET;
        let cache_only = carries(&request, "only-if-cached");
        let network_only = carries(&request, "no-cache");
        let key = request.url.to_string();
        if get && !network_only {
            let hit = self.store.lock().unwrap().get(&key).cloned();
            if let Some(hit) = hit {
                self.answered
                    .lock()
                    .unwrap()
                    .push(request.url.path().to_string());
                return Ok(hit);
            }
            if cache_only {
                return Err(ExecutorError::CacheMiss);
            }
        }
        let answer = self.inner.execute(request).await?;
        if get {
            let status = answer.status;
            let kept = status.is_success() || status.is_redirection();
            let mut store = self.store.lock().unwrap();
            match self.keeps {
                Keeps::WhatTheOriginSent => {
                    if kept {
                        store.insert(key, answer.clone());
                    }
                }
                Keeps::EveryStatus => {
                    store.insert(key, answer.clone());
                }
                Keeps::DropsOnError => {
                    if kept {
                        store.insert(key, answer.clone());
                    } else {
                        store.remove(&key);
                    }
                }
                Keeps::RedirectsAs200 => {
                    if status.is_success() {
                        store.insert(key, answer.clone());
                    } else if status.is_redirection() {
                        store.insert(
                            key,
                            ExecutorResponse::new(
                                StatusCode::OK,
                                answer.headers.clone(),
                                answer.body.clone(),
                            ),
                        );
                    }
                }
                Keeps::Reencodes => {
                    if status.is_success() && !answer.body.is_empty() {
                        let value: serde_json::Value =
                            serde_json::from_slice(&answer.body).unwrap();
                        store.insert(
                            key,
                            ExecutorResponse::new(
                                status,
                                answer.headers.clone(),
                                serde_json::to_vec_pretty(&value).unwrap(),
                            ),
                        );
                    }
                }
            }
        }
        Ok(answer)
    }
}

const STORED_PATH: &str = "/1/boards/9";

#[tokio::test]
async fn the_suite_catches_an_executor_that_stores_a_stale_answer() {
    let report = executor_conformance::run(StoringExecutor::new(Keeps::WhatTheOriginSent)).await;
    assert_eq!(
        report.case("read-your-writes").unwrap().failures,
        [
            "a cache-only read after the stale answer was answered: the executor stored a 2xx carrying Freshness: stale"
        ],
        "{report}"
    );
}

#[tokio::test]
async fn a_storing_executor_passes_from_its_store() {
    let executor = StoringExecutor::new(Keeps::WhatTheOriginSent);
    let report = executor_conformance::run(executor.clone()).await;
    for name in [
        "write-redirect-not-followed",
        "error-keeps-stored",
        "redirected-read-whole",
    ] {
        assert!(report.case(name).unwrap().passed(), "{name}: {report}");
    }
    assert_eq!(
        executor.store_answers(STORED_PATH),
        3,
        "the cache-only reads came from the store: {report}"
    );
    assert_eq!(
        executor.store_answers(REDIRECTED_PATH),
        2,
        "reads 2 and 3 were the stored 302: {report}"
    );
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_stores_a_5xx() {
    let report = executor_conformance::run(StoringExecutor::new(Keeps::EveryStatus)).await;
    assert_eq!(
        report.case("error-keeps-stored").unwrap().failures,
        [
            "503: the cache-only read after it surfaced api_error (HTTP 503): the 503 replaced the stored copy",
            "500: the cache-only read after it surfaced api_error (HTTP 500): the 500 replaced the stored copy",
        ],
        "{report}"
    );
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_drops_its_entry_on_a_5xx() {
    let report = executor_conformance::run(StoringExecutor::new(Keeps::DropsOnError)).await;
    assert_eq!(
        report.case("error-keeps-stored").unwrap().failures,
        [
            "503: the cache-only read after it missed: the 503 removed the stored copy, which a 5xx leaves alone",
            "500: the cache-only read after it missed: the 500 removed the stored copy, which a 5xx leaves alone",
        ],
        "{report}"
    );
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_stores_other_bytes_than_the_origin_sent() {
    let report = executor_conformance::run(StoringExecutor::new(Keeps::Reencodes)).await;
    let other = "as Stored, but not byte for byte the body the server sent";
    assert_eq!(
        report.case("error-keeps-stored").unwrap().failures,
        [
            format!("the cache-only read after the first read came back {other}"),
            format!("503: the cache-only read after it came back {other}, not the stored copy"),
            format!("500: the cache-only read after it came back {other}, not the stored copy"),
        ],
        "{report}"
    );
}

#[tokio::test]
async fn the_suite_catches_an_executor_that_keeps_a_redirect_as_an_empty_200() {
    let report = executor_conformance::run(StoringExecutor::new(Keeps::RedirectsAs200)).await;
    assert_eq!(
        report.case("redirected-read-whole").unwrap().failures,
        [
            "read 2: returned 200 with 0 bytes that are not the target's; a redirect's empty body kept as a 200 is decoded as the read's answer",
            "read 3: returned 200 with 0 bytes that are not the target's; a redirect's empty body kept as a 200 is decoded as the read's answer",
        ],
        "{report}"
    );
}

/// The waits between a slow-retrying executor's attempts: a read-retry policy like Ktor's
/// `HttpRequestRetry` (three retries at 1, 2 and 4 s plus jitter), scaled down.
const RETRY_WAITS: [std::time::Duration; 3] = [
    std::time::Duration::from_millis(100),
    std::time::Duration::from_millis(200),
    std::time::Duration::from_millis(400),
];

/// An app executor with a read-retry policy of its own (basecamp-sdk SPEC §13 rule 2) over a
/// storing one: an idempotent request answered 5xx goes again, up to three more times, after
/// a real wait. It counts each attempt by path. Each attempt caps the default stack under
/// the store at one send, so these retries are the only ones and each attempt that passes
/// the store reaches the origin once.
struct SlowlyRetries {
    inner: Arc<StoringExecutor>,
    attempts: Mutex<std::collections::HashMap<String, usize>>,
}

impl SlowlyRetries {
    fn new(keeps: Keeps) -> Arc<SlowlyRetries> {
        Arc::new(SlowlyRetries {
            inner: StoringExecutor::new(keeps),
            attempts: Mutex::default(),
        })
    }

    /// How many of the attempts for `path` went past the store to the origin.
    fn sent(&self, path: &str) -> usize {
        let attempts = self.attempts.lock().unwrap().get(path).copied();
        attempts.unwrap_or_default() - self.inner.store_answers(path)
    }
}

#[async_trait]
impl RequestExecutor for SlowlyRetries {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let mut waits = RETRY_WAITS.iter();
        loop {
            *self
                .attempts
                .lock()
                .unwrap()
                .entry(request.url.path().to_string())
                .or_default() += 1;
            let mut once = request.retry_policy();
            once.attempts = 1;
            let answer = self
                .inner
                .execute(request.clone().with_retry_policy(once))
                .await?;
            match waits.next() {
                Some(wait) if request.idempotent && answer.status.is_server_error() => {
                    tokio::time::sleep(*wait).await;
                }
                _ => return Ok(answer),
            }
        }
    }
}

#[tokio::test]
async fn a_storing_executor_that_retries_its_5xx_reads_slowly_still_passes() {
    let bare = executor_conformance::run(StoringExecutor::new(Keeps::WhatTheOriginSent)).await;
    let executor = SlowlyRetries::new(Keeps::WhatTheOriginSent);
    let report = executor_conformance::run(executor.clone()).await;
    // Every case comes out as it does bare: the retried client reads of
    // statuses-pass-through and non-idempotent-once included.
    assert_eq!(report.cases.len(), bare.cases.len(), "{report}");
    for case in &bare.cases {
        assert_eq!(
            report.case(case.name).unwrap().failures,
            case.failures,
            "{}: {report}",
            case.name
        );
    }
    for name in [
        "statuses-pass-through",
        "non-idempotent-once",
        "error-keeps-stored",
    ] {
        assert!(report.case(name).unwrap().passed(), "{name}: {report}");
    }
    assert_eq!(
        executor.inner.store_answers(STORED_PATH),
        3,
        "the cache-only reads came from the store: {report}"
    );
    assert_eq!(
        executor.sent(STORED_PATH),
        9,
        "the first read once, then the 503 and the 500 four times each: {report}"
    );
}

#[tokio::test]
async fn the_suite_catches_a_wrong_store_behind_a_slow_retry_as_it_does_bare() {
    for keeps in [Keeps::EveryStatus, Keeps::DropsOnError] {
        let bare = executor_conformance::run(StoringExecutor::new(keeps)).await;
        let retried = executor_conformance::run(SlowlyRetries::new(keeps)).await;
        let failures = |report: &executor_conformance::Report| {
            report.case("error-keeps-stored").unwrap().failures.clone()
        };
        assert!(!failures(&bare).is_empty(), "{bare}");
        assert_eq!(failures(&retried), failures(&bare), "{retried}");
    }
}
