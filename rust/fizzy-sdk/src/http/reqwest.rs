use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::stream;
use reqwest::redirect::Policy;

use crate::client::DEFAULT_TIMEOUT;
use crate::error::Error;
use crate::http::{Body, HttpClient, Request, Response};
use crate::request_options::RequestOptions;
use crate::uploads::STORAGE_CONNECT_TIMEOUT;

/// The [`HttpClient`] the SDK ships, over [`reqwest`] with rustls and HTTP/2. This is what a
/// client gets when nothing else is supplied.
///
/// It never follows a redirect, whatever it was built from: the SDK does that itself.
#[derive(Debug, Clone)]
pub struct ReqwestClient {
    http: reqwest::Client,
}

impl ReqwestClient {
    /// A client that gives an answer `timeout` to arrive.
    pub fn with_timeout(timeout: Duration) -> Result<ReqwestClient, Error> {
        ReqwestClient::from_builder(reqwest::Client::builder().timeout(timeout))
    }

    /// The shipped client an upload's storage PUT goes out on: no whole-request timeout
    /// and no read timeout (reqwest's `read_timeout` runs from dispatch until the answer
    /// and is never reset by the body going out, so it would cap a slow upload too), only a
    /// connect bound. Every other phase is bounded by the upload's own watchdog
    /// (`crate::uploads`).
    pub(crate) fn storage() -> Result<ReqwestClient, Error> {
        ReqwestClient::from_builder(storage_builder(STORAGE_CONNECT_TIMEOUT))
    }

    /// A client built from settings of the caller's own — a proxy, a root certificate, a set
    /// of default headers. Whatever redirect policy the builder carries is replaced with
    /// none, since following one here would hide it from the SDK.
    pub fn from_builder(builder: reqwest::ClientBuilder) -> Result<ReqwestClient, Error> {
        let http = builder
            .redirect(Policy::none())
            .build()
            .map_err(|error| Error::usage(format!("HTTP client: {error}")))?;
        Ok(ReqwestClient { http })
    }
}

/// The storage client's settings, with its connect bound.
///
/// reqwest 0.13 has one connect budget, applied to the whole connector future: DNS, the
/// TCP dial, the TLS handshake and a proxy's `CONNECT` all share it. So the 30 s dial and
/// 10 s handshake the other SDKs bound apart are one 40 s budget here.
///
/// On Linux, Android and Fuchsia reqwest sets `TCP_USER_TIMEOUT` to 30 s by default, which
/// would fail a peer that holds a zero window (a slow storage host) after 30 s, well inside
/// the two minutes the stall bound allows; the storage client raises it to that bound.
pub(crate) fn storage_builder(connect_timeout: Duration) -> reqwest::ClientBuilder {
    with_storage_user_timeout(reqwest::Client::builder().connect_timeout(connect_timeout))
}

#[cfg(any(target_os = "android", target_os = "fuchsia", target_os = "linux"))]
fn with_storage_user_timeout(builder: reqwest::ClientBuilder) -> reqwest::ClientBuilder {
    builder.tcp_user_timeout(crate::uploads::STORAGE_STALL_TIMEOUT)
}

/// `TCP_USER_TIMEOUT` is a Linux socket option; reqwest sets none elsewhere.
#[cfg(not(any(target_os = "android", target_os = "fuchsia", target_os = "linux")))]
fn with_storage_user_timeout(builder: reqwest::ClientBuilder) -> reqwest::ClientBuilder {
    builder
}

impl Default for ReqwestClient {
    #[allow(clippy::expect_used)] // reqwest builds a client from its own defaults
    fn default() -> ReqwestClient {
        ReqwestClient::with_timeout(DEFAULT_TIMEOUT)
            .expect("reqwest builds a client from its defaults")
    }
}

#[async_trait]
impl HttpClient for ReqwestClient {
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
        let request = reqwest::Request::try_from(request).map_err(network)?;
        self.answer(request).await
    }

    /// Sends the stream as it is read; the body never sits whole in memory.
    async fn send_stream(
        &self,
        request: Request<Body>,
        options: &RequestOptions,
    ) -> Result<Response<Body>, Error> {
        let _ = options;
        let (parts, body) = request.into_parts();
        let url = reqwest::Url::parse(&parts.uri.to_string())
            .map_err(|error| Error::usage(format!("request URL: {error}")))?;
        let mut request = reqwest::Request::new(parts.method, url);
        *request.headers_mut() = parts.headers;
        *request.version_mut() = parts.version;
        *request.body_mut() = Some(reqwest::Body::wrap_stream(body.stream));
        self.answer(request).await
    }
}

impl ReqwestClient {
    async fn answer(&self, request: reqwest::Request) -> Result<Response<Body>, Error> {
        let answered = self.http.execute(request).await.map_err(network)?;

        let status = answered.status();
        let version = answered.version();
        let headers = answered.headers().clone();
        let content_length = answered.content_length();

        let mut response = Response::new(Body::from_stream(chunks(answered), content_length));
        *response.status_mut() = status;
        *response.version_mut() = version;
        *response.headers_mut() = headers;
        Ok(response)
    }
}

/// The body a chunk at a time: reqwest hands it out with `chunk()`, so the stream is that
/// call repeated until it answers `None`.
fn chunks(response: reqwest::Response) -> impl stream::Stream<Item = Result<Bytes, Error>> + Send {
    stream::try_unfold(response, |mut response| async move {
        match response.chunk().await {
            Ok(Some(chunk)) => Ok(Some((chunk, response))),
            Ok(None) => Ok(None),
            Err(error) => Err(network(error)),
        }
    })
}

/// A transport failure as the SDK's network error, less the URL reqwest writes into its
/// own message: the failure ends up in hints and logs, and a signed URL carries its
/// credential in the query.
///
/// A failure to connect (a lookup, a refused or timed-out connection, a TLS handshake) is
/// marked as never sent: the server cannot have run the request, so a create's failure is
/// not ambiguous and sends no probe (README, "Idempotency keys"). A timeout once connected
/// is a lost response like any other.
fn network(error: reqwest::Error) -> Error {
    let connect = error.is_connect();
    let mapped = if error.is_timeout() {
        Error::network_timeout(error.without_url())
    } else {
        Error::network(error.without_url())
    };
    if connect { mapped.never_sent() } else { mapped }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant};

    use tokio::io::AsyncReadExt;
    use tokio::net::TcpListener;

    use super::{ReqwestClient, storage_builder};
    use crate::http::{Body, HttpClient, Method, Request};
    use crate::request_options::RequestOptions;

    /// The shipped storage client carries no whole-request or read timeout: reqwest's
    /// `Debug` names each one that is set, as the API client's shows.
    #[test]
    fn the_storage_client_has_no_timeout_on_the_request() {
        let api = format!(
            "{:?}",
            ReqwestClient::with_timeout(Duration::from_secs(30)).unwrap()
        );
        assert!(api.to_lowercase().contains("timeout"), "{api}");
        let storage = format!("{:?}", ReqwestClient::storage().unwrap());
        assert!(!storage.to_lowercase().contains("timeout"), "{storage}");
    }

    /// The connect bound covers a proxy's CONNECT: one that is never answered fails as a
    /// timeout at the bound. Shortened here; the shipped bound is 40 s.
    #[tokio::test]
    async fn the_connect_bound_covers_a_proxy_connect_that_is_never_answered() {
        let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy_url = format!("http://{}", proxy.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let heads = seen.clone();
        tokio::spawn(async move {
            let mut held = Vec::new();
            while let Ok((mut socket, _)) = proxy.accept().await {
                let mut buffer = vec![0u8; 4096];
                let read = socket.read(&mut buffer).await.unwrap();
                heads
                    .lock()
                    .unwrap()
                    .push(String::from_utf8_lossy(&buffer[..read]).to_string());
                held.push(socket);
            }
        });
        let client = ReqwestClient::from_builder(
            storage_builder(Duration::from_millis(300))
                .proxy(reqwest::Proxy::https(&proxy_url).unwrap()),
        )
        .unwrap();
        let request = Request::builder()
            .method(Method::PUT)
            .uri("https://storage.example.test/blob")
            .body(Body::empty())
            .unwrap();
        let started = Instant::now();
        let Err(error) = client.send_stream(request, &RequestOptions::new()).await else {
            panic!("a proxy that never answers answered");
        };
        assert!(error.is_timeout(), "{error:?}");
        assert!(
            started.elapsed() < Duration::from_secs(3),
            "{:?}",
            started.elapsed()
        );
        let seen = seen.lock().unwrap();
        assert!(
            seen.first()
                .is_some_and(|head| head.starts_with("CONNECT storage.example.test:443 ")),
            "{seen:?}"
        );
    }

    /// A connection never made is no lost response (README, "Idempotency keys").
    #[tokio::test]
    async fn a_refused_connection_is_marked_never_sent() {
        // Bound, then dropped: nothing listens on the port.
        let port = std::net::TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port();
        let request = Request::builder()
            .method(Method::POST)
            .uri(format!("http://127.0.0.1:{port}/999/boards/1/cards.json"))
            .body(bytes::Bytes::new())
            .unwrap();
        let error = ReqwestClient::with_timeout(Duration::from_secs(5))
            .unwrap()
            .send(request)
            .await
            .unwrap_err();
        assert_eq!(error.code(), crate::ErrorCode::Network);
        assert!(error.is_never_sent(), "{error:?}");
    }
}
