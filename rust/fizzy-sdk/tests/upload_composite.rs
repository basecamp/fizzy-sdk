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

/// A stream whose openings yield `openings` in turn, the last one ever after, and the count
/// of its openings.
fn openings(openings: Vec<&'static [u8]>) -> (UploadSource, Arc<AtomicUsize>) {
    let next = Arc::new(AtomicUsize::new(0));
    let opened = next.clone();
    let source = UploadSource::stream(Some(openings[0].len() as u64), move || {
        let at = next.fetch_add(1, Ordering::SeqCst).min(openings.len() - 1);
        futures_util::stream::iter(vec![Ok::<_, std::io::Error>(Bytes::from_static(
            openings[at],
        ))])
    });
    (source, opened)
}

/// Storage that checks the bytes it is sent, as Disk and S3 do against what the create
/// signed: 204 for "abc" under its `Content-MD5`, 422 for anything else.
struct ChecksBytes;

impl wiremock::Respond for ChecksBytes {
    fn respond(&self, request: &Request) -> ResponseTemplate {
        let named = header(request, "content-md5") == Some(ABC_MD5) && request.body == b"abc";
        ResponseTemplate::new(if named { 204 } else { 422 })
    }
}

/// An upload to storage that checks its bytes; its outcome and the bodies the server took.
async fn to_checking_storage(
    source: UploadSource,
) -> (Result<UploadedFile, fizzy_sdk::Error>, Vec<Vec<u8>>) {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    Mock::given(method("PUT"))
        .and(path(STORAGE))
        .respond_with(ChecksBytes)
        .mount(&server)
        .await;
    let outcome = account(&server)
        .uploads()
        .upload(source, UploadOptions::new().filename("a.png"))
        .await;
    let bodies = requests(&server, "PUT")
        .await
        .into_iter()
        .map(|put| put.body)
        .collect();
    (outcome, bodies)
}

#[tokio::test]
async fn a_source_with_other_bytes_is_refused_by_storage_and_not_resent() {
    // Hashed as "abc", sent as "abd": the storage service refuses it, and the 422 is final.
    let (source, opened) = openings(vec![b"abc", b"abd"]);
    let (outcome, bodies) = to_checking_storage(source).await;
    let error = outcome.unwrap_err();
    assert_eq!(error.code(), ErrorCode::Validation, "{error}");
    assert_eq!(error.http_status(), Some(422));
    assert_eq!(error.hint(), Some(UPLOAD_MISMATCH_HINT));
    assert_eq!(bodies, vec![b"abd".to_vec()], "exactly one PUT");
    assert_eq!(opened.load(Ordering::SeqCst), 2, "hashed, then one attempt");
}

#[tokio::test]
async fn a_source_shorter_than_it_was_hashed_is_a_usage_error_and_not_resent() {
    let (source, opened) = openings(vec![b"abc", b"ab"]);
    let (outcome, bodies) = to_checking_storage(source).await;
    let error = outcome.unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.to_string().contains("hashed"), "{error}");
    assert!(!error.is_retryable());
    assert!(bodies.is_empty(), "the server took {bodies:?}");
    assert_eq!(opened.load(Ordering::SeqCst), 2, "hashed, then one attempt");
}

#[tokio::test]
async fn a_source_longer_than_it_was_hashed_sends_exactly_its_hashed_size() {
    let (source, _) = openings(vec![b"abc", b"abcd"]);
    let (outcome, bodies) = to_checking_storage(source).await;
    outcome.unwrap();
    assert_eq!(bodies, vec![b"abc".to_vec()]);
}

#[tokio::test]
async fn a_source_that_fails_to_read_is_a_usage_error_and_not_resent() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    // Resendable, so only the source's failure keeps the upload from being sent again.
    mount_put(&server, ResponseTemplate::new(503)).await;
    let opened = Arc::new(AtomicUsize::new(0));
    let count = opened.clone();
    let source = UploadSource::stream(Some(3), move || {
        // Hashed as "abc"; for the PUT, "ab" and then a read that fails (after the first
        // piece, which the pre-create probe of the second opening reads).
        let pieces: Vec<Result<Bytes, std::io::Error>> =
            if count.fetch_add(1, Ordering::SeqCst) == 0 {
                vec![Ok(Bytes::from_static(b"abc"))]
            } else {
                vec![
                    Ok(Bytes::from_static(b"ab")),
                    Err(std::io::Error::other("the disk went away")),
                ]
            };
        futures_util::stream::iter(pieces)
    });
    let error = account(&server)
        .uploads()
        .upload(source, UploadOptions::new().filename("a.png"))
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Usage, "{error}");
    assert!(error.to_string().contains("could not be read"), "{error}");
    assert!(error.to_string().contains("the disk went away"), "{error}");
    assert!(!error.is_retryable());
    assert_eq!(opened.load(Ordering::SeqCst), 2, "hashed, then one attempt");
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
async fn a_file_rewritten_after_it_is_hashed_is_refused_by_storage_and_not_resent() {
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
    Mock::given(method("PUT"))
        .and(path(STORAGE))
        .respond_with(ChecksBytes)
        .mount(&server)
        .await;

    let error = account(&server)
        .uploads()
        .upload(UploadSource::file(&file), UploadOptions::new())
        .await
        .unwrap_err();
    std::fs::remove_file(&file).unwrap();
    assert_eq!(error.code(), ErrorCode::Validation, "{error}");
    assert_eq!(error.hint(), Some(UPLOAD_MISMATCH_HINT));
    let puts = requests(&server, "PUT").await;
    assert_eq!(puts.len(), 1, "never resent");
    assert_eq!(puts[0].body, b"xyz");
}

/// A storage client that reads a body only up to its `Content-Length`, as a transport may,
/// and answers 204 without looking further.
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
            .status(204)
            .body(fizzy_sdk::http::Body::empty())
            .unwrap())
    }
}

#[tokio::test]
async fn a_source_that_grew_by_a_separate_piece_sends_its_hashed_size_where_the_transport_stops_at_length()
 {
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
    client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, UploadOptions::new().filename("a.png"))
        .await
        .unwrap();
    assert_eq!(*taken.lock().unwrap(), vec![b"abc".to_vec()]);
}

/// A storage client that reads a body through its end, as a transport that streams until
/// EOF does, keeping every byte it is handed, and refuses (400) a body that ran past its
/// `Content-Length`. Unlike [`StopsAtLength`], it would see a byte the SDK let through
/// past the hashed size.
struct ReadsToEof(Arc<Mutex<Vec<Vec<u8>>>>);

#[async_trait]
impl fizzy_sdk::HttpClient for ReadsToEof {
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
        let mut body = request.into_body();
        let mut seen = Vec::new();
        while let Some(chunk) = body.chunk().await? {
            seen.extend_from_slice(&chunk);
        }
        let status = if seen.len() > length { 400 } else { 204 };
        self.0.lock().unwrap().push(seen);
        Ok(fizzy_sdk::http::Response::builder()
            .status(status)
            .body(fizzy_sdk::http::Body::empty())
            .unwrap())
    }
}

#[tokio::test]
async fn a_source_that_grew_hands_a_transport_reading_to_eof_no_byte_past_its_hashed_size() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 3, ABC_MD5)).await;
    let taken = Arc::new(Mutex::new(Vec::new()));
    let client = builder(&server)
        .storage_http_client(ReadsToEof(taken.clone()))
        .build()
        .unwrap();
    let opened = Arc::new(AtomicUsize::new(0));
    let source = UploadSource::stream(Some(3), move || {
        // Hashed as "abc"; opened for the PUT as "ab", then "cd" (past the size within a
        // piece), then "e" in a piece of its own.
        let pieces: Vec<Result<Bytes, std::io::Error>> =
            if opened.fetch_add(1, Ordering::SeqCst) == 0 {
                vec![Ok(Bytes::from_static(b"abc"))]
            } else {
                vec![
                    Ok(Bytes::from_static(b"ab")),
                    Ok(Bytes::from_static(b"cd")),
                    Ok(Bytes::from_static(b"e")),
                ]
            };
        futures_util::stream::iter(pieces)
    });
    client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(source, UploadOptions::new().filename("a.png"))
        .await
        .unwrap();
    assert_eq!(*taken.lock().unwrap(), vec![b"abc".to_vec()]);
}

#[tokio::test]
async fn an_empty_file_uploads_through_a_transport_that_never_reads_its_body() {
    let server = MockServer::start().await;
    mount_create(&server, created(&storage_url(&server), 0, EMPTY_MD5)).await;
    let taken = Arc::new(Mutex::new(Vec::new()));
    let client = builder(&server)
        .storage_http_client(StopsAtLength(taken.clone()))
        .build()
        .unwrap();
    let uploaded = client
        .for_account(ACCOUNT)
        .unwrap()
        .uploads()
        .upload(
            UploadSource::bytes(Bytes::new()),
            UploadOptions::new().filename("empty.txt"),
        )
        .await
        .unwrap();
    assert_eq!(uploaded.byte_size, 0);
    assert_eq!(*taken.lock().unwrap(), vec![Vec::<u8>::new()]);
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
    mount_put(&server, ResponseTemplate::new(204)).await;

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

/// A storage client standing in for a LAN host: it records the URL each PUT was addressed
/// to, then sends it to the mock server, since `storage.dev.test` resolves nowhere.
struct Routed {
    seen: Arc<Mutex<Vec<String>>>,
    to: String,
    inner: fizzy_sdk::http::ReqwestClient,
}

impl Routed {
    fn rerouted<B>(&self, mut request: fizzy_sdk::http::Request<B>) -> fizzy_sdk::http::Request<B> {
        let addressed = request.uri().to_string();
        self.seen.lock().unwrap().push(addressed.clone());
        let routed = addressed.replacen("http://storage.dev.test", &self.to, 1);
        *request.uri_mut() = routed.parse().unwrap();
        request
    }
}

#[async_trait]
impl fizzy_sdk::HttpClient for Routed {
    async fn send(
        &self,
        request: fizzy_sdk::http::Request<Bytes>,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        self.inner.send(self.rerouted(request)).await
    }

    async fn send_stream(
        &self,
        request: fizzy_sdk::http::Request<fizzy_sdk::http::Body>,
        options: &RequestOptions,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        self.inner
            .send_stream(self.rerouted(request), options)
            .await
    }
}

#[tokio::test]
async fn a_development_host_may_take_the_put_over_plain_http_and_no_other_host_may() {
    for (host, accepted) in [("storage.dev.test", true), ("other.dev.test", false)] {
        let server = MockServer::start().await;
        let url = format!("http://{host}{STORAGE}?{SIGNATURE}");
        mount_create(&server, created(&url, 3, ABC_MD5)).await;
        mount_put(&server, ResponseTemplate::new(200)).await;
        let seen = Arc::new(Mutex::new(Vec::new()));
        let storage = Routed {
            seen: seen.clone(),
            to: server.uri(),
            inner: fizzy_sdk::http::ReqwestClient::default(),
        };
        let client = builder(&server)
            .development_http_hosts(["Storage.Dev.Test"])
            .storage_http_client(storage)
            .build()
            .unwrap();
        let (source, options) = png(b"abc");
        let result = client
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .upload(source, options)
            .await;
        if accepted {
            assert_eq!(result.unwrap().signed_id, "signed-123");
            assert_eq!(*seen.lock().unwrap(), vec![url]);
            assert_eq!(requests(&server, "PUT").await.len(), 1);
        } else {
            let error = result.unwrap_err();
            assert_eq!(error.code(), ErrorCode::Usage);
            assert!(error.to_string().contains("direct_upload.url"), "{error}");
            assert!(
                error.to_string().contains("http://other.dev.test"),
                "{error}"
            );
            assert!(!error.to_string().contains("SECRETSIG"), "{error}");
            assert!(seen.lock().unwrap().is_empty());
            assert!(requests(&server, "PUT").await.is_empty());
        }
    }
}
