//! The storage hop's bounds (`UploadsService::upload`'s PUT): bounded wherever no bytes
//! move, never as a whole. These run on real sockets against the client the SDK builds by
//! default, unless a test says it names its own, with the stall bound shortened through the
//! private `__conformance` seam.

#![cfg(all(feature = "reqwest", feature = "__conformance"))]
#![allow(clippy::unwrap_used, clippy::expect_used, missing_docs)]

mod support;

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use fizzy_sdk::http::ReqwestClient;
use fizzy_sdk::uploads::{UploadOptions, UploadSource};
use fizzy_sdk::{ClientBuilder, Error, ErrorCode};
use serde_json::json;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpSocket, TcpStream};
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::{ACCOUNT, builder};

const CREATE: &str = "/999/rails/active_storage/direct_uploads";
/// The signed query: a credential, so never rendered.
const SIGNATURE: &str = "X-Amz-Signature=SECRETSIG";
const STALL: Duration = Duration::from_millis(300);

/// The API answering the create with a direct upload to `url`. Nothing here checks the
/// bytes against the checksum, so it is a fixed one.
async fn api(url: &str, byte_size: usize) -> MockServer {
    let server = MockServer::start().await;
    let checksum = "1B2M2Y8AsgTpgAmY7PhCfg==";
    Mock::given(method("POST"))
        .and(path(CREATE))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "id": "blob-1",
            "key": "blob-key",
            "filename": "a.bin",
            "content_type": "application/octet-stream",
            "byte_size": byte_size,
            "checksum": checksum,
            "direct_upload": {
                "url": url,
                "headers": { "Content-Type": "application/octet-stream", "Content-MD5": checksum },
            },
            "signed_id": "signed-123",
            "attachable_sgid": "sgid-456",
        })))
        .mount(&server)
        .await;
    server
}

/// The upload, given ten seconds: far past every bound these tests set, so a PUT the
/// SDK leaves unbounded fails the test rather than hanging it.
async fn upload(client: ClientBuilder, source: UploadSource) -> Result<(), Error> {
    bounded(Box::pin(
        client
            .build()
            .unwrap()
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .upload(source, UploadOptions::new().filename("a.bin")),
    ))
    .await
    .map(|_| ())
}

async fn bounded<T>(upload: impl std::future::Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(10), upload)
        .await
        .expect("the upload hung")
}

/// A storage service on loopback: `serve` gets each connection, numbered from zero.
/// Connections it holds stay open until the test ends.
async fn storage<F, Fut>(serve: F) -> (String, Arc<Mutex<Vec<TcpStream>>>)
where
    F: Fn(usize, TcpStream) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = Option<TcpStream>> + Send + 'static,
{
    storage_on(TcpListener::bind("127.0.0.1:0").await.unwrap(), serve)
}

fn storage_on<F, Fut>(listener: TcpListener, serve: F) -> (String, Arc<Mutex<Vec<TcpStream>>>)
where
    F: Fn(usize, TcpStream) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = Option<TcpStream>> + Send + 'static,
{
    let url = format!(
        "http://{}/storage/blob-key?{SIGNATURE}",
        listener.local_addr().unwrap()
    );
    let held = Arc::new(Mutex::new(Vec::new()));
    let kept = held.clone();
    let serve = Arc::new(serve);
    tokio::spawn(async move {
        let mut count = 0;
        while let Ok((socket, _)) = listener.accept().await {
            let serve = serve.clone();
            let kept = kept.clone();
            let index = count;
            count += 1;
            tokio::spawn(async move {
                if let Some(socket) = serve(index, socket).await {
                    kept.lock().unwrap().push(socket);
                }
            });
        }
    });
    (url, held)
}

/// Reads a request's head; answers its `Content-Length` and whatever of the body came
/// with it.
async fn read_head(socket: &mut TcpStream) -> (String, usize, usize) {
    let mut head = Vec::new();
    let mut buffer = [0u8; 4096];
    loop {
        let read = socket.read(&mut buffer).await.unwrap();
        assert!(read > 0, "the connection closed before its head");
        head.extend_from_slice(&buffer[..read]);
        if let Some(end) = head.windows(4).position(|window| window == b"\r\n\r\n") {
            let text = String::from_utf8_lossy(&head[..end]).to_string();
            let length = text
                .lines()
                .find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    name.eq_ignore_ascii_case("content-length")
                        .then(|| value.trim().parse().unwrap())
                })
                .unwrap_or(0);
            return (text, length, head.len() - end - 4);
        }
    }
}

/// Reads the whole request, then never answers.
async fn takes_and_never_answers(mut socket: TcpStream) -> TcpStream {
    let (_, length, mut read) = read_head(&mut socket).await;
    let mut buffer = vec![0u8; 64 * 1024];
    while read < length {
        read += socket.read(&mut buffer).await.unwrap();
    }
    socket
}

async fn answers_204(mut socket: TcpStream) {
    let (_, length, mut read) = read_head(&mut socket).await;
    let mut buffer = vec![0u8; 64 * 1024];
    while read < length {
        read += socket.read(&mut buffer).await.unwrap();
    }
    socket
        .write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
        .await
        .unwrap();
}

fn assert_stalled(error: &Error, phase: &str) {
    assert_eq!(error.code(), ErrorCode::Network, "{error:?}");
    assert!(error.is_timeout(), "{error:?}");
    assert!(error.is_retryable(), "{error:?}");
    let hint = error.hint().unwrap();
    assert!(hint.contains(phase), "{hint}");
    assert!(hint.contains("stalled: no bytes moved"), "{hint}");
    assert!(!format!("{error:?}").contains("SECRETSIG"), "{error:?}");
    assert!(!format!("{error:?}").contains("blob-key"), "{error:?}");
}

#[tokio::test]
async fn a_storage_service_that_takes_the_file_and_never_answers_fails_the_put_as_a_network_timeout()
 {
    let (url, held) =
        storage(|_, socket| async move { Some(takes_and_never_answers(socket).await) }).await;
    let server = api(&url, 3).await;
    let started = Instant::now();
    let error = upload(
        builder(&server)
            .max_attempts(1)
            .storage_stall_timeout_for_conformance(STALL),
        UploadSource::bytes(&b"abc"[..]),
    )
    .await
    .unwrap_err();
    assert_stalled(&error, "waiting for the storage service to answer");
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );
    let mut socket = held.lock().unwrap().pop().expect("the PUT reached storage");
    // The attempt's connection is dropped with it, not left open to the black hole.
    let mut buffer = [0u8; 16];
    let closed = tokio::time::timeout(Duration::from_secs(2), socket.read(&mut buffer))
        .await
        .expect("the stalled attempt's connection was left open");
    assert!(matches!(closed, Ok(0) | Err(_)), "{closed:?}");
    assert!(held.lock().unwrap().is_empty(), "the PUT was sent once");
}

#[tokio::test]
async fn a_put_the_storage_service_never_answers_is_resent() {
    let (url, held) = storage(|index, socket| async move {
        if index == 0 {
            Some(takes_and_never_answers(socket).await)
        } else {
            answers_204(socket).await;
            None
        }
    })
    .await;
    let server = api(&url, 3).await;
    let started = Instant::now();
    upload(
        builder(&server)
            .max_attempts(2)
            .storage_stall_timeout_for_conformance(STALL),
        UploadSource::bytes(&b"abc"[..]),
    )
    .await
    .unwrap();
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );
    assert_eq!(held.lock().unwrap().len(), 1, "the first PUT was held");
}

#[tokio::test]
async fn a_storage_service_that_stops_taking_the_file_fails_the_put_while_sending() {
    // Never reads past the head, so the body fills the socket buffers and the transport
    // stops asking for more: far more than loopback buffers hold.
    let (url, _held) = storage(|_, mut socket| async move {
        read_head(&mut socket).await;
        Some(socket)
    })
    .await;
    let size = 32 << 20;
    let server = api(&url, size).await;
    let started = Instant::now();
    let error = upload(
        builder(&server)
            .max_attempts(1)
            .storage_stall_timeout_for_conformance(STALL),
        UploadSource::bytes(vec![7u8; size]),
    )
    .await
    .unwrap_err();
    assert_stalled(&error, "sending the file");
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );
}

#[tokio::test]
async fn a_slow_upload_that_keeps_moving_outlasts_the_stall_bound_and_the_api_timeout() {
    // A bounded receive window makes the server's pace the transport's: it reads up to
    // 256 KiB every 25 ms, three seconds and more in all, past three times the API timeout
    // (which once capped the PUT as a whole) and twice the stall bound. The pace is kept
    // well above what the client's send buffer holds per second: Linux autotunes that
    // buffer to megabytes on loopback and wakes a blocked writer only once a good part of
    // it drains, so a slower reader starves the transport of room for longer than the
    // bound, and what is still buffered once the last piece is handed over must drain
    // inside it (measured: under half a second on macOS and Linux).
    let socket = TcpSocket::new_v4().unwrap();
    socket.set_recv_buffer_size(256 * 1024).unwrap();
    socket.bind("127.0.0.1:0".parse().unwrap()).unwrap();
    let listener = socket.listen(8).unwrap();
    let (url, _held) = storage_on(listener, |_, mut socket| async move {
        let (_, length, mut read) = read_head(&mut socket).await;
        let mut buffer = vec![0u8; 256 * 1024];
        while read < length {
            read += socket.read(&mut buffer).await.unwrap();
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        socket
            .write_all(b"HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
            .await
            .unwrap();
        Some(socket)
    });
    let size = 32 << 20;
    let server = api(&url, size).await;
    let started = Instant::now();
    let sent = Arc::new(Mutex::new(0u64));
    let progress = sent.clone();
    bounded(Box::pin(
        builder(&server)
            .timeout(Duration::from_secs(1))
            .max_attempts(1)
            .storage_stall_timeout_for_conformance(Duration::from_millis(1500))
            .build()
            .unwrap()
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .upload(
                UploadSource::bytes(vec![7u8; size]),
                UploadOptions::new()
                    .filename("a.bin")
                    .on_progress(move |done, _| *progress.lock().unwrap() = done),
            ),
    ))
    .await
    .unwrap();
    let took = started.elapsed();
    assert!(
        took > Duration::from_secs(3),
        "the transfer took only {took:?}"
    );
    assert_eq!(*sent.lock().unwrap(), size as u64);
}

#[tokio::test]
async fn a_caller_stream_that_yields_the_whole_file_at_once_is_sent_in_pieces() {
    // The same steady reader as above, the file handed over as one 32 MiB chunk: sent as
    // one frame, the transport would take it whole and the SDK wait for the answer while
    // it still drained, three seconds and more against a stall bound of one and a half.
    let socket = TcpSocket::new_v4().unwrap();
    socket.set_recv_buffer_size(256 * 1024).unwrap();
    socket.bind("127.0.0.1:0".parse().unwrap()).unwrap();
    let listener = socket.listen(8).unwrap();
    let (url, _held) = storage_on(listener, |_, mut socket| async move {
        let (_, length, mut read) = read_head(&mut socket).await;
        let mut buffer = vec![0u8; 256 * 1024];
        while read < length {
            read += socket.read(&mut buffer).await.unwrap();
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
        socket
            .write_all(b"HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n")
            .await
            .unwrap();
        Some(socket)
    });
    let size = 32 << 20;
    let server = api(&url, size).await;
    let whole = Bytes::from(vec![7u8; size]);
    let source = UploadSource::stream(Some(size as u64), move || {
        futures_util::stream::iter([Ok::<_, std::io::Error>(whole.clone())])
    });
    let started = Instant::now();
    upload(
        builder(&server)
            .max_attempts(1)
            .storage_stall_timeout_for_conformance(Duration::from_millis(1500)),
        source,
    )
    .await
    .unwrap();
    let took = started.elapsed();
    assert!(
        took > Duration::from_secs(3),
        "the transfer took only {took:?}"
    );
}

#[tokio::test]
async fn time_spent_reading_a_slow_source_is_not_a_stall() {
    let (url, _held) = storage(|_, socket| async move {
        answers_204(socket).await;
        None
    })
    .await;
    let server = api(&url, 3).await;
    let source = UploadSource::stream(Some(3), || {
        futures_util::stream::unfold(0u8, |piece| async move {
            if piece == 3 {
                return None;
            }
            tokio::time::sleep(Duration::from_millis(400)).await;
            Some((
                Ok::<_, std::io::Error>(Bytes::from(vec![b'a' + piece])),
                piece + 1,
            ))
        })
    });
    upload(
        builder(&server)
            .max_attempts(1)
            .storage_stall_timeout_for_conformance(Duration::from_millis(200)),
        source,
    )
    .await
    .unwrap();
}

#[tokio::test]
async fn a_proxy_that_never_answers_the_connect_fails_the_put_while_connecting() {
    // A named client with an explicit proxy, which reqwest applies to every host, loopback
    // or not; the target is HTTPS on a name nothing resolves, so the client has only the
    // proxy's CONNECT to go through. The client has no timeout of its own: the upload's
    // watchdog is what ends it.
    let connects = Arc::new(Mutex::new(Vec::new()));
    let seen = connects.clone();
    let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy_url = format!("http://{}", proxy.local_addr().unwrap());
    tokio::spawn(async move {
        let mut held = Vec::new();
        while let Ok((mut socket, _)) = proxy.accept().await {
            let (request, _, _) = read_head(&mut socket).await;
            seen.lock().unwrap().push(request);
            held.push(socket);
        }
    });
    let server = api(
        &format!("https://storage.example.test/storage/blob-key?{SIGNATURE}"),
        3,
    )
    .await;
    let named = ReqwestClient::from_builder(
        reqwest::Client::builder().proxy(reqwest::Proxy::https(&proxy_url).unwrap()),
    )
    .unwrap();
    let started = Instant::now();
    let error = upload(
        builder(&server)
            .max_attempts(1)
            .storage_http_client(named)
            .storage_stall_timeout_for_conformance(STALL),
        UploadSource::bytes(&b"abc"[..]),
    )
    .await
    .unwrap_err();
    assert_stalled(&error, "connecting to the storage service");
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "{:?}",
        started.elapsed()
    );
    let connects = connects.lock().unwrap();
    assert_eq!(connects.len(), 1, "{connects:?}");
    assert!(
        connects[0].starts_with("CONNECT storage.example.test:443 "),
        "{connects:?}"
    );
}
