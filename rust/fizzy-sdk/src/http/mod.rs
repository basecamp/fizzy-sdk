//! The HTTP layer the client sends on, and the seam for replacing it.
//!
//! Everything the SDK sends goes out through one [`HttpClient`]. The one it ships,
//! [`ReqwestClient`], is what [`crate::Client::new`] builds; an application that already
//! has an HTTP stack — a mobile shell on the platform's own, a test on a canned answer —
//! implements the trait and hands it to [`crate::ClientBuilder::http_client`].
//!
//! The request and response types are the `http` crate's, re-exported here so a caller
//! needs no dependency of its own to name a [`Method`] or read a [`StatusCode`].

use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::{Mutex, PoisonError};
use std::task::{Context, Poll};

use async_trait::async_trait;
use bytes::{Bytes, BytesMut};
use futures_util::{Stream, stream};

use crate::error::Error;
use crate::request_options::RequestOptions;

pub use ::http::header::{self, HeaderMap, HeaderName, HeaderValue};
pub use ::http::{Method, Request, Response, StatusCode, Version};

#[cfg(feature = "reqwest")]
mod reqwest;
#[cfg(feature = "reqwest")]
pub use self::reqwest::ReqwestClient;

/// Sends one HTTP request and answers with the response, its body still unread.
///
/// The Go SDK takes an `*http.Client` and leaves the transport to it. Rust takes a trait
/// instead: the shells this SDK exists for bring the platform's own HTTP stack, and a
/// second one in the binary is the wrong price for a client library. The SDK does the rest
/// above this seam — credentials, retries, redirects, the response cache, the body caps —
/// so an implementation is only a transport.
///
/// An implementation **must not follow redirects**. The SDK follows them itself, so it can
/// keep credentials on the Fizzy origin and read the `Location` a form request was made for.
/// One that follows them anyway loses that `Location`, and the SDK cannot tell that it did.
///
/// Timeouts belong to the implementation, since the SDK has no way to interrupt a transport
/// it does not know. A failure to get an answer at all — no connection, a timeout, a broken
/// stream — is [`Error::network`]; a response with any status is `Ok`.
#[async_trait]
pub trait HttpClient: Send + Sync {
    /// Sends the request and answers what came back, body unread.
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error>;

    /// Sends a request of a call that carried [`RequestOptions`]: the caller's headers are
    /// already on the request and its `configure` hook has run, and the options' opaque
    /// [`values`](RequestOptions::values) are here for the transport to read — a cache
    /// policy, a tracing tag — and never on the wire unless the transport puts them there.
    /// Called on every request such a call makes: each retry attempt, each same-origin
    /// redirect hop, every page of a walk. A call with empty options goes through
    /// [`HttpClient::send`] as before.
    ///
    /// The default ignores the options and calls [`HttpClient::send`], so an existing
    /// implementation keeps working unchanged. A wrapper that delegates to another
    /// `HttpClient` should forward this method too, or the inner one never sees the values.
    async fn send_with_options(
        &self,
        request: Request<Bytes>,
        options: &RequestOptions,
    ) -> Result<Response<Body>, Error> {
        let _ = options;
        self.send(request).await
    }

    /// Sends a request whose body is a stream: a file or stream upload handed to the
    /// default request executor ([`crate::executor::RequestBody`]), with the call's options,
    /// empty when it carried none. `Content-Length` is already set when the length is
    /// known. The stream is opened afresh for each request, and reading it is what reports
    /// upload progress.
    ///
    /// The default reads the stream whole and hands the bytes to
    /// [`HttpClient::send_with_options`] (or [`HttpClient::send`] when the options are
    /// empty), so an existing implementation keeps working, holding the upload in memory.
    /// Override it to send the stream as it is read, as [`ReqwestClient`] does. A wrapper
    /// that delegates to another `HttpClient` should forward this method too.
    async fn send_stream(
        &self,
        request: Request<Body>,
        options: &RequestOptions,
    ) -> Result<Response<Body>, Error> {
        let (parts, body) = request.into_parts();
        let bytes = body
            .collect(usize::MAX, || Error::usage("upload body too large to hold"))
            .await?;
        let request = Request::from_parts(parts, bytes);
        if options.is_empty() {
            self.send(request).await
        } else {
            self.send_with_options(request, options).await
        }
    }
}

/// A response body as it arrives, read once.
///
/// An implementation builds one with [`Body::from_stream`], passing along the length the
/// transport knows so a body declared past the caller's cap is refused before a byte of it
/// is read. The SDK reads it with [`Body::chunk`] or [`Body::collect`].
pub struct Body {
    stream: Pin<Box<dyn Stream<Item = Result<Bytes, Error>> + Send>>,
    content_length: Option<u64>,
    /// Set to when a [`Body::chunk`] future was dropped, finished or not, for a stream that
    /// times its reads (a download's hop 2): it stops its clock there, so the time the caller
    /// spends with no read waiting is not counted.
    read_dropped: Option<ReadDropped>,
}

/// When a body's last [`Body::chunk`] future was dropped, until its stream takes it.
pub(crate) type ReadDropped = Arc<Mutex<Option<tokio::time::Instant>>>;

/// [`Body::chunk`]'s future: the next piece, noting when it is dropped. Written out rather
/// than `async`, so it holds nothing but the body across the wait.
struct Chunk<'a> {
    body: &'a mut Body,
}

impl Future for Chunk<'_> {
    type Output = Result<Option<Bytes>, Error>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        self.body
            .stream
            .as_mut()
            .poll_next(cx)
            .map(Option::transpose)
    }
}

impl Drop for Chunk<'_> {
    fn drop(&mut self) {
        if let Some(dropped) = &self.body.read_dropped {
            let now = tokio::time::Instant::now();
            *dropped.lock().unwrap_or_else(PoisonError::into_inner) = Some(now);
        }
    }
}

impl Body {
    /// A body over a stream of chunks, with the length the transport declared, if any.
    pub fn from_stream(
        stream: impl Stream<Item = Result<Bytes, Error>> + Send + 'static,
        content_length: Option<u64>,
    ) -> Body {
        Body {
            stream: Box::pin(stream),
            content_length,
            read_dropped: None,
        }
    }

    /// A body over a stream that times its reads, with the slot each dropped
    /// [`Body::chunk`] future notes its time in (`crate::download`).
    pub(crate) fn from_timed_stream(
        stream: impl Stream<Item = Result<Bytes, Error>> + Send + 'static,
        content_length: Option<u64>,
        read_dropped: ReadDropped,
    ) -> Body {
        Body {
            read_dropped: Some(read_dropped),
            ..Body::from_stream(stream, content_length)
        }
    }

    /// No body at all.
    pub fn empty() -> Body {
        Body::from(Bytes::new())
    }

    /// The chunks as a stream, for a body the SDK hands on rewrapped (a download's).
    pub(crate) fn into_stream(self) -> Pin<Box<dyn Stream<Item = Result<Bytes, Error>> + Send>> {
        self.stream
    }

    /// What the transport declared the body's length to be, when it declared one.
    pub fn content_length(&self) -> Option<u64> {
        self.content_length
    }

    /// The next piece of the body, or `None` once it has all arrived.
    pub async fn chunk(&mut self) -> Result<Option<Bytes>, Error> {
        Chunk { body: self }.await
    }

    /// Reads the body whole, up to `limit` bytes, and answers `too_large` on the first byte
    /// past. A body exactly at the limit reads whole; one declared past it never starts.
    pub async fn collect(
        mut self,
        limit: usize,
        too_large: impl Fn() -> Error,
    ) -> Result<Bytes, Error> {
        if self
            .content_length
            .is_some_and(|length| length > limit as u64)
        {
            return Err(too_large());
        }
        let mut body = BytesMut::new();
        while let Some(chunk) = self.chunk().await? {
            if body.len() + chunk.len() > limit {
                return Err(too_large());
            }
            body.extend_from_slice(&chunk);
        }
        Ok(body.freeze())
    }

    /// Reads the first `limit` bytes of the body and stops there, leaving the rest unread.
    pub async fn prefix(mut self, limit: usize) -> Result<Bytes, Error> {
        let mut body = BytesMut::new();
        while body.len() < limit
            && let Some(chunk) = self.chunk().await?
        {
            let room = limit - body.len();
            body.extend_from_slice(&chunk[..chunk.len().min(room)]);
        }
        Ok(body.freeze())
    }
}

impl From<Bytes> for Body {
    fn from(bytes: Bytes) -> Body {
        let content_length = Some(bytes.len() as u64);
        Body::from_stream(stream::once(async move { Ok(bytes) }), content_length)
    }
}

impl From<Vec<u8>> for Body {
    fn from(bytes: Vec<u8>) -> Body {
        Body::from(Bytes::from(bytes))
    }
}

impl From<&'static str> for Body {
    fn from(text: &'static str) -> Body {
        Body::from(Bytes::from_static(text.as_bytes()))
    }
}

impl std::fmt::Debug for Body {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Body")
            .field("content_length", &self.content_length)
            .finish_non_exhaustive()
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    fn too_large() -> Error {
        Error::api(0, "too large")
    }

    #[tokio::test]
    async fn collects_a_body_up_to_the_limit() {
        let body = Body::from(Bytes::from_static(b"hello"));
        assert_eq!(body.content_length(), Some(5));
        assert_eq!(body.collect(5, too_large).await.unwrap(), "hello");
    }

    #[tokio::test]
    async fn refuses_a_body_declared_past_the_limit_before_reading_it() {
        let body = Body::from_stream(
            stream::once(async { panic!("the body should never be read") }),
            Some(6),
        );
        assert_eq!(
            body.collect(5, too_large).await.unwrap_err().to_string(),
            "too large"
        );
    }

    #[tokio::test]
    async fn refuses_an_undeclared_body_on_the_first_byte_past_the_limit() {
        let chunks = stream::iter([
            Ok(Bytes::from_static(b"hel")),
            Ok(Bytes::from_static(b"lo!")),
        ]);
        let body = Body::from_stream(chunks, None);
        assert_eq!(
            body.collect(5, too_large).await.unwrap_err().to_string(),
            "too large"
        );
    }

    #[tokio::test]
    async fn a_prefix_stops_at_the_limit_without_reading_further() {
        let chunks = stream::iter([
            Ok(Bytes::from_static(b"hel")),
            Ok(Bytes::from_static(b"lo!")),
            Err(Error::api(0, "never reached")),
        ]);
        let body = Body::from_stream(chunks, None);
        assert_eq!(body.prefix(5).await.unwrap(), "hello");
    }

    #[tokio::test]
    async fn a_failing_stream_fails_the_read() {
        let chunks = stream::iter([
            Ok(Bytes::from_static(b"hel")),
            Err(Error::api(0, "cut off")),
        ]);
        let body = Body::from_stream(chunks, None);
        assert_eq!(
            body.collect(100, too_large).await.unwrap_err().to_string(),
            "cut off"
        );
    }
}
