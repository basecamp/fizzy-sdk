//! The download's hop-2 bounds (`UploadsService::download`): bounded wherever no bytes
//! move, never as a whole, and a body dropped mid-read hangs up. Real sockets against the
//! client the SDK builds by default, with the stall bound shortened through the private
//! `__conformance` seam.

#![cfg(all(feature = "reqwest", feature = "__conformance"))]
#![allow(clippy::unwrap_used, clippy::expect_used, missing_docs)]

mod support;

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fizzy_sdk::{Error, ErrorCode};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::oneshot;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::{ACCOUNT, builder};

const BLOB: &str = "/999/rails/active_storage/blobs/redirect/abc/report.pdf";
const STALL: Duration = Duration::from_millis(150);

/// A storage service on loopback: `serve` gets each connection after its request head
/// is read, and holds it as long as it likes. Answers the signed URL and a count of
/// connections.
async fn storage<F, Fut>(serve: F) -> (String, Arc<AtomicUsize>)
where
    F: Fn(TcpStream) -> Fut + Send + Sync + 'static,
    Fut: std::future::Future<Output = ()> + Send + 'static,
{
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!(
        "http://{}/storage/k?sig=SECRET123",
        listener.local_addr().unwrap()
    );
    let count = Arc::new(AtomicUsize::new(0));
    let counted = count.clone();
    let serve = Arc::new(serve);
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            counted.fetch_add(1, Ordering::SeqCst);
            let serve = serve.clone();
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
                serve(socket).await;
            });
        }
    });
    (url, count)
}

async fn api(location: &str) -> MockServer {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path(BLOB))
        .respond_with(ResponseTemplate::new(302).insert_header("Location", location))
        .mount(&server)
        .await;
    server
}

async fn start(server: &MockServer) -> Result<fizzy_sdk::uploads::DownloadResult, Error> {
    tokio::time::timeout(
        Duration::from_secs(10),
        builder(server)
            .storage_stall_timeout_for_conformance(STALL)
            .build()
            .unwrap()
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .download(BLOB),
    )
    .await
    .expect("the download hung")
}

fn assert_stalled(error: &Error, phase: &str) {
    assert_eq!(error.code(), ErrorCode::Network, "{error:?}");
    assert!(error.is_timeout(), "{error:?}");
    assert!(error.is_retryable(), "{error:?}");
    let hint = error.hint().unwrap();
    assert!(hint.contains(phase), "{hint}");
    let shown = format!("{error} {error:?}");
    assert!(!shown.contains("SECRET123"), "{shown}");
    assert!(!shown.contains("/storage"), "{shown}");
}

const PARTIAL: &[u8] =
    b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 20\r\n\r\npartial";

#[tokio::test]
async fn a_body_that_stops_moving_fails_its_read_but_time_between_reads_is_not_counted() {
    let (url, _) = storage(|mut socket| async move {
        socket.write_all(PARTIAL).await.unwrap();
        tokio::time::sleep(Duration::from_secs(30)).await;
        drop(socket);
    })
    .await;
    let server = api(&url).await;
    let mut file = start(&server).await.unwrap();
    assert_eq!(file.content_length, Some(20));
    // The caller pausing three stall bounds before it reads costs nothing.
    tokio::time::sleep(STALL * 3).await;
    let chunk = tokio::time::timeout(Duration::from_secs(5), file.body.chunk())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(&chunk[..], b"partial");
    let error = tokio::time::timeout(Duration::from_secs(5), file.body.chunk())
        .await
        .expect("the stalled read hung")
        .unwrap_err();
    assert_stalled(&error, "reading the file from the storage service");
    assert!(file.body.chunk().await.unwrap().is_none());
}

#[tokio::test]
async fn a_storage_service_that_never_answers_fails_the_call_and_is_not_resent() {
    let (url, count) = storage(|socket| async move {
        tokio::time::sleep(Duration::from_secs(30)).await;
        drop(socket);
    })
    .await;
    let server = api(&url).await;
    let error = start(&server).await.unwrap_err();
    assert_stalled(&error, "waiting for the storage service to answer");
    assert_eq!(count.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn dropping_the_body_mid_read_hangs_up() {
    let (closed_tx, closed_rx) = oneshot::channel::<()>();
    let closed_tx = Arc::new(Mutex::new(Some(closed_tx)));
    let (url, _) = storage(move |mut socket| {
        let closed_tx = closed_tx.clone();
        async move {
            socket.write_all(PARTIAL).await.unwrap();
            let mut buffer = [0u8; 64];
            // Read until the client hangs up.
            while socket.read(&mut buffer).await.unwrap_or(0) > 0 {}
            if let Some(closed) = closed_tx.lock().unwrap().take() {
                let _ = closed.send(());
            }
        }
    })
    .await;
    let server = api(&url).await;
    let mut file = start(&server).await.unwrap();
    assert_eq!(&file.body.chunk().await.unwrap().unwrap()[..], b"partial");
    drop(file);
    tokio::time::timeout(Duration::from_secs(5), closed_rx)
        .await
        .expect("the storage connection stayed open after the body was dropped")
        .unwrap();
}

/// A read that stalls ends the transfer there: the connection is let go though the caller still
/// holds the result, not kept open behind a body that answers only EOF from then on.
#[tokio::test]
async fn a_stalled_read_hangs_up_while_the_result_is_still_held() {
    let (closed_tx, closed_rx) = oneshot::channel::<()>();
    let closed_tx = Arc::new(Mutex::new(Some(closed_tx)));
    let (url, _) = storage(move |mut socket| {
        let closed_tx = closed_tx.clone();
        async move {
            socket.write_all(PARTIAL).await.unwrap();
            let mut buffer = [0u8; 64];
            // Read until the client hangs up.
            while socket.read(&mut buffer).await.unwrap_or(0) > 0 {}
            if let Some(closed) = closed_tx.lock().unwrap().take() {
                let _ = closed.send(());
            }
        }
    })
    .await;
    let server = api(&url).await;
    let mut file = start(&server).await.unwrap();
    assert_eq!(&file.body.chunk().await.unwrap().unwrap()[..], b"partial");
    let error = tokio::time::timeout(Duration::from_secs(5), file.body.chunk())
        .await
        .expect("the stalled read hung")
        .unwrap_err();
    assert_stalled(&error, "reading the file from the storage service");
    tokio::time::timeout(Duration::from_secs(5), closed_rx)
        .await
        .expect("the storage connection stayed open after the stall ended the transfer")
        .unwrap();
    assert!(file.body.chunk().await.unwrap().is_none());
    drop(file);
}

/// A read the caller gives up on (dropped by a timeout or a `select!`) stops the stall clock:
/// a pause past the bound before the next read costs nothing, so a read that gets its bytes
/// soon after it starts succeeds.
#[tokio::test]
async fn a_read_dropped_unfinished_stops_the_stall_clock() {
    let (go_tx, go_rx) = oneshot::channel::<()>();
    let go_rx = Arc::new(Mutex::new(Some(go_rx)));
    let (url, _) = storage(move |mut socket| {
        let go_rx = go_rx.clone();
        async move {
            socket
                .write_all(
                    b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 7\r\n\r\n",
                )
                .await
                .unwrap();
            let go = go_rx.lock().unwrap().take();
            if let Some(go) = go {
                let _ = go.await;
            }
            socket.write_all(b"partial").await.unwrap();
            tokio::time::sleep(Duration::from_secs(30)).await;
            drop(socket);
        }
    })
    .await;
    let server = api(&url).await;
    let mut file = start(&server).await.unwrap();
    // A read that finds nothing ready, dropped before the bound.
    assert!(
        tokio::time::timeout(STALL / 5, file.body.chunk())
            .await
            .is_err()
    );
    // The caller then pauses past the bound.
    tokio::time::sleep(STALL * 2).await;
    // The next read gets its bytes shortly after it starts.
    tokio::spawn(async move {
        tokio::time::sleep(STALL / 5).await;
        let _ = go_tx.send(());
    });
    let chunk = tokio::time::timeout(Duration::from_secs(5), file.body.chunk())
        .await
        .expect("the read hung")
        .expect("a read that got bytes within the bound reported a stall")
        .unwrap();
    assert_eq!(&chunk[..], b"partial");
}

/// Reads given up on one after another still add up: a caller that wraps each read in a
/// timeout shorter than the bound hears of a body that never moves.
#[tokio::test]
async fn reads_dropped_one_after_another_still_add_up_to_the_bound() {
    let (url, _) = storage(|mut socket| async move {
        socket
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 7\r\n\r\n")
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_secs(30)).await;
        drop(socket);
    })
    .await;
    let server = api(&url).await;
    let mut file = start(&server).await.unwrap();
    let error = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let Ok(read) = tokio::time::timeout(STALL / 3, file.body.chunk()).await {
                break read.unwrap_err();
            }
        }
    })
    .await
    .expect("reads dropped one after another never added up to a stall");
    assert_stalled(&error, "reading the file from the storage service");
}
