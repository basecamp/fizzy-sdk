//! The two-hop download (`UploadsService::download`, the root README's "Downloads"),
//! after Go's `download_test.go`: hop 1 to the API with the client's credentials and nothing
//! of JSON, hop 2 to the redirect's target with nothing of the client's, neither rendering
//! more of a URL than its origin.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, clippy::expect_used, missing_docs)]

mod support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::cache::{CachedResponse, ResponseCache};
use fizzy_sdk::http::{
    Body, HeaderMap, HeaderValue, HttpClient, Method, Request, ReqwestClient, Response, StatusCode,
};
use fizzy_sdk::observability::{Hooks, RequestInfo, RequestResult};
use fizzy_sdk::{
    Client, ClientBuilder, Config, Error, ErrorCode, ExecutorError, ExecutorRequest,
    ExecutorResponse, RequestExecutor,
};
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::{ACCOUNT, TOKEN, builder};

const BLOB: &str = "/999/rails/active_storage/blobs/redirect/abc/report.pdf";
/// The signed target's path and query: a credential, so never rendered.
const SIGNED: &str = "/storage/k?sig=SECRET123";

/// Every request the hooks saw, as "METHOD url".
#[derive(Default)]
struct Seen(Mutex<Vec<String>>);

impl Seen {
    fn all(&self) -> Vec<String> {
        self.0.lock().unwrap().clone()
    }
}

impl Hooks for Seen {
    fn on_request_start(&self, info: &RequestInfo) {
        self.0
            .lock()
            .unwrap()
            .push(format!("{} {}", info.method, info.url));
    }

    fn on_request_end(&self, info: &RequestInfo, result: &RequestResult<'_>) {
        if let Some(error) = result.error {
            self.0
                .lock()
                .unwrap()
                .push(format!("end {} {error} {error:?}", info.url));
        }
    }
}

fn origin(server: &MockServer) -> String {
    format!("{}/", server.uri())
}

async fn download(
    client: ClientBuilder,
    url: &str,
) -> Result<(String, fizzy_sdk::uploads::DownloadResult), Error> {
    let mut file = tokio::time::timeout(
        Duration::from_secs(10),
        client
            .build()
            .unwrap()
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .download(url),
    )
    .await
    .expect("the download hung")?;
    let mut body = Vec::new();
    while let Some(chunk) = file.body.chunk().await? {
        body.extend_from_slice(&chunk);
    }
    Ok((String::from_utf8(body).unwrap(), file))
}

async fn fails(client: ClientBuilder, url: &str) -> Error {
    download(client, url).await.unwrap_err()
}

/// Nothing the error renders names the target past its origin.
fn renders_no_target(error: &Error) {
    let shown = format!("{error} {error:?} {}", error.hint().unwrap_or_default());
    for secret in [
        "SECRET123",
        "/storage",
        "/k",
        "active_storage",
        "report.pdf",
    ] {
        assert!(!shown.contains(secret), "{secret} in {shown}");
    }
}

async fn redirect_then(server: &MockServer, location: &str) {
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", location))
        .mount(server)
        .await;
}

async fn storage_answers(server: &MockServer, answer: ResponseTemplate) {
    Mock::given(method("GET"))
        .and(path("/storage/k"))
        .respond_with(answer)
        .mount(server)
        .await;
}

async fn requests(server: &MockServer, at: &str) -> usize {
    server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .filter(|request| request.url.path() == at)
        .count()
}

#[tokio::test]
async fn hop_1_carries_the_credential_and_hop_2_nothing_of_the_clients() {
    let server = MockServer::start().await;
    redirect_then(&server, SIGNED).await;
    storage_answers(
        &server,
        ResponseTemplate::new(200).set_body_raw("424242", "application/pdf"),
    )
    .await;
    let seen = Arc::new(Seen::default());
    let (body, file) = download(builder(&server).hooks(seen.clone()), BLOB)
        .await
        .unwrap();
    assert_eq!(body, "424242");
    assert_eq!(file.content_type.as_deref(), Some("application/pdf"));
    assert_eq!(file.content_length, Some(6));
    assert_eq!(file.filename, "report.pdf");

    let sent = server.received_requests().await.unwrap();
    assert_eq!(sent.len(), 2);
    let hop1 = &sent[0].headers;
    assert_eq!(
        hop1.get("authorization").unwrap(),
        &format!("Bearer {TOKEN}")
    );
    assert!(hop1.get("content-type").is_none());
    assert!(
        hop1.get("accept")
            .is_none_or(|accept| !accept.to_str().unwrap().contains("json")),
        "{hop1:?}"
    );
    let hop2 = &sent[1].headers;
    assert_eq!(sent[1].url.query(), Some("sig=SECRET123"));
    assert!(hop2.get("authorization").is_none(), "{hop2:?}");
    assert!(hop2.get("cookie").is_none(), "{hop2:?}");
    assert!(hop2.get("user-agent").is_some(), "{hop2:?}");
    // The hooks see hop 1 alone, at its origin.
    assert_eq!(seen.all(), [format!("GET {}", origin(&server))]);
}

/// What each transport was handed, header names and all.
#[derive(Default)]
struct Recording {
    inner: Option<ReqwestClient>,
    seen: Mutex<Vec<(String, Vec<String>)>>,
}

impl Recording {
    fn over_reqwest() -> Arc<Recording> {
        Arc::new(Recording {
            inner: Some(ReqwestClient::with_timeout(Duration::from_secs(30)).unwrap()),
            seen: Mutex::default(),
        })
    }

    fn seen(&self) -> Vec<(String, Vec<String>)> {
        self.seen.lock().unwrap().clone()
    }
}

#[async_trait]
impl HttpClient for Recording {
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
        let mut names: Vec<String> = request
            .headers()
            .keys()
            .map(|name| name.as_str().to_string())
            .collect();
        names.sort();
        self.seen
            .lock()
            .unwrap()
            .push((request.uri().path().to_string(), names));
        self.inner.as_ref().unwrap().send(request).await
    }
}

#[derive(Clone)]
struct Shared(Arc<Recording>);

#[async_trait]
impl HttpClient for Shared {
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
        self.0.send(request).await
    }
}

#[tokio::test]
async fn each_hop_hands_its_transport_the_user_agent_and_hop_1_the_credential_alone() {
    let server = MockServer::start().await;
    redirect_then(&server, SIGNED).await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let api = Recording::over_reqwest();
    let storage = Recording::over_reqwest();
    let (body, _) = download(
        builder(&server)
            .http_client(Shared(api.clone()))
            .storage_http_client(Shared(storage.clone())),
        BLOB,
    )
    .await
    .unwrap();
    assert_eq!(body, "ok");
    assert_eq!(
        api.seen(),
        [(
            BLOB.to_string(),
            vec!["authorization".to_string(), "user-agent".to_string()]
        )]
    );
    assert_eq!(
        storage.seen(),
        [("/storage/k".to_string(), vec!["user-agent".to_string()])]
    );
}

#[tokio::test]
async fn a_cookie_session_goes_to_hop_1_only() {
    let server = MockServer::start().await;
    redirect_then(&server, SIGNED).await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let client =
        Client::builder(Config::default().with_base_url(server.uri())).session_token("abc");
    download(client, BLOB).await.unwrap();
    let sent = server.received_requests().await.unwrap();
    assert!(sent[0].headers.get("cookie").is_some());
    assert!(sent[1].headers.get("cookie").is_none());
    assert!(sent[1].headers.get("authorization").is_none());
}

#[tokio::test]
async fn an_absolute_url_is_requested_on_the_apis_origin() {
    let server = MockServer::start().await;
    redirect_then(&server, SIGNED).await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let (body, _) = download(
        builder(&server),
        &format!("https://elsewhere.example{BLOB}?disposition=attachment#frag"),
    )
    .await
    .unwrap();
    assert_eq!(body, "ok");
    let sent = server.received_requests().await.unwrap();
    assert_eq!(sent[0].url.path(), BLOB);
    assert_eq!(sent[0].url.query(), Some("disposition=attachment"));
}

#[tokio::test]
async fn hop_1s_own_2xx_is_the_file() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/exports/notes"))
        .respond_with(ResponseTemplate::new(200).set_body_string("plain"))
        .mount(&server)
        .await;
    let (body, file) = download(builder(&server), "/999/exports/notes")
        .await
        .unwrap();
    assert_eq!(body, "plain");
    assert_eq!(file.filename, "notes");
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

#[tokio::test]
async fn a_url_that_is_neither_a_path_nor_absolute_is_refused_before_any_request() {
    let server = MockServer::start().await;
    for url in [
        "",
        "//evil.example/x",
        "/\\evil.example/x",
        "relative/path",
        "ftp://host/x",
        "mailto:a@b",
        "https:///nohost",
        "/x\r\n/evil",
    ] {
        let error = fails(builder(&server), url).await;
        assert_eq!(error.code(), ErrorCode::Usage, "{url:?}: {error:?}");
    }
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn a_redirect_to_sign_in_is_an_auth_error() {
    for location in ["/session/new", "/session/menu", "/session"] {
        let server = MockServer::start().await;
        redirect_then(&server, location).await;
        let error = fails(builder(&server), BLOB).await;
        assert_eq!(
            error.code(),
            ErrorCode::AuthRequired,
            "{location}: {error:?}"
        );
        assert_eq!(error.http_status(), Some(302));
        assert_eq!(
            server.received_requests().await.unwrap().len(),
            1,
            "{location}"
        );
    }
}

#[tokio::test]
async fn an_unsafe_location_is_refused_without_rendering_it() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/none"))
        .respond_with(ResponseTemplate::new(302))
        .mount(&server)
        .await;
    let error = fails(builder(&server), "/999/none").await;
    assert_eq!(error.code(), ErrorCode::ApiError, "{error:?}");
    assert_eq!(error.http_status(), Some(302));
    assert!(error.to_string().contains("has no Location"), "{error}");

    for location in [
        "http://storage.example/k?sig=SECRET123",
        "https://user:pw@storage.example/k?sig=SECRET123",
        "ftp://storage.example/k?sig=SECRET123",
        "https://%zz/k?sig=SECRET123",
    ] {
        let server = MockServer::start().await;
        redirect_then(&server, location).await;
        let error = fails(builder(&server), BLOB).await;
        assert_eq!(error.code(), ErrorCode::ApiError, "{location}: {error:?}");
        assert_eq!(error.http_status(), Some(302), "{location}");
        assert!(error.to_string().contains("not followed"), "{error}");
        renders_no_target(&error);
        assert!(
            !format!("{error:?}").contains("storage.example"),
            "{error:?}"
        );
        assert_eq!(
            server.received_requests().await.unwrap().len(),
            1,
            "{location}"
        );
    }
}

#[tokio::test]
async fn hop_1_is_resent_on_503_and_429_and_answers_the_redirect() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(503).insert_header("Retry-After", "0"))
        .up_to_n_times(1)
        .with_priority(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(429))
        .up_to_n_times(1)
        .with_priority(2)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", SIGNED))
        .with_priority(3)
        .mount(&server)
        .await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let recorder = Arc::new(support::Recorder::default());
    let (body, _) = download(builder(&server).hooks(recorder.clone()), BLOB)
        .await
        .unwrap();
    assert_eq!(body, "ok");
    assert_eq!(requests(&server, BLOB).await, 3);
    assert_eq!(recorder.retries(), [2, 3]);
    assert_eq!(recorder.requests(), [1, 2, 3]);
}

#[tokio::test]
async fn hop_1_is_never_resent_on_500_which_is_not_retryable() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(500))
        .mount(&server)
        .await;
    let error = fails(builder(&server), BLOB).await;
    assert_eq!(error.code(), ErrorCode::ApiError, "{error:?}");
    assert_eq!(error.http_status(), Some(500));
    assert!(!error.is_retryable());
    assert_eq!(requests(&server, BLOB).await, 1);
}

#[tokio::test]
async fn hop_1_without_retries_is_sent_once() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(503))
        .mount(&server)
        .await;
    let error = fails(builder(&server).max_attempts(1), BLOB).await;
    assert_eq!(error.http_status(), Some(503));
    assert!(error.is_retryable());
    assert_eq!(requests(&server, BLOB).await, 1);
}

#[tokio::test]
async fn hop_1s_404_is_not_found_and_renders_no_path() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(404))
        .mount(&server)
        .await;
    let error = fails(builder(&server), BLOB).await;
    assert_eq!(error.code(), ErrorCode::NotFound, "{error:?}");
    renders_no_target(&error);
}

#[tokio::test]
async fn hop_2_is_sent_once_whatever_it_answers_and_never_followed() {
    for (status, expected) in [
        (503, "download failed with status 503"),
        (403, "download failed with status 403"),
        (
            302,
            "redirect 302 on the signed download hop is not followed",
        ),
    ] {
        let server = MockServer::start().await;
        redirect_then(&server, SIGNED).await;
        storage_answers(
            &server,
            ResponseTemplate::new(status)
                .insert_header("Location", "/elsewhere?sig=SECRET123")
                .set_body_string("SECRET123 /k"),
        )
        .await;
        let error = fails(builder(&server), BLOB).await;
        assert_eq!(error.code(), ErrorCode::ApiError, "{status}: {error:?}");
        assert_eq!(error.http_status(), Some(status));
        assert!(error.to_string().contains(expected), "{error}");
        assert!(!error.is_retryable(), "{status}");
        renders_no_target(&error);
        assert_eq!(requests(&server, "/storage/k").await, 1, "{status}");
        assert_eq!(requests(&server, "/elsewhere").await, 0, "{status}");
    }
}

#[tokio::test]
async fn hop_2_follows_no_redirect_to_another_origin() {
    let server = MockServer::start().await;
    let foreign = MockServer::start().await;
    redirect_then(&server, SIGNED).await;
    storage_answers(
        &server,
        ResponseTemplate::new(302).insert_header("Location", format!("{}/x", foreign.uri())),
    )
    .await;
    let error = fails(builder(&server), BLOB).await;
    assert_eq!(error.http_status(), Some(302));
    assert!(foreign.received_requests().await.unwrap().is_empty());
}

/// An app's executor: answers from a script and records every request.
struct AppExecutor {
    answers: Mutex<Vec<ExecutorResponse>>,
    seen: Mutex<Vec<ExecutorRequest>>,
}

impl AppExecutor {
    fn answering(mut answers: Vec<ExecutorResponse>) -> Arc<AppExecutor> {
        answers.reverse();
        Arc::new(AppExecutor {
            answers: Mutex::new(answers),
            seen: Mutex::default(),
        })
    }
}

#[async_trait]
impl RequestExecutor for AppExecutor {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.seen.lock().unwrap().push(request);
        Ok(self.answers.lock().unwrap().pop().unwrap())
    }
}

#[derive(Clone)]
struct Executor(Arc<AppExecutor>);

#[async_trait]
impl RequestExecutor for Executor {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.0.execute(request).await
    }
}

fn status(code: u16) -> StatusCode {
    StatusCode::from_u16(code).unwrap()
}

#[tokio::test]
async fn under_an_app_executor_hop_1_is_one_execute_with_the_user_agent_alone() {
    let executor = AppExecutor::answering(vec![ExecutorResponse::new(
        status(500),
        HeaderMap::new(),
        Bytes::new(),
    )]);
    let client = Client::builder(Config::default().with_base_url("https://fizzy.example"))
        .executor(Executor(executor.clone()));
    let error = fails(client, BLOB).await;
    assert_eq!(error.http_status(), Some(500));
    assert!(!error.is_retryable());
    let seen = executor.seen.lock().unwrap();
    assert_eq!(seen.len(), 1);
    let request = &seen[0];
    assert_eq!(request.method, Method::GET);
    assert_eq!(request.url.as_str(), format!("https://fizzy.example{BLOB}"));
    let names: Vec<&str> = request
        .headers
        .keys()
        .map(fizzy_sdk::http::HeaderName::as_str)
        .collect();
    assert_eq!(names, ["user-agent"]);
    assert!(request.body.is_none());
    assert!(request.request_options.is_empty());
    assert_eq!(request.operation.service, "Uploads");
    assert_eq!(request.operation.operation, "Download");
    assert!(!request.retry_policy().retry_on.contains(&500));
    for code in [429, 502, 503, 504] {
        assert!(request.retry_policy().retry_on.contains(&code), "{code}");
    }
}

#[tokio::test]
async fn an_executor_that_followed_the_redirect_itself_answers_the_file() {
    let mut headers = HeaderMap::new();
    headers.insert("content-type", HeaderValue::from_static("text/plain"));
    let executor =
        AppExecutor::answering(vec![ExecutorResponse::new(status(200), headers, "file")]);
    let client = Client::builder(Config::default().with_base_url("https://fizzy.example"))
        .executor(Executor(executor.clone()));
    let (body, file) = download(client, BLOB).await.unwrap();
    assert_eq!(body, "file");
    assert_eq!(file.content_type.as_deref(), Some("text/plain"));
    assert_eq!(file.content_length, Some(4));
}

#[tokio::test]
async fn under_an_app_executor_hop_2_goes_out_on_the_storage_client() {
    let server = MockServer::start().await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let mut headers = HeaderMap::new();
    headers.insert(
        "location",
        HeaderValue::from_str(&format!("{}{SIGNED}", server.uri())).unwrap(),
    );
    let executor = AppExecutor::answering(vec![ExecutorResponse::new(status(302), headers, "")]);
    let client = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(Executor(executor.clone()));
    let (body, _) = download(client, BLOB).await.unwrap();
    assert_eq!(body, "ok");
    assert_eq!(executor.seen.lock().unwrap().len(), 1);
    let sent = server.received_requests().await.unwrap();
    assert_eq!(sent.len(), 1);
    assert!(sent[0].headers.get("authorization").is_none());
}

/// What an executor logs of a download names no signed URL: its path holds a signed blob id,
/// and the redirect's `Location` is the signed target.
#[tokio::test]
async fn an_executors_request_and_answer_render_no_signed_url() {
    let mut headers = HeaderMap::new();
    headers.insert("location", SIGNED.parse().unwrap());
    headers.insert("x-request-id", "req-1".parse().unwrap());
    let mut answer = ExecutorResponse::new(status(302), headers, "");
    answer.url = Some(format!("https://fizzy.example{BLOB}").parse().unwrap());
    let shown = format!("{answer:?}");
    assert!(
        shown.contains("req-1") && shown.contains("[REDACTED]"),
        "{shown}"
    );
    assert!(!shown.contains(SIGNED) && !shown.contains(BLOB), "{shown}");

    let executor = AppExecutor::answering(vec![ExecutorResponse::new(
        status(404),
        HeaderMap::new(),
        "",
    )]);
    let client = Client::builder(Config::default().with_base_url("https://fizzy.example"))
        .executor(Executor(executor.clone()));
    fails(client, BLOB).await;
    let shown = format!("{:?}", executor.seen.lock().unwrap()[0]);
    assert!(shown.contains("https://fizzy.example"), "{shown}");
    assert!(!shown.contains(BLOB), "{shown}");
}

#[tokio::test]
async fn the_default_executor_sends_hop_1_with_the_credential_and_answers_its_redirect() {
    let server = MockServer::start().await;
    redirect_then(&server, SIGNED).await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let stack = builder(&server)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let client = Client::builder(Config::default().with_base_url(server.uri())).executor(stack);
    let (body, _) = download(client, BLOB).await.unwrap();
    assert_eq!(body, "ok");
    let sent = server.received_requests().await.unwrap();
    assert_eq!(sent.len(), 2);
    assert_eq!(
        sent[0].headers.get("authorization").unwrap(),
        &format!("Bearer {TOKEN}")
    );
    assert!(
        sent[0]
            .headers
            .get("accept")
            .is_none_or(|accept| !accept.to_str().unwrap().contains("json"))
    );
    assert!(sent[1].headers.get("authorization").is_none());
}

/// The default executor resends hop 1 as the direct path does: the `Retry-After` read on every
/// resent status (429/502/503/504), not on 429 and 503 alone.
fn default_executor_over(server: &MockServer, stack: ClientBuilder) -> ClientBuilder {
    let stack = stack.build().unwrap().default_executor().unwrap();
    Client::builder(Config::default().with_base_url(server.uri())).executor(stack)
}

#[tokio::test]
async fn the_default_executor_waits_hop_1s_retry_after_on_a_502() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(502).insert_header("Retry-After", "1"))
        .up_to_n_times(1)
        .with_priority(1)
        .mount(&server)
        .await;
    redirect_then(&server, SIGNED).await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let started = std::time::Instant::now();
    let (body, _) = download(default_executor_over(&server, builder(&server)), BLOB)
        .await
        .unwrap();
    assert_eq!(body, "ok");
    assert_eq!(requests(&server, BLOB).await, 2);
    // The backoff is 20 ms: only the server's wait takes this long.
    assert!(
        started.elapsed() >= Duration::from_millis(900),
        "resent after {:?}, not the second Retry-After asked",
        started.elapsed()
    );
}

#[tokio::test]
async fn the_default_executor_hands_back_hop_1s_504_asking_past_max_retry_after() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(504).insert_header("Retry-After", "2"))
        .mount(&server)
        .await;
    let stack = builder(&server).max_retry_after(Duration::from_secs(1));
    let error = fails(default_executor_over(&server, stack), BLOB).await;
    assert_eq!(error.http_status(), Some(504), "{error:?}");
    assert_eq!(requests(&server, BLOB).await, 1);
}

#[tokio::test]
async fn the_default_executor_treats_an_unparsable_location_as_final() {
    let server = MockServer::start().await;
    redirect_then(&server, "https://%zz/k?sig=SECRET123").await;
    let stack = builder(&server)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let client = Client::builder(Config::default().with_base_url(server.uri())).executor(stack);
    let error = fails(client, BLOB).await;
    assert_eq!(error.code(), ErrorCode::ApiError, "{error:?}");
    assert_eq!(error.http_status(), Some(302));
    renders_no_target(&error);
    assert_eq!(server.received_requests().await.unwrap().len(), 1);
}

/// An API on a raw socket whose hop-1 redirect promises more body than it sends, then
/// hangs up (`hold: false`) or holds the connection open (`hold: true`); the redirect's
/// target on the same socket answers "ok". Answers the base URL.
async fn api_with_a_broken_redirect_body(hold: bool) -> String {
    api_with_a_broken_redirect_body_to(SIGNED, hold).await
}

async fn api_with_a_broken_redirect_body_to(location: &'static str, hold: bool) -> String {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            tokio::spawn(async move {
                let mut head = Vec::new();
                let mut buffer = [0u8; 1024];
                while !head.windows(4).any(|window| window == b"\r\n\r\n") {
                    let read = socket.read(&mut buffer).await.unwrap_or(0);
                    if read == 0 {
                        return;
                    }
                    head.extend_from_slice(&buffer[..read]);
                }
                let head = String::from_utf8_lossy(&head).into_owned();
                if head.starts_with(&format!("GET {BLOB} ")) {
                    let redirect = format!(
                        "HTTP/1.1 302 Found\r\nLocation: {location}\r\nContent-Length: 100\r\n\r\nshort"
                    );
                    socket.write_all(redirect.as_bytes()).await.unwrap();
                    if hold {
                        tokio::time::sleep(Duration::from_secs(30)).await;
                    }
                } else {
                    socket
                        .write_all(
                            b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok",
                        )
                        .await
                        .unwrap();
                }
            });
        }
    });
    base
}

async fn default_executor_download_over_a_broken_redirect_body(hold: bool) {
    let base = api_with_a_broken_redirect_body(hold).await;
    let stack = Client::builder(Config::default().with_base_url(base.clone()))
        .access_token(TOKEN)
        .timeout(Duration::from_millis(500))
        .max_attempts(1)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let client = Client::builder(Config::default().with_base_url(base)).executor(stack);
    let (body, _) = download(client, BLOB).await.unwrap();
    assert_eq!(body, "ok");
}

/// A download's hop-1 redirect is answered from its status and headers alone: a body that
/// breaks off is never read, so it can't fail the download before the file is fetched.
#[tokio::test]
async fn the_default_executor_follows_a_redirect_whose_body_breaks_off() {
    default_executor_download_over_a_broken_redirect_body(false).await;
}

/// Nor can a redirect body that stops moving hold hop 1 until the client's timeout fails it.
#[tokio::test]
async fn the_default_executor_follows_a_redirect_whose_body_stalls() {
    default_executor_download_over_a_broken_redirect_body(true).await;
}

/// A redirect the download can't follow is that error, not its body's: here on a transport of
/// the caller's, which bounds nothing.
#[tokio::test]
async fn the_default_executor_reads_no_body_of_a_redirect_it_cannot_follow() {
    for hold in [false, true] {
        let base = api_with_a_broken_redirect_body_to("https://%zz/k", hold).await;
        let stack = Client::builder(Config::default().with_base_url(base.clone()))
            .access_token(TOKEN)
            .http_client(Shared(Recording::over_reqwest()))
            .build()
            .unwrap()
            .default_executor()
            .unwrap();
        let client = Client::builder(Config::default().with_base_url(base)).executor(stack);
        let error = tokio::time::timeout(Duration::from_secs(5), fails(client, BLOB))
            .await
            .expect("the redirect's body held the download");
        assert_eq!(error.http_status(), Some(302), "{error:?}");
        renders_no_target(&error);
    }
}

/// Hands the default executor a request of its own making.
#[derive(Clone)]
struct Rebuilding<E>(E);

#[async_trait]
impl<E: RequestExecutor> RequestExecutor for Rebuilding<E> {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        let mut rebuilt = ExecutorRequest::new(request.operation, request.method, request.url);
        rebuilt.headers = request.headers;
        rebuilt.headers.insert("x-trace", "1".parse().unwrap());
        self.0.execute(rebuilt).await
    }
}

#[tokio::test]
async fn a_request_a_wrapper_rebuilt_is_still_a_download() {
    let server = MockServer::start().await;
    redirect_then(&server, "/storage/k?sig=SECRET123").await;
    storage_answers(&server, ResponseTemplate::new(200).set_body_string("ok")).await;
    let stack = builder(&server)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let client =
        Client::builder(Config::default().with_base_url(server.uri())).executor(Rebuilding(stack));
    let (body, _) = download(client, BLOB).await.unwrap();
    assert_eq!(body, "ok");
    let sent = server.received_requests().await.unwrap();
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[0].headers.get("x-trace").unwrap(), "1");
    assert!(sent[0].headers.contains_key("authorization"));
    assert!(!sent[1].headers.contains_key("authorization"));
    assert!(!sent[1].headers.contains_key("x-trace"));
}

#[tokio::test]
async fn the_default_executor_caches_nothing_and_sends_no_validator() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/exports/notes"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_string("plain"),
        )
        .mount(&server)
        .await;
    let stack = builder(&server)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    let client = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(stack)
        .build()
        .unwrap();
    for _ in 0..2 {
        let file = client
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .download("/999/exports/notes")
            .await
            .unwrap();
        assert_eq!(
            &file
                .body
                .collect(1024, || Error::usage("big"))
                .await
                .unwrap()[..],
            b"plain"
        );
    }
    let sent = server.received_requests().await.unwrap();
    assert_eq!(sent.len(), 2);
    assert!(sent[1].headers.get("if-none-match").is_none());
}

/// A cache with an entry for every key, as after an earlier read of the same URL.
struct Full;

impl ResponseCache for Full {
    fn get(&self, _: &str) -> Option<CachedResponse> {
        Some(CachedResponse {
            etag: "\"stale\"".to_string(),
            ..CachedResponse::default()
        })
    }
    fn set(&self, _: &str, _: CachedResponse) {
        panic!("a download was cached");
    }
    fn invalidate(&self, _: &str) {}
    fn clear(&self) {}
}

#[tokio::test]
async fn a_download_never_asks_the_cache() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_string("plain"),
        )
        .mount(&server)
        .await;
    let (body, _) = download(builder(&server).cache(Full), BLOB).await.unwrap();
    assert_eq!(body, "plain");
    let stack = builder(&server).cache(Full);
    let (body, _) = download(default_executor_over(&server, stack), BLOB)
        .await
        .unwrap();
    assert_eq!(body, "plain");
    for sent in server.received_requests().await.unwrap() {
        assert!(sent.headers.get("if-none-match").is_none());
    }
}

#[tokio::test]
async fn hop_1_that_times_out_is_resent() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/exports/notes"))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_millis(1500)))
        .up_to_n_times(1)
        .with_priority(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/exports/notes"))
        .respond_with(ResponseTemplate::new(200).set_body_string("plain"))
        .with_priority(2)
        .mount(&server)
        .await;
    let (body, _) = download(
        builder(&server).timeout(Duration::from_millis(100)),
        "/999/exports/notes",
    )
    .await
    .unwrap();
    assert_eq!(body, "plain");
    assert_eq!(server.received_requests().await.unwrap().len(), 2);
}

#[tokio::test]
async fn hop_1_out_of_attempts_after_a_timeout_is_a_retryable_network_error_naming_no_path() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(200).set_delay(Duration::from_millis(1500)))
        .mount(&server)
        .await;
    let seen = Arc::new(Seen::default());
    let error = fails(
        builder(&server)
            .timeout(Duration::from_millis(100))
            .max_attempts(1)
            .hooks(seen.clone()),
        BLOB,
    )
    .await;
    assert_eq!(error.code(), ErrorCode::Network, "{error:?}");
    assert!(error.is_timeout(), "{error:?}");
    assert!(error.is_retryable());
    renders_no_target(&error);
    for line in seen.all() {
        assert!(!line.contains("active_storage"), "{line}");
    }
}

#[tokio::test]
async fn hop_1_that_cannot_connect_is_resent_and_renders_no_path() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    drop(listener);
    let seen = Arc::new(Seen::default());
    let client = Client::builder(Config::default().with_base_url(&base))
        .access_token(TOKEN)
        .base_delay(Duration::from_millis(5))
        .max_jitter(Duration::ZERO)
        .max_attempts(2)
        .hooks(seen.clone());
    let error = fails(client, BLOB).await;
    assert_eq!(error.code(), ErrorCode::Network, "{error:?}");
    assert!(error.is_retryable());
    renders_no_target(&error);
    let shown = seen.all();
    let started: Vec<&String> = shown
        .iter()
        .filter(|line| line.starts_with("GET "))
        .collect();
    assert_eq!(started, [&format!("GET {base}/"), &format!("GET {base}/")]);
    for line in shown {
        assert!(!line.contains("active_storage"), "{line}");
    }
}

/// How [`api_answering_the_file`] answers.
#[derive(Clone, Copy)]
enum Answering {
    /// 200 with a ten-byte body, one byte every so often.
    Trickle(Duration),
    /// Headers that never come.
    Silent,
    /// These bytes, then the connection held open.
    Holding(&'static [u8]),
}

/// An API on a raw socket answering the blob itself. Answers the base URL and a count of
/// connections.
async fn api_answering_the_file(answering: Answering) -> (String, Arc<AtomicUsize>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let count = Arc::new(AtomicUsize::new(0));
    let counted = count.clone();
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            counted.fetch_add(1, Ordering::SeqCst);
            tokio::spawn(async move {
                let mut head = Vec::new();
                let mut buffer = [0u8; 1024];
                while !head.windows(4).any(|window| window == b"\r\n\r\n") {
                    let read = socket.read(&mut buffer).await.unwrap_or(0);
                    if read == 0 {
                        return;
                    }
                    head.extend_from_slice(&buffer[..read]);
                }
                match answering {
                    Answering::Silent => tokio::time::sleep(Duration::from_secs(30)).await,
                    Answering::Holding(bytes) => {
                        socket.write_all(bytes).await.unwrap();
                        tokio::time::sleep(Duration::from_secs(30)).await;
                    }
                    Answering::Trickle(every) => {
                        socket
                            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n")
                            .await
                            .unwrap();
                        for byte in b"0123456789" {
                            tokio::time::sleep(every).await;
                            socket.write_all(&[*byte]).await.unwrap();
                        }
                        tokio::time::sleep(Duration::from_secs(30)).await;
                    }
                }
            });
        }
    });
    (base, count)
}

fn default_executor_client(base: &str, timeout: Duration) -> ClientBuilder {
    let stack = Client::builder(Config::default().with_base_url(base.to_string()))
        .access_token(TOKEN)
        .timeout(timeout)
        .max_attempts(1)
        .build()
        .unwrap()
        .default_executor()
        .unwrap();
    Client::builder(Config::default().with_base_url(base.to_string())).executor(stack)
}

/// Under the default executor, as without one, the client's timeout bounds hop 1 until its
/// answer comes, never the reading of a file the API answers itself.
#[tokio::test]
async fn the_default_executor_reads_a_file_that_trickles_past_the_client_timeout() {
    let (base, count) =
        api_answering_the_file(Answering::Trickle(Duration::from_millis(100))).await;
    let client = default_executor_client(&base, Duration::from_millis(300));
    let (body, _) = download(client, BLOB).await.unwrap();
    assert_eq!(body, "0123456789");
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn the_default_executor_fails_hop_1_whose_answer_never_comes_at_the_client_timeout() {
    let (base, count) = api_answering_the_file(Answering::Silent).await;
    let client = default_executor_client(&base, Duration::from_millis(300));
    let started = std::time::Instant::now();
    let error = fails(client, BLOB).await;
    let waited = started.elapsed();
    assert_eq!(error.code(), ErrorCode::Network, "{error:?}");
    assert!(error.is_timeout(), "{error:?}");
    assert!(waited >= Duration::from_millis(300), "{waited:?}");
    assert!(waited < Duration::from_secs(5), "{waited:?}");
    let shown = format!("{error} {error:?}");
    assert!(!shown.contains("/999"), "{shown}");
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

/// A failure's body that stops coming is read no longer than the client's timeout: the
/// status error comes with what arrived of it, or none.
#[tokio::test]
async fn the_default_executor_bounds_a_failure_body_that_stalls_by_the_client_timeout() {
    let (base, count) = api_answering_the_file(Answering::Holding(
        b"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 100\r\n\r\npartial",
    ))
    .await;
    let client = default_executor_client(&base, Duration::from_millis(300));
    let started = std::time::Instant::now();
    let error = fails(client, BLOB).await;
    let waited = started.elapsed();
    assert_eq!(error.http_status(), Some(500), "{error:?}");
    assert!(!error.is_retryable(), "{error:?}");
    assert!(waited < Duration::from_secs(5), "{waited:?}");
    assert_eq!(count.load(Ordering::SeqCst), 1);
}
