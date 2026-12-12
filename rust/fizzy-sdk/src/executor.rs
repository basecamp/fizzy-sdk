//! The request executor seam (basecamp-sdk SPEC §13 "Request Executor"): the layer above the
//! SDK's own credentials, retries, redirects and cache.
//!
//! Generated operations describe each request as an [`ExecutorRequest`]; a
//! [`RequestExecutor`] decides how to send it. A client built without one uses its own stack,
//! which [`crate::Client::default_executor`] hands out as a [`DefaultExecutor`]: credentials,
//! the retry policy, same-origin redirects, the `ETag` cache, request options' headers and
//! `configure`, and the [`HttpClient`](crate::http::HttpClient) beneath. A client given an
//! executor with [`ClientBuilder::executor`](crate::ClientBuilder::executor) sends every API
//! request through it exactly once and steps aside: no credentials, no retry, no redirect,
//! no cache. The SDK still builds the request, validates the caller's headers, fires the
//! hooks and maps the answer onto [`Error`].

use std::fmt;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;

use async_trait::async_trait;
use bytes::{Bytes, BytesMut};
use futures_util::{Stream, StreamExt, stream};
use url::Url;

use crate::client::Client;
use crate::error::{Error, ErrorCode};
use crate::http::{HeaderMap, Method, StatusCode};
use crate::observability::OperationInfo;
use crate::operation::RetryPolicy;
use crate::request_options::RequestOptions;

/// The bytes of a [`RequestBody`] as they are read, one chunk at a time.
pub type ByteStream = Pin<Box<dyn Stream<Item = Result<Bytes, std::io::Error>> + Send>>;

/// The upload progress callback: bytes sent so far, and the total when it is known.
type Progress = Arc<dyn Fn(u64, Option<u64>) + Send + Sync>;

/// How big a piece of a file body is read at a time.
const FILE_CHUNK: usize = 64 * 1024;

/// A request body: bytes held in memory, a file read as it is sent, or a stream the caller
/// opens on demand, so a large body is never held whole in memory. Every body a generated
/// Fizzy operation sends is bytes (its JSON); the file and stream forms are for an
/// executor's own callers and for [`DefaultExecutor::execute`].
///
/// A file or stream body is opened once per attempt: the default executor calls
/// [`RequestBody::open`] again for a resend, so a stream factory must be able to start
/// over.
#[derive(Clone)]
pub struct RequestBody {
    content_type: String,
    length: Option<u64>,
    source: BodySource,
    on_progress: Option<Progress>,
}

// Asserted, as the request options' carrier asserts it, so `Operation` keeps the
// `UnwindSafe` and `RefUnwindSafe` it had before it could carry a body like this. Sound
// for what the SDK does with one: a body is never mutated once built, and the stream
// factory and progress callback are the caller's own code.
impl std::panic::UnwindSafe for RequestBody {}
impl std::panic::RefUnwindSafe for RequestBody {}

/// Where a [`RequestBody`]'s bytes come from.
#[derive(Clone, Debug)]
#[non_exhaustive]
pub enum BodySource {
    /// Bytes already in memory.
    Bytes(Bytes),
    /// A file, read as it is sent.
    File(PathBuf),
    /// A stream the caller opens, once per attempt.
    Stream(StreamOpener),
}

/// Opens a fresh [`ByteStream`] over a stream body's bytes.
#[derive(Clone)]
pub struct StreamOpener(Arc<dyn Fn() -> ByteStream + Send + Sync>);

// See `RequestBody`'s assertion: the factory is never mutated once built.
impl std::panic::UnwindSafe for StreamOpener {}
impl std::panic::RefUnwindSafe for StreamOpener {}

impl StreamOpener {
    /// A new stream over the body, from its first byte.
    pub fn open(&self) -> ByteStream {
        (self.0)()
    }
}

impl fmt::Debug for StreamOpener {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("StreamOpener")
    }
}

impl RequestBody {
    /// A body held in memory.
    pub fn bytes(content_type: impl Into<String>, bytes: impl Into<Bytes>) -> RequestBody {
        let bytes = bytes.into();
        RequestBody {
            content_type: content_type.into(),
            length: Some(bytes.len() as u64),
            source: BodySource::Bytes(bytes),
            on_progress: None,
        }
    }

    /// A file, read in pieces as it is sent. Its length is the file's size now, when that
    /// can be read; [`RequestBody::with_length`] states it instead.
    pub fn file(content_type: impl Into<String>, path: impl Into<PathBuf>) -> RequestBody {
        let path = path.into();
        let length = std::fs::metadata(&path).ok().map(|metadata| metadata.len());
        RequestBody {
            content_type: content_type.into(),
            length,
            source: BodySource::File(path),
            on_progress: None,
        }
    }

    /// A stream the SDK opens with `open`, once per attempt. Give its length with
    /// [`RequestBody::with_length`] when it is known: a server may need `Content-Length`.
    pub fn stream<F, S>(content_type: impl Into<String>, open: F) -> RequestBody
    where
        F: Fn() -> S + Send + Sync + 'static,
        S: Stream<Item = Result<Bytes, std::io::Error>> + Send + 'static,
    {
        RequestBody {
            content_type: content_type.into(),
            length: None,
            source: BodySource::Stream(StreamOpener(Arc::new(move || {
                Box::pin(open()) as ByteStream
            }))),
            on_progress: None,
        }
    }

    /// The body's length in bytes.
    #[must_use]
    pub fn with_length(mut self, length: u64) -> RequestBody {
        self.length = Some(length);
        self
    }

    /// Reports upload progress: bytes sent so far, and the total when it is known. Called
    /// by whoever sends the body: the default executor as its transport reads each piece,
    /// an app executor through [`RequestBody::open_with_progress`] or
    /// [`RequestBody::report_progress`]. A callback that panics is ignored.
    #[must_use]
    pub fn on_progress(
        mut self,
        on_progress: impl Fn(u64, Option<u64>) + Send + Sync + 'static,
    ) -> RequestBody {
        self.on_progress = Some(Arc::new(on_progress));
        self
    }

    /// The body's content type.
    pub fn content_type(&self) -> &str {
        &self.content_type
    }

    /// The body's length in bytes, when it is known.
    pub fn length(&self) -> Option<u64> {
        self.length
    }

    /// Where the bytes come from.
    pub fn source(&self) -> &BodySource {
        &self.source
    }

    /// The bytes, when the body is held in memory.
    pub fn as_bytes(&self) -> Option<&Bytes> {
        match &self.source {
            BodySource::Bytes(bytes) => Some(bytes),
            _ => None,
        }
    }

    /// The file, when the body is one.
    pub fn path(&self) -> Option<&Path> {
        match &self.source {
            BodySource::File(path) => Some(path),
            _ => None,
        }
    }

    /// Whether a progress callback is set.
    pub fn has_progress(&self) -> bool {
        self.on_progress.is_some()
    }

    /// Tells the progress callback, if there is one, that `sent` bytes have gone out.
    pub fn report_progress(&self, sent: u64) {
        if let Some(on_progress) = &self.on_progress {
            let total = self.length;
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                on_progress(sent, total);
            }));
        }
    }

    /// A fresh stream over the body's bytes, from the first. A file is opened here.
    pub async fn open(&self) -> Result<ByteStream, std::io::Error> {
        match &self.source {
            BodySource::Bytes(bytes) => {
                let bytes = bytes.clone();
                Ok(Box::pin(stream::once(async move { Ok(bytes) })))
            }
            BodySource::File(path) => {
                let file = tokio::fs::File::open(path).await?;
                Ok(Box::pin(stream::try_unfold(file, |mut file| async move {
                    use tokio::io::AsyncReadExt;
                    let mut buffer = BytesMut::with_capacity(FILE_CHUNK);
                    let read = file.read_buf(&mut buffer).await?;
                    Ok::<_, std::io::Error>((read > 0).then(|| (buffer.freeze(), file)))
                })))
            }
            BodySource::Stream(opener) => Ok(opener.open()),
        }
    }

    /// [`RequestBody::open`], reporting progress as each piece is read from the stream,
    /// which, for a stream a transport reads as it writes, is as each piece is sent.
    pub async fn open_with_progress(&self) -> Result<ByteStream, std::io::Error> {
        let opened = self.open().await?;
        if self.on_progress.is_none() {
            return Ok(opened);
        }
        let body = self.clone();
        let mut sent: u64 = 0;
        Ok(Box::pin(opened.map(move |chunk| {
            if let Ok(chunk) = &chunk {
                sent += chunk.len() as u64;
                body.report_progress(sent);
            }
            chunk
        })))
    }
}

/// Never shows the bytes: a body may carry an email address or a token.
impl fmt::Debug for RequestBody {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let source = match &self.source {
            BodySource::Bytes(_) => "bytes",
            BodySource::File(_) => "file",
            BodySource::Stream(_) => "stream",
        };
        f.debug_struct("RequestBody")
            .field("content_type", &self.content_type)
            .field("length", &self.length)
            .field("source", &source)
            .field("on_progress", &self.on_progress.is_some())
            .finish()
    }
}

/// One API request, described for an executor to send.
#[derive(Clone)]
#[non_exhaustive]
pub struct ExecutorRequest {
    /// What the call is.
    pub operation: OperationInfo,
    /// The method the SDK built. An executor must not change it: retry eligibility was
    /// decided for it.
    pub method: Method,
    /// Absolute, on the Fizzy origin; a walk's next page is on it too.
    pub url: Url,
    /// `User-Agent`, `Accept`, `Content-Type`, any header the operation sets itself (the
    /// magic-link redeem's pending-token `Cookie`) and the caller's validated headers. No
    /// `Authorization`: the executor authenticates, unless [`ExecutorRequest::skip_auth`]
    /// says not to.
    pub headers: HeaderMap,
    /// The body, when there is one.
    pub body: Option<RequestBody>,
    /// Whether resending it after a lost answer is safe: the operation's idempotent trait,
    /// or every method but POST for a raw call.
    pub idempotent: bool,
    /// The call's request options, values untouched.
    pub request_options: RequestOptions,
    /// Send without the client's auth strategy. Set on every request
    /// [`MagicLinkFlow`](crate::MagicLinkFlow) builds: signing in comes before there are
    /// credentials, so the only credential such a request carries is the `Cookie` in its own
    /// headers (none on `CreateSession`, the pending-token cookie on the redeem). `false`
    /// for every generated operation called normally.
    ///
    /// The default executor honours it on every attempt and redirect hop: it runs no auth
    /// strategy and sends the request's own `Cookie` as given, and applies everything else
    /// as it always does (origin and credential checks, retries, redirect guards). An app
    /// executor that does its own auth should honour it too, and send no session credentials
    /// of its own: no `Authorization`, no session cookie.
    pub skip_auth: bool,
    /// The policy the SDK's own stack would follow, read through
    /// [`ExecutorRequest::retry_policy`].
    pub(crate) retry_policy: RetryPolicy,
}

impl ExecutorRequest {
    /// A request with no headers, no body and empty options; `idempotent` follows the
    /// method (every method but POST is), and the retry policy is the client defaults'.
    pub fn new(operation: OperationInfo, method: Method, url: Url) -> ExecutorRequest {
        let idempotent = method != Method::POST;
        ExecutorRequest {
            operation,
            method,
            url,
            headers: HeaderMap::new(),
            body: None,
            idempotent,
            request_options: RequestOptions::new(),
            skip_auth: false,
            retry_policy: crate::client::default_retry_policy(),
        }
    }

    /// The retry policy the SDK's own stack would follow for this request, read-only:
    /// `attempts` is 1 when the request is not idempotent. The SDK never retries under an
    /// app executor and does not check what the executor did with this; an executor that
    /// wants the SDK's retry behaviour honours it, with the rule that a `Retry-After` at a
    /// retried status replaces the computed delay.
    pub fn retry_policy(&self) -> RetryPolicy {
        if self.idempotent {
            self.retry_policy.clone()
        } else {
            RetryPolicy::none()
        }
    }

    /// The request with another retry policy: what a wrapper around the default executor
    /// uses to narrow or cap the SDK's retries for this request. The default executor
    /// honours the whole policy it is handed, under the client's own ceilings.
    #[must_use]
    pub fn with_retry_policy(mut self, retry_policy: RetryPolicy) -> ExecutorRequest {
        self.retry_policy = retry_policy;
        self
    }
}

/// Redacts credential-bearing headers and never shows the body.
impl fmt::Debug for ExecutorRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // A download's path holds a signed blob id: its origin alone, as the hooks see it.
        let shown_url = if crate::download::is_hop(&self.operation) {
            crate::download::origin(&self.url)
        } else {
            redact_url(&self.url)
        };
        f.debug_struct("ExecutorRequest")
            .field("operation", &self.operation.operation)
            .field("method", &self.method)
            .field("url", &shown_url)
            .field("headers", &crate::security::redact_headers(&self.headers))
            .field("body", &self.body)
            .field("idempotent", &self.idempotent)
            .field("retry_policy", &self.retry_policy)
            .field("request_options", &self.request_options)
            .field("skip_auth", &self.skip_auth)
            .finish()
    }
}

/// What an executor answered: the final response, whatever its status.
#[derive(Clone)]
#[non_exhaustive]
pub struct ExecutorResponse {
    /// The final response's status, 200 to 599. A 1xx or a status past 599 is refused with
    /// `usage`.
    pub status: StatusCode,
    /// Its headers.
    pub headers: HeaderMap,
    /// Its body, read whole.
    pub body: Bytes,
    /// Where it came from, when the executor followed a redirect.
    pub url: Option<Url>,
    /// A revalidation (basecamp-sdk SPEC §13 "Revalidated responses"): the executor's cache
    /// sent validators, the origin answered 304, and this is the stored 200. False unless the
    /// executor says so. The SDK reads it only on a GET answered 2xx, and reports it to the
    /// hooks as [`RequestResult::from_cache`](crate::observability::RequestResult::from_cache).
    /// Set it only when the origin answered this request 304: set wrongly, it hides a change.
    pub not_modified: bool,
}

impl ExecutorResponse {
    /// A response that came from the URL it was asked for.
    pub fn new(status: StatusCode, headers: HeaderMap, body: impl Into<Bytes>) -> ExecutorResponse {
        ExecutorResponse {
            status,
            headers,
            body: body.into(),
            url: None,
            not_modified: false,
        }
    }

    /// The same response, marked as having come from `url` after a redirect.
    #[must_use]
    pub fn with_url(mut self, url: Url) -> ExecutorResponse {
        self.url = Some(url);
        self
    }

    /// The same response, marked as a revalidation: the stored 200 the executor's cache
    /// returns for a request the origin answered 304 ([`ExecutorResponse::not_modified`]).
    #[must_use]
    pub fn with_not_modified(mut self) -> ExecutorResponse {
        self.not_modified = true;
        self
    }
}

impl fmt::Debug for ExecutorResponse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        // A download's Location is the signed storage URL, and its own URL's path holds a
        // signed blob id. The answer does not say whose it is, so neither renders for any.
        let mut headers = crate::security::redact_headers(&self.headers);
        if headers.contains_key(http::header::LOCATION) {
            headers.insert(
                http::header::LOCATION,
                http::HeaderValue::from_static("[REDACTED]"),
            );
        }
        f.debug_struct("ExecutorResponse")
            .field("status", &self.status)
            .field("headers", &headers)
            .field("body", &self.body.len())
            .field("url", &self.url.as_ref().map(crate::download::origin))
            .field("not_modified", &self.not_modified)
            .finish()
    }
}

/// The URL with its query and fragment cut: a signed URL carries its credential there.
fn redact_url(url: &Url) -> String {
    let mut shown = url.clone();
    shown.set_query(None);
    shown.set_fragment(None);
    let _ = shown.set_password(None);
    let _ = shown.set_username("");
    shown.to_string()
}

/// How an executor failed to produce a response. Cancellation is not one: dropping the
/// future is Rust's cancellation, and the SDK propagates it as it is.
#[derive(Debug)]
#[non_exhaustive]
pub enum ExecutorError {
    /// A cache-only (`Cache-Control: only-if-cached`) request the executor cannot answer:
    /// surfaces as `cache_miss`.
    CacheMiss,
    /// The executor gave up waiting: surfaces as a retryable `network` error (the caller's
    /// to retry; the SDK never resends).
    Timeout,
    /// Any other failure, the app's own error: surfaces as a `network` error that owns this
    /// same box as its cause, rendered without its message, and returned by
    /// [`Error::executor_error`] for `downcast_ref` to the executor's own type. It is not
    /// retryable: the SDK adds no classification to the app's error, so whether to try
    /// again is read off the box. An SDK [`Error`] carried here (see `From<Error>`)
    /// surfaces as itself, its classification kept.
    Other(Box<dyn std::error::Error + Send + Sync>),
}

impl fmt::Display for ExecutorError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ExecutorError::CacheMiss => {
                f.write_str("cache miss: nothing stored answers this cache-only request")
            }
            ExecutorError::Timeout => f.write_str("the request executor timed out"),
            ExecutorError::Other(_) => {
                f.write_str("the request executor could not send the request")
            }
        }
    }
}

impl std::error::Error for ExecutorError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            ExecutorError::Other(cause) => Some(cause.as_ref()),
            _ => None,
        }
    }
}

impl ExecutorError {
    /// Any other failure, as [`ExecutorError::Other`].
    pub fn other(error: impl std::error::Error + Send + Sync + 'static) -> ExecutorError {
        ExecutorError::Other(Box::new(error))
    }
}

/// An SDK error as an executor outcome: a transport timeout is [`ExecutorError::Timeout`]
/// and a cache miss [`ExecutorError::CacheMiss`], so an executor wrapping the default one
/// sees the typed outcome; anything else (a refused `configure`, a redirect off the
/// origin) is carried unchanged and reaches the caller as the error it is.
impl From<Error> for ExecutorError {
    fn from(error: Error) -> ExecutorError {
        if error.code() == ErrorCode::CacheMiss && error.http_status().is_none() {
            ExecutorError::CacheMiss
        } else if error.is_timeout() {
            ExecutorError::Timeout
        } else {
            ExecutorError::Other(Box::new(error))
        }
    }
}

/// An executor's answer carries the final response's status. A 1xx is an interim response
/// its stack should have consumed, and anything past 599 is no HTTP status; either is a
/// defect in the executor, refused with `usage` before the status is mapped.
pub(crate) fn final_status(status: StatusCode) -> Result<(), Error> {
    if (200..=599).contains(&status.as_u16()) {
        Ok(())
    } else {
        Err(Error::usage(format!(
            "executor returned status {}; a final HTTP status from 200 to 599 is expected",
            status.as_u16()
        )))
    }
}

/// The typed outcomes onto [`Error`].
pub(crate) fn map_executor_error(error: ExecutorError) -> Error {
    match error {
        ExecutorError::CacheMiss => Error::cache_miss(),
        ExecutorError::Timeout => Error::network_timeout("the request executor timed out"),
        // Rust cannot hand the caller a foreign type, so the executor's error reaches it as
        // the `network` error's cause, the box itself, never copied, where
        // `Error::executor_error` finds it.
        ExecutorError::Other(cause) => match cause.downcast::<Error>() {
            Ok(error) => *error,
            Err(cause) => Error::from_executor(cause),
        },
    }
}

/// Sends an API request. Return the final response, whatever its status (a 401, a 429, a
/// 503 are answers, not errors), or an [`ExecutorError`] when there is none.
#[async_trait]
pub trait RequestExecutor: Send + Sync {
    /// Sends the request.
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError>;

    /// Whether this executor calls a body's progress callback as its bytes go out. `false`
    /// unless the executor says otherwise. The SDK never depends on progress firing: a
    /// caller that shows progress reads
    /// [`Client::supports_upload_progress`](crate::Client::supports_upload_progress) and shows
    /// an indeterminate state when it is `false`.
    fn supports_upload_progress(&self) -> bool {
        false
    }
}

#[async_trait]
impl<E: RequestExecutor + ?Sized> RequestExecutor for Arc<E> {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        (**self).execute(request).await
    }

    fn supports_upload_progress(&self) -> bool {
        (**self).supports_upload_progress()
    }
}

/// The stack the SDK has always had, as an executor: the client's credentials, its retry
/// policy and ceilings, same-origin redirects, its `ETag` cache, request options'
/// `configure`, and its [`HttpClient`](crate::http::HttpClient). Take one from a client with
/// [`Client::default_executor`](crate::Client::default_executor) to wrap it (to log, or to
/// route some operations elsewhere) and hand the wrapper to another client's
/// [`ClientBuilder::executor`](crate::ClientBuilder::executor).
///
/// It fires no hooks of its own: the client it is installed in fires them around each
/// `execute`, the resilience hooks (breaker, bulkhead, rate limiter) included, so those go on
/// that client. It sends the headers it is given as they are, and runs the request options'
/// `configure` hook and hands their values to the transport. A cached read it revalidates
/// comes back as the stored 200, marked [`ExecutorResponse::not_modified`] when the origin
/// answered its validator 304, so a wrapper that returns it unchanged reports the
/// revalidation (basecamp-sdk SPEC §13 "Revalidated responses"). It is never marked for a
/// cache-only read its cache answered without sending anything, nor for a 304 that came
/// through a redirect, which its cache never answers. An `If-None-Match` or
/// `If-Modified-Since` among the headers it is given is the caller's own revalidation: the
/// cache steps aside for it, and it goes along every same-origin redirect hop, where only the
/// cache's validator is left behind.
#[derive(Clone)]
pub struct DefaultExecutor {
    pub(crate) client: Client,
}

impl fmt::Debug for DefaultExecutor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DefaultExecutor")
            .field("base_url", self.client.base_url())
            .finish_non_exhaustive()
    }
}

#[async_trait]
impl RequestExecutor for DefaultExecutor {
    async fn execute(&self, request: ExecutorRequest) -> Result<ExecutorResponse, ExecutorError> {
        self.client
            .execute_default(request)
            .await
            .map_err(ExecutorError::from)
    }

    /// The default stack reports a stream or file body's progress as its transport pulls
    /// each piece, and a bytes body's once it has been sent.
    fn supports_upload_progress(&self) -> bool {
        true
    }
}
