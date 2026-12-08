//! The one-call upload (`UploadsService::upload`): the create through the client, then the
//! storage PUT on its own, carrying nothing of the client's.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::http::{HeaderMap, StatusCode};
use fizzy_sdk::uploads::{
    UPLOAD_EXPIRED_HINT, UPLOAD_MISMATCH_HINT, UPLOAD_REFUSED_HINT, UploadOptions, UploadSource,
    UploadedFile,
};
use fizzy_sdk::{
    Client, Config, ErrorCode, ExecutorError, ExecutorRequest, ExecutorResponse, RequestExecutor,
    RequestOptions,
};
use serde_json::{Value, json};
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, Request, ResponseTemplate};

use support::{ACCOUNT, Recorder, TOKEN, account, builder};

const CREATE: &str = "/999/rails/active_storage/direct_uploads";
const STORAGE: &str = "/storage/blob-key";
/// The signed query: a credential, so never rendered.
const SIGNATURE: &str = "X-Amz-Signature=SECRETSIG";
/// MD5 of "abc", base64.
const ABC_MD5: &str = "kAFQmDzST7DWlj99KOF/cg==";
/// MD5 of nothing, base64.
const EMPTY_MD5: &str = "1B2M2Y8AsgTpgAmY7PhCfg==";

fn storage_url(server: &MockServer) -> String {
    format!("{}{STORAGE}?{SIGNATURE}", server.uri())
}

fn created(url: &str, byte_size: u64, checksum: &str) -> Value {
    json!({
        "id": "blob-1",
        "key": "blob-key",
        "filename": "a.png",
        "content_type": "image/png",
        "byte_size": byte_size,
        "checksum": checksum,
        "direct_upload": {
            "url": url,
            "headers": {
                "Content-Type": "image/png",
                "Content-MD5": checksum,
                "Content-Disposition": "inline; filename=\"a.png\"",
                "x-amz-meta-custom_key": "v1",
                "Content-Length": "999",
                "Host": "elsewhere.example.com",
            },
        },
        "signed_id": "signed-123",
        "attachable_sgid": "sgid-456",
    })
}

async fn mount_create(server: &MockServer, body: Value) {
    Mock::given(method("POST"))
        .and(path(CREATE))
        .respond_with(ResponseTemplate::new(200).set_body_json(body))
        .mount(server)
        .await;
}

async fn mount_put(server: &MockServer, template: ResponseTemplate) {
    Mock::given(method("PUT"))
        .and(path(STORAGE))
        .respond_with(template)
        .mount(server)
        .await;
}

async fn requests(server: &MockServer, verb: &str) -> Vec<Request> {
    server
        .received_requests()
        .await
        .unwrap()
        .into_iter()
        .filter(|request| request.method.as_str() == verb)
        .collect()
}

fn header<'a>(request: &'a Request, name: &str) -> Option<&'a str> {
    request
        .headers
        .get(name)
        .map(|value| value.to_str().unwrap())
}

/// Nothing of the client's on the PUT: no credential, no caller header.
fn assert_bare(put: &Request) {
    for name in ["authorization", "cookie", "x-caller", "proxy-authorization"] {
        assert!(header(put, name).is_none(), "the PUT carried {name}");
    }
    assert!(
        header(put, "transfer-encoding").is_none(),
        "the PUT was chunked"
    );
}

fn png(bytes: &'static [u8]) -> (UploadSource, UploadOptions) {
    (
        UploadSource::bytes(bytes),
        UploadOptions::new().filename("a.png"),
    )
}

#[tokio::test]
async fn uploads_bytes_with_exactly_the_create_headers_and_nothing_of_the_clients() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(&server, ResponseTemplate::new(204)).await;

    let (source, options) = png(b"abc");
    let uploaded = account(&server)
        .uploads()
        .upload(source, options)
        .await
        .unwrap();

    let create = &requests(&server, "POST").await[0];
    let sent: Value = serde_json::from_slice(&create.body).unwrap();
    assert_eq!(
        sent,
        json!({"blob": {"filename": "a.png", "content_type": "image/png", "byte_size": 3, "checksum": ABC_MD5}})
    );
    assert_eq!(
        header(create, "authorization"),
        Some(format!("Bearer {TOKEN}").as_str())
    );

    let puts = requests(&server, "PUT").await;
    assert_eq!(puts.len(), 1);
    let put = &puts[0];
    assert_eq!(put.url.query(), Some(SIGNATURE));
    assert_eq!(put.body, b"abc");
    assert_eq!(header(put, "content-length"), Some("3"));
    assert_eq!(header(put, "content-type"), Some("image/png"));
    assert_eq!(header(put, "content-md5"), Some(ABC_MD5));
    assert_eq!(
        header(put, "content-disposition"),
        Some("inline; filename=\"a.png\"")
    );
    assert_eq!(header(put, "x-amz-meta-custom_key"), Some("v1"));
    assert!(header(put, "user-agent").unwrap().starts_with("fizzy-sdk"));
    assert_ne!(header(put, "host"), Some("elsewhere.example.com"));
    assert_bare(put);

    assert_eq!(uploaded.signed_id, "signed-123");
    assert_eq!(uploaded.attachable_sgid, "sgid-456");
    assert_eq!(uploaded.filename, "a.png");
    assert_eq!(uploaded.content_type, "image/png");
    assert_eq!(uploaded.byte_size, 3);
    assert_eq!(
        uploaded.rich_text_tag(Some("A \"b\" & <c>'s")),
        "<action-text-attachment sgid=\"sgid-456\" caption=\"A &quot;b&quot; &amp; &lt;c&gt;&#39;s\"></action-text-attachment>"
    );
    assert_eq!(
        uploaded.rich_text_tag(None),
        "<action-text-attachment sgid=\"sgid-456\"></action-text-attachment>"
    );
}

#[tokio::test]
async fn a_session_cookie_never_reaches_the_put() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(&server, ResponseTemplate::new(200)).await;

    let client = Client::builder(Config::default().with_base_url(server.uri()))
        .session_token("session-secret")
        .build()
        .unwrap();
    let (source, options) = png(b"abc");
    client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, options)
        .await
        .unwrap();

    let create = &requests(&server, "POST").await[0];
    assert!(header(create, "cookie").unwrap().contains("session-secret"));
    assert_bare(&requests(&server, "PUT").await[0]);
}

#[tokio::test]
async fn a_callers_request_option_header_reaches_the_create_and_not_the_put() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(&server, ResponseTemplate::new(200)).await;

    let (source, options) = png(b"abc");
    account(&server)
        .with_request_options(RequestOptions::new().header("X-Caller", "caller-secret"))
        .uploads()
        .upload(source, options)
        .await
        .unwrap();

    let create = &requests(&server, "POST").await[0];
    assert_eq!(header(create, "x-caller"), Some("caller-secret"));
    assert_bare(&requests(&server, "PUT").await[0]);
}

/// An app's executor that authenticates the requests it sends and answers the create
/// itself.
struct AppExecutor {
    answer: Value,
    seen: Mutex<Vec<ExecutorRequest>>,
}

#[async_trait]
impl RequestExecutor for AppExecutor {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.seen.lock().unwrap().push(request);
        let mut headers = HeaderMap::new();
        headers.insert("content-type", "application/json".parse().unwrap());
        Ok(ExecutorResponse::new(
            StatusCode::OK,
            headers,
            Bytes::from(serde_json::to_vec(&self.answer).unwrap()),
        ))
    }
}

#[tokio::test]
async fn an_app_executor_sends_the_create_and_never_the_put() {
    let server = MockServer::start().await;
    mount_put(&server, ResponseTemplate::new(200)).await;
    let executor = Arc::new(AppExecutor {
        answer: created(&storage_url(&server), 3, ABC_MD5),
        seen: Mutex::new(Vec::new()),
    });

    let client = Client::builder(Config::default().with_base_url(server.uri()))
        .executor(executor.clone())
        .build()
        .unwrap();
    let (source, options) = png(b"abc");
    client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, options)
        .await
        .unwrap();

    let seen = executor.seen.lock().unwrap().clone();
    assert_eq!(seen.len(), 1, "the executor sent only the create");
    assert_eq!(seen[0].url.path(), CREATE);
    assert!(requests(&server, "POST").await.is_empty());
    let puts = requests(&server, "PUT").await;
    assert_eq!(puts.len(), 1);
    assert_bare(&puts[0]);
}

#[tokio::test]
async fn hooks_see_the_create_alone() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(&server, ResponseTemplate::new(200)).await;
    let recorder = Arc::new(Recorder::default());

    let client = builder(&server).hooks(recorder.clone()).build().unwrap();
    let (source, options) = png(b"abc");
    client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, options)
        .await
        .unwrap();

    assert_eq!(recorder.started().len(), 1);
    assert_eq!(recorder.requests(), vec![1]);
}

#[tokio::test]
async fn a_redirect_is_not_followed() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(
        &server,
        ResponseTemplate::new(307).insert_header("location", format!("{}/elsewhere", server.uri())),
    )
    .await;

    let (source, options) = png(b"abc");
    let error = account(&server)
        .uploads()
        .upload(source, options)
        .await
        .unwrap_err();

    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.http_status(), Some(307));
    let puts = requests(&server, "PUT").await;
    assert_eq!(puts.len(), 1);
    assert_eq!(puts[0].url.path(), STORAGE);
}

async fn refused(url: String) -> fizzy_sdk::Error {
    let server = MockServer::start().await;
    mount_create(&server, created(&url, 3, ABC_MD5)).await;
    let (source, options) = png(b"abc");
    let error = account(&server)
        .uploads()
        .upload(source, options)
        .await
        .unwrap_err();
    assert!(requests(&server, "PUT").await.is_empty());
    for rendered in [error.to_string(), format!("{error:?}")] {
        assert!(!rendered.contains("SECRETSIG"), "{rendered}");
        assert!(!rendered.contains("hunter2"), "{rendered}");
    }
    error
}

#[tokio::test]
async fn plain_http_off_this_machine_is_refused() {
    let error = refused(format!("http://storage.example.com{STORAGE}?{SIGNATURE}")).await;
    assert_eq!(error.code(), ErrorCode::Usage);
    assert!(error.to_string().contains("direct_upload.url"));
    assert!(error.to_string().contains("http://storage.example.com"));
}

#[tokio::test]
async fn a_url_with_userinfo_is_refused() {
    let error = refused(format!(
        "https://user:hunter2@storage.example.com{STORAGE}?{SIGNATURE}"
    ))
    .await;
    assert_eq!(error.code(), ErrorCode::Usage);
    assert!(error.to_string().contains("direct_upload.url"));
}

#[tokio::test]
async fn a_relative_url_is_refused() {
    let error = refused(format!("{STORAGE}?{SIGNATURE}")).await;
    assert_eq!(error.code(), ErrorCode::Usage);
}

#[tokio::test]
async fn a_create_without_its_ids_is_an_api_error_before_any_put() {
    let server = MockServer::start().await;
    let mut body = created(&storage_url(&server), 3, ABC_MD5);
    body["attachable_sgid"] = Value::Null;
    mount_create(&server, body).await;
    let (source, options) = png(b"abc");
    let error = account(&server)
        .uploads()
        .upload(source, options)
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert!(requests(&server, "PUT").await.is_empty());
}

#[tokio::test]
async fn a_create_answer_that_wont_decode_never_quotes_it() {
    let server = MockServer::start().await;
    let mut body = created(&storage_url(&server), 3, ABC_MD5);
    // A decoder quotes the value it could not read: here, the signed URL.
    body["byte_size"] = Value::String(storage_url(&server));
    Mock::given(method("POST"))
        .and(path(CREATE))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("x-request-id", "req-1")
                .set_body_json(body),
        )
        .mount(&server)
        .await;

    let (source, options) = png(b"abc");
    let error = account(&server)
        .uploads()
        .upload(source, options)
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError);
    assert_eq!(error.http_status(), Some(200));
    assert_eq!(error.request_id(), Some("req-1"));
    let mut rendered = vec![error.to_string(), format!("{error:?}")];
    let mut cause = std::error::Error::source(&error);
    while let Some(next) = cause {
        rendered.push(next.to_string());
        cause = next.source();
    }
    for text in rendered {
        assert!(!text.contains("SECRETSIG"), "{text}");
        assert!(!text.contains(STORAGE), "{text}");
    }
    assert!(requests(&server, "PUT").await.is_empty());
}

#[tokio::test]
async fn storage_refusals_carry_their_hints_and_never_the_signed_query() {
    for (status, code, hint) in [
        (403, ErrorCode::Forbidden, UPLOAD_REFUSED_HINT),
        (404, ErrorCode::NotFound, UPLOAD_EXPIRED_HINT),
        (422, ErrorCode::Validation, UPLOAD_MISMATCH_HINT),
    ] {
        let server = MockServer::start().await;
        mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
        let echo = format!(
            "<Error><Message>bad {SIGNATURE}</Message><CanonicalRequest>{STORAGE}?{SIGNATURE}</CanonicalRequest></Error>"
        );
        mount_put(
            &server,
            ResponseTemplate::new(status)
                .insert_header("content-type", "application/xml")
                .set_body_string(echo),
        )
        .await;
        let recorder = Arc::new(Recorder::default());
        let client = builder(&server).hooks(recorder.clone()).build().unwrap();

        let (source, options) = png(b"abc");
        let error = client
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .upload(source, options)
            .await
            .unwrap_err();

        assert_eq!(error.code(), code, "{status}");
        assert_eq!(error.http_status(), Some(status));
        assert_eq!(error.hint(), Some(hint), "{status}");
        for rendered in [error.to_string(), format!("{error:?}")] {
            assert!(!rendered.contains("SECRETSIG"), "{status}: {rendered}");
            assert!(!rendered.contains(STORAGE), "{status}: {rendered}");
        }
        assert_eq!(
            recorder.ended(),
            vec![None],
            "hooks saw only the create succeed"
        );
    }
}

#[tokio::test]
async fn a_one_shot_stream_is_refused_before_any_request() {
    let server = MockServer::start().await;
    let opened = Arc::new(AtomicUsize::new(0));
    let count = opened.clone();
    let source = UploadSource::stream(Some(3), move || {
        let first = count.fetch_add(1, Ordering::SeqCst) == 0;
        let pieces: Vec<Result<Bytes, std::io::Error>> = if first {
            vec![Ok(Bytes::from_static(b"abc"))]
        } else {
            Vec::new()
        };
        futures_util::stream::iter(pieces)
    });
    let error = account(&server)
        .uploads()
        .upload(source, UploadOptions::new().filename("a.png"))
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage);
    assert!(error.to_string().contains("once"), "{error}");
    assert!(server.received_requests().await.unwrap().is_empty());
}

#[tokio::test]
async fn a_stream_whose_length_is_wrong_or_missing_is_refused_before_any_request() {
    let server = MockServer::start().await;
    let abc =
        || futures_util::stream::iter(vec![Ok::<_, std::io::Error>(Bytes::from_static(b"abc"))]);
    for length in [Some(4), Some(2), None] {
        let error = account(&server)
            .uploads()
            .upload(
                UploadSource::stream(length, abc),
                UploadOptions::new().filename("a.png"),
            )
            .await
            .unwrap_err();
        assert_eq!(error.code(), ErrorCode::Usage, "{length:?}");
    }
    let error = account(&server)
        .uploads()
        .upload(UploadSource::bytes("abc"), UploadOptions::new())
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "bytes without a filename");
    assert!(server.received_requests().await.unwrap().is_empty());
}

/// A PUT answered 503 then 200, for any source.
async fn resent(source: UploadSource, options: UploadOptions, bytes: &[u8]) -> Vec<Request> {
    let server = MockServer::start().await;
    // The answer's checksum is the storage's business; the PUT sends what it says.
    mount_create(
        &server,
        created(&storage_url(&server), bytes.len() as u64, ABC_MD5),
    )
    .await;
    Mock::given(method("PUT"))
        .and(path(STORAGE))
        .respond_with(ResponseTemplate::new(503))
        .up_to_n_times(1)
        .with_priority(1)
        .mount(&server)
        .await;
    mount_put(&server, ResponseTemplate::new(200)).await;

    account(&server)
        .uploads()
        .upload(source, options)
        .await
        .unwrap();
    let puts = requests(&server, "PUT").await;
    assert_eq!(puts.len(), 2);
    for put in &puts {
        assert_eq!(put.body, bytes);
        assert_eq!(
            header(put, "content-length"),
            Some(bytes.len().to_string().as_str())
        );
        assert_bare(put);
    }
    assert_eq!(
        puts[0].headers, puts[1].headers,
        "a resend sends the same headers"
    );
    assert_eq!(puts[0].url, puts[1].url);
    puts
}

fn big() -> Vec<u8> {
    (0..200_000u32).map(|i| (i % 251) as u8).collect()
}

#[tokio::test]
async fn a_resend_sends_identical_bytes_from_every_kind_of_source() {
    let data = big();

    let progress = Arc::new(Mutex::new(Vec::new()));
    let seen = progress.clone();
    let options = UploadOptions::new()
        .filename("a.bin")
        .on_progress(move |sent, total| seen.lock().unwrap().push((sent, total)));
    resent(UploadSource::bytes(data.clone()), options, &data).await;
    let progress = progress.lock().unwrap().clone();
    let total = data.len() as u64;
    assert!(progress.iter().all(|(_, t)| *t == total));
    assert_eq!(
        progress.iter().filter(|(sent, _)| *sent == 0).count(),
        2,
        "each attempt starts at 0"
    );
    assert_eq!(progress.last(), Some(&(total, total)));

    let dir = std::env::temp_dir().join(format!("fizzy-upload-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("big.bin");
    std::fs::write(&file, &data).unwrap();
    resent(UploadSource::file(&file), UploadOptions::new(), &data).await;
    std::fs::remove_file(&file).unwrap();

    let shared = Bytes::from(data.clone());
    let opened = Arc::new(AtomicUsize::new(0));
    let count = opened.clone();
    let source = UploadSource::stream(Some(data.len() as u64), move || {
        count.fetch_add(1, Ordering::SeqCst);
        let pieces: Vec<Result<Bytes, std::io::Error>> = shared
            .chunks(7_777)
            .map(|piece| Ok(Bytes::copy_from_slice(piece)))
            .collect();
        futures_util::stream::iter(pieces)
    });
    resent(source, UploadOptions::new().filename("a.bin"), &data).await;
    assert_eq!(
        opened.load(Ordering::SeqCst),
        3,
        "hashed, then opened once per attempt"
    );
}

/// A stream whose openings yield `openings` in turn, the last one ever after.
fn openings(openings: Vec<&'static [u8]>) -> UploadSource {
    let next = Arc::new(AtomicUsize::new(0));
    UploadSource::stream(Some(openings[0].len() as u64), move || {
        let at = next.fetch_add(1, Ordering::SeqCst).min(openings.len() - 1);
        futures_util::stream::iter(vec![Ok::<_, std::io::Error>(Bytes::from_static(
            openings[at],
        ))])
    })
}

/// An upload whose PUT is answered 503, then 200; the error it ends in, and the bodies of
/// the PUTs the server took whole.
async fn changing(source: UploadSource) -> (fizzy_sdk::Error, Vec<Vec<u8>>) {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    Mock::given(method("PUT"))
        .and(path(STORAGE))
        .respond_with(ResponseTemplate::new(503))
        .up_to_n_times(1)
        .with_priority(1)
        .mount(&server)
        .await;
    mount_put(&server, ResponseTemplate::new(200)).await;
    let error = account(&server)
        .uploads()
        .upload(source, UploadOptions::new().filename("a.png"))
        .await
        .unwrap_err();
    let bodies = requests(&server, "PUT")
        .await
        .into_iter()
        .map(|put| put.body)
        .collect();
    (error, bodies)
}

#[tokio::test]
async fn a_source_that_changes_after_it_is_hashed_is_never_sent_whole() {
    for (name, later) in [
        ("same length, other bytes", b"abd" as &'static [u8]),
        ("shorter", b"ab"),
        ("longer", b"abcd"),
    ] {
        // Hashed, then the first PUT (answered 503), then the resend that changed.
        let (error, bodies) = changing(openings(vec![b"abc", b"abc", later])).await;
        assert_eq!(error.code(), ErrorCode::Usage, "{name}: {error}");
        assert!(error.to_string().contains("hashed"), "{name}: {error}");
        assert!(
            bodies.iter().all(|body| body == b"abc"),
            "{name}: the server took {bodies:?}"
        );

        // Changed from the first PUT on.
        let (error, bodies) = changing(openings(vec![b"abc", later])).await;
        assert_eq!(error.code(), ErrorCode::Usage, "{name}, first PUT: {error}");
        assert!(
            bodies.is_empty(),
            "{name}, first PUT: the server took {bodies:?}"
        );
    }
}

/// Answers the create, rewriting the file it names first: the file changes between the
/// hash and the PUT.
struct RewritesFile(std::path::PathBuf, Value);

impl wiremock::Respond for RewritesFile {
    fn respond(&self, _request: &Request) -> ResponseTemplate {
        std::fs::write(&self.0, b"xyz").unwrap();
        ResponseTemplate::new(200).set_body_json(self.1.clone())
    }
}

#[tokio::test]
async fn a_file_rewritten_after_it_is_hashed_is_never_sent_whole() {
    let server = MockServer::start().await;
    let dir = std::env::temp_dir().join(format!("fizzy-upload-rewrite-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("a.png");
    std::fs::write(&file, b"abc").unwrap();
    Mock::given(method("POST"))
        .and(path(CREATE))
        .respond_with(RewritesFile(
            file.clone(),
            created(&storage_url(&server), 3, ABC_MD5),
        ))
        .mount(&server)
        .await;
    mount_put(&server, ResponseTemplate::new(200)).await;

    let error = account(&server)
        .uploads()
        .upload(UploadSource::file(&file), UploadOptions::new())
        .await
        .unwrap_err();
    std::fs::remove_file(&file).unwrap();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(requests(&server, "PUT").await.is_empty());
}

/// A storage client that reads a body only up to its `Content-Length`, as a transport may,
/// and answers 200 without looking further.
struct StopsAtLength(Arc<Mutex<Vec<Vec<u8>>>>);

#[async_trait]
impl fizzy_sdk::HttpClient for StopsAtLength {
    async fn send(
        &self,
        _: fizzy_sdk::http::Request<Bytes>,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        unreachable!("the upload sends its PUT as a stream")
    }

    async fn send_stream(
        &self,
        request: fizzy_sdk::http::Request<fizzy_sdk::http::Body>,
        _: &RequestOptions,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        let length: usize = request.headers()["content-length"]
            .to_str()
            .unwrap()
            .parse()
            .unwrap();
        let body = request.into_body().prefix(length).await?;
        self.0.lock().unwrap().push(body.to_vec());
        Ok(fizzy_sdk::http::Response::builder()
            .status(200)
            .body(fizzy_sdk::http::Body::empty())
            .unwrap())
    }
}

#[tokio::test]
async fn a_source_that_grew_by_a_separate_piece_fails_where_the_transport_stops_at_length() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    let taken = Arc::new(Mutex::new(Vec::new()));
    let client = builder(&server)
        .storage_http_client(StopsAtLength(taken.clone()))
        .build()
        .unwrap();
    let opened = Arc::new(AtomicUsize::new(0));
    let source = UploadSource::stream(Some(3), move || {
        // Hashed as "abc"; opened for the PUT as "abc" and then, in its own piece, "d".
        let pieces: Vec<Result<Bytes, std::io::Error>> =
            if opened.fetch_add(1, Ordering::SeqCst) == 0 {
                vec![Ok(Bytes::from_static(b"abc"))]
            } else {
                vec![Ok(Bytes::from_static(b"abc")), Ok(Bytes::from_static(b"d"))]
            };
        futures_util::stream::iter(pieces)
    });
    let error = client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, UploadOptions::new().filename("a.png"))
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.to_string().contains("hashed"), "{error}");
    assert!(
        taken.lock().unwrap().is_empty(),
        "the transport took a whole body"
    );

    // The same source, unchanged, uploads through that client.
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    let taken = Arc::new(Mutex::new(Vec::new()));
    let client = builder(&server)
        .storage_http_client(StopsAtLength(taken.clone()))
        .build()
        .unwrap();
    client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(
            UploadSource::stream(Some(3), || {
                futures_util::stream::iter(vec![
                    Ok::<_, std::io::Error>(Bytes::from_static(b"ab")),
                    Ok(Bytes::from_static(b"c")),
                ])
            }),
            UploadOptions::new().filename("a.png"),
        )
        .await
        .unwrap();
    assert_eq!(*taken.lock().unwrap(), vec![b"abc".to_vec()]);
}

/// A storage server that answers as soon as a request's head arrives, before reading any of
/// its body, from `answers` in turn (the last ever after), then drains the connection. Its
/// URL, and the count of request heads it answered.
async fn answers_early(answers: Vec<u16>) -> (String, Arc<AtomicUsize>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!(
        "http://{}{STORAGE}?{SIGNATURE}",
        listener.local_addr().unwrap()
    );
    let heads = Arc::new(AtomicUsize::new(0));
    let counted = heads.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else {
                return;
            };
            let at = counted
                .fetch_add(1, Ordering::SeqCst)
                .min(answers.len() - 1);
            let status = answers[at];
            tokio::spawn(async move {
                let mut head = Vec::new();
                let mut byte = [0u8; 1];
                while !head.ends_with(b"\r\n\r\n") {
                    if socket.read(&mut byte).await.unwrap_or(0) == 0 {
                        return;
                    }
                    head.push(byte[0]);
                }
                let answer = format!(
                    "HTTP/1.1 {status} X\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
                );
                let _ = socket.write_all(answer.as_bytes()).await;
                let _ = socket.shutdown().await;
                let mut drain = [0u8; 1024];
                while socket.read(&mut drain).await.unwrap_or(0) > 0 {}
            });
        }
    });
    (url, heads)
}

/// A source hashed as "abc" and first sent as "abc"; every later opening yields "ab" at
/// once and then, a moment later, "d": the same length, other bytes, finished after a
/// storage server that answers early has answered.
fn changes_late() -> UploadSource {
    let opened = Arc::new(AtomicUsize::new(0));
    UploadSource::stream(Some(3), move || {
        let late = opened.fetch_add(1, Ordering::SeqCst) >= 2;
        futures_util::stream::unfold(0u8, move |step| async move {
            match (late, step) {
                (false, 0) => Some((Ok(Bytes::from_static(b"abc")), 1)),
                (true, 0) => Some((Ok(Bytes::from_static(b"ab")), 1)),
                (true, 1) => {
                    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
                    Some((Ok::<_, std::io::Error>(Bytes::from_static(b"d")), 2))
                }
                _ => None,
            }
        })
    })
}

#[tokio::test]
async fn a_2xx_before_the_body_is_verified_is_never_an_upload_and_never_resent() {
    let server = MockServer::start().await;
    let (url, heads) = answers_early(vec![503, 200]).await;
    mount_create(&server, created(&url, 3, ABC_MD5)).await;

    let error = account(&server)
        .uploads()
        .upload(changes_late(), UploadOptions::new().filename("a.png"))
        .await
        .unwrap_err();

    // The resend's bytes differ: whether the refusal or the early 200 surfaces first, the
    // upload fails, and the 200 is not resent.
    assert!(
        matches!(error.code(), ErrorCode::Usage | ErrorCode::ApiError),
        "{error}"
    );
    assert!(!error.is_retryable(), "{error}");
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    assert_eq!(heads.load(Ordering::SeqCst), 2, "one resend, then nothing");
}

#[tokio::test]
async fn a_2xx_answered_early_to_an_unchanged_source_is_an_api_error() {
    // An early 2xx proves nothing about the bytes: storage can't have checked them yet.
    let server = MockServer::start().await;
    let (url, heads) = answers_early(vec![200]).await;
    mount_create(&server, created(&url, 3, ABC_MD5)).await;
    let slow = UploadSource::stream(Some(3), || {
        futures_util::stream::unfold(0u8, |step| async move {
            match step {
                0 => Some((Ok(Bytes::from_static(b"ab")), 1)),
                1 => {
                    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
                    Some((Ok::<_, std::io::Error>(Bytes::from_static(b"c")), 2))
                }
                _ => None,
            }
        })
    });

    let error = account(&server)
        .uploads()
        .upload(slow, UploadOptions::new().filename("a.png"))
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::ApiError, "{error}");
    assert_eq!(error.http_status(), Some(200));
    assert!(!error.is_retryable());
    assert_eq!(heads.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn one_attempt_when_retries_are_off() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(&server, ResponseTemplate::new(503)).await;

    let client = builder(&server).max_attempts(1).build().unwrap();
    let (source, options) = png(b"abc");
    let error = client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, options)
        .await
        .unwrap_err();
    assert_eq!(error.http_status(), Some(503));
    assert_eq!(requests(&server, "PUT").await.len(), 1);
}

#[tokio::test]
async fn a_retry_after_past_the_ceiling_is_not_waited_for() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(
        &server,
        ResponseTemplate::new(429).insert_header("retry-after", "3600"),
    )
    .await;

    let (source, options) = png(b"abc");
    let error = account(&server)
        .uploads()
        .upload(source, options)
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::RateLimit);
    assert_eq!(requests(&server, "PUT").await.len(), 1);
}

#[tokio::test]
async fn an_empty_file_uploads() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 0, EMPTY_MD5)).await;
    mount_put(&server, ResponseTemplate::new(200)).await;

    let progress = Arc::new(Mutex::new(Vec::new()));
    let seen = progress.clone();
    let uploaded = account(&server)
        .uploads()
        .upload(
            UploadSource::bytes(Bytes::new()),
            UploadOptions::new()
                .filename("empty.txt")
                .on_progress(move |sent, total| seen.lock().unwrap().push((sent, total))),
        )
        .await
        .unwrap();

    let create: Value = serde_json::from_slice(&requests(&server, "POST").await[0].body).unwrap();
    assert_eq!(create["blob"]["checksum"], EMPTY_MD5);
    assert_eq!(create["blob"]["byte_size"], 0);
    assert_eq!(create["blob"]["content_type"], "text/plain");
    let put = &requests(&server, "PUT").await[0];
    assert!(put.body.is_empty());
    assert_eq!(header(put, "content-length"), Some("0"));
    assert_bare(put);
    assert_eq!(uploaded.byte_size, 0);
    assert_eq!(progress.lock().unwrap().last(), Some(&(0, 0)));
}

#[tokio::test]
async fn a_file_names_itself_and_an_unknown_extension_is_octet_stream() {
    let server = MockServer::start().await;
    let mut body = created(&storage_url(&server), 3, ABC_MD5);
    body["filename"] = Value::Null;
    body["content_type"] = Value::Null;
    mount_create(&server, body).await;
    mount_put(&server, ResponseTemplate::new(200)).await;

    let dir = std::env::temp_dir().join(format!("fizzy-upload-name-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("notes.weird");
    std::fs::write(&file, b"abc").unwrap();
    let uploaded = account(&server)
        .uploads()
        .upload(
            UploadSource::file(&file),
            UploadOptions::new().content_type(""),
        )
        .await
        .unwrap();
    std::fs::remove_file(&file).unwrap();

    let create: Value = serde_json::from_slice(&requests(&server, "POST").await[0].body).unwrap();
    assert_eq!(create["blob"]["filename"], "notes.weird");
    assert_eq!(create["blob"]["content_type"], "application/octet-stream");
    assert_eq!(create["blob"]["checksum"], ABC_MD5);
    assert_eq!(uploaded.filename, "notes.weird");
    assert_eq!(uploaded.content_type, "application/octet-stream");
}

#[test]
fn an_uploaded_file_serializes_in_snake_case() {
    let file: UploadedFile = serde_json::from_value(json!({
        "signed_id": "s", "attachable_sgid": "g", "filename": "f", "content_type": "t", "byte_size": 1
    }))
    .unwrap();
    assert_eq!(serde_json::to_value(&file).unwrap()["attachable_sgid"], "g");
}

/// What a caller-named storage client sends through, counting its requests.
#[derive(Clone)]
struct Counting(Arc<AtomicUsize>, fizzy_sdk::http::ReqwestClient);

#[async_trait]
impl fizzy_sdk::HttpClient for Counting {
    async fn send(
        &self,
        request: fizzy_sdk::http::Request<Bytes>,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        self.0.fetch_add(1, Ordering::SeqCst);
        self.1.send(request).await
    }

    async fn send_stream(
        &self,
        request: fizzy_sdk::http::Request<fizzy_sdk::http::Body>,
        options: &RequestOptions,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        self.0.fetch_add(1, Ordering::SeqCst);
        self.1.send_stream(request, options).await
    }
}

/// A storage client whose failures quote the URL they failed on.
struct Leaky;

#[async_trait]
impl fizzy_sdk::HttpClient for Leaky {
    async fn send(
        &self,
        request: fizzy_sdk::http::Request<Bytes>,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        Err(fizzy_sdk::Error::network(std::io::Error::other(format!(
            "connection reset sending to {}",
            request.uri()
        ))))
    }

    async fn send_stream(
        &self,
        request: fizzy_sdk::http::Request<fizzy_sdk::http::Body>,
        _options: &RequestOptions,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        Err(fizzy_sdk::Error::network(std::io::Error::other(format!(
            "connection reset sending to {}",
            request.uri()
        ))))
    }
}

#[tokio::test]
async fn a_named_clients_failure_names_the_origin_alone() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;

    let client = builder(&server).storage_http_client(Leaky).build().unwrap();
    let (source, options) = png(b"abc");
    let error = client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, options)
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Network);
    let mut rendered = vec![error.to_string(), format!("{error:?}")];
    let mut source = std::error::Error::source(&error);
    while let Some(cause) = source {
        rendered.push(cause.to_string());
        source = cause.source();
    }
    for text in rendered {
        assert!(!text.contains("SECRETSIG"), "{text}");
        assert!(!text.contains(STORAGE), "{text}");
    }
    assert!(
        error.to_string().contains(&server.uri())
            || error.hint().unwrap_or_default().contains(&server.uri())
    );
}

#[tokio::test]
async fn a_named_storage_client_carries_the_put_and_nothing_else() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    mount_put(&server, ResponseTemplate::new(200)).await;
    let count = Arc::new(AtomicUsize::new(0));
    let storage = Counting(count.clone(), fizzy_sdk::http::ReqwestClient::default());

    let client = builder(&server)
        .storage_http_client(storage)
        .build()
        .unwrap();
    let (source, options) = png(b"abc");
    client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, options)
        .await
        .unwrap();
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert_bare(&requests(&server, "PUT").await[0]);
}
