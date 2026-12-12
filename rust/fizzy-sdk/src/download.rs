//! The two-hop download: [`UploadsService::download`] fetches a file Fizzy serves behind an
//! authenticated URL (the root README's "Downloads", basecamp-sdk's SPEC §14 on Fizzy's
//! Active Storage URLs).
//!
//! Hop 1 is the API: an authenticated `GET` of the URL, carrying the client's credentials
//! and `User-Agent` and nothing else, its redirect answered rather than followed. Hop 2 is the
//! storage service: one `GET` of that redirect's target, a signed URL that authenticates
//! itself, on the transport an upload's PUT uses, with nothing of the client's on it. The
//! target is a credential until it expires, so nothing the SDK renders names more of it than
//! its origin; hop 1's URL names an account's blob, so its errors and hooks see its origin
//! alone too.
//!
//! Where Rust departs from the Go reference (`go/pkg/fizzy/download.go`), and why, is in the
//! crate README's "Downloads".

use std::borrow::Cow;
use std::fmt;
use std::pin::Pin;
use std::sync::PoisonError;
use std::task::{Context, Poll};
use std::time::Duration;

use bytes::Bytes;
use futures_util::Stream;
use futures_util::future::{self, Either};
use percent_encoding::percent_decode_str;
use url::Url;

use crate::client::{Client, RequestEnd, dressed, read_body};
use crate::error::{Error, ErrorCode, MAX_ERROR_BODY_BYTES, retry_after_seconds};
use crate::executor::{
    ExecutorRequest, ExecutorResponse, RequestExecutor, final_status, map_executor_error,
};
use crate::generated::services::uploads::UploadsService;
use crate::http::header::{CONTENT_LENGTH, CONTENT_TYPE, LOCATION, USER_AGENT};
use crate::http::{
    Body, HeaderMap, HeaderValue, HttpClient, Method, ReadDropped, Request, Response, StatusCode,
};
use crate::observability::{OperationInfo, RequestInfo, RequestResult};
use crate::operation::{Operation, RetryPolicy};
use crate::request_options::RequestOptions;
use crate::security::{is_same_origin, permits_cleartext};

/// The statuses hop 1 resends, under the client's retry settings. A 500 is not among them.
static RESENT: [u16; 4] = [429, 502, 503, 504];

/// The redirects hop 1 answers with its target, and hop 2 refuses.
const REDIRECTS: [u16; 5] = [301, 302, 303, 307, 308];

/// A downloaded file. Read [`DownloadResult::body`] with [`Body::chunk`] (or [`Body::collect`]);
/// dropping it, read or not, closes the connection.
#[derive(Debug)]
#[non_exhaustive]
pub struct DownloadResult {
    /// The file's bytes, as they arrive. A read that gets no byte for the storage stall
    /// bound fails as a retryable `network` timeout; time between reads is not counted.
    pub body: Body,
    /// The answer's `Content-Type`, when it named one.
    pub content_type: Option<String>,
    /// The answer's `Content-Length`, when it named one: `None` is unknown.
    pub content_length: Option<u64>,
    /// The URL's last path segment, percent-decoded, or `download` when it has none (or it is
    /// `.` or `..`).
    pub filename: String,
}

/// The operation hop 1 is handed to an executor as. No generated operation is named so; the
/// default executor sends a request named so as given, answers its redirect rather than
/// following it, and caches nothing (`Client::execute_default`), so the download carries no
/// request options to say so.
const SERVICE: &str = "Uploads";
const OPERATION: &str = "Download";

fn operation_info() -> OperationInfo {
    OperationInfo {
        service: Cow::Borrowed(SERVICE),
        operation: Cow::Borrowed(OPERATION),
        resource_type: Cow::Borrowed("upload"),
        is_mutation: false,
        resource_id: None,
    }
}

/// Whether an executor request is a download's hop 1.
pub(crate) fn is_hop(operation: &OperationInfo) -> bool {
    operation.service == SERVICE && operation.operation == OPERATION
}

/// A timeout's fixed text, naming an origin at most: the cause of a `network` timeout.
#[derive(Debug)]
struct Elapsed(String);

impl fmt::Display for Elapsed {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Elapsed {}

/// How far hop 2 has got, as a timeout names it.
#[derive(Debug, Clone, Copy)]
enum Phase {
    /// Before the answer, a bound of the storage client's own lapsed: on the shipped client
    /// that is its connect bound, the only one it has.
    Connecting,
    /// Before the answer: the watchdog's bound, from the request going out.
    Awaiting,
    /// A read of the body.
    Receiving,
}

impl fmt::Display for Phase {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Phase::Connecting => "connecting to the storage service",
            Phase::Awaiting => "waiting for the storage service to answer",
            Phase::Receiving => "reading the file from the storage service",
        })
    }
}

/// Hop 2's timeout: the watchdog's stall (`after`) or a bound of the storage client's own.
fn stalled(origin: &str, phase: Phase, after: Option<Duration>) -> Error {
    Error::network_timeout(Elapsed(match after {
        Some(after) => {
            format!(
                "the download from {origin} stalled: no bytes moved for {after:?} while {phase}"
            )
        }
        None => format!("the download from {origin} timed out while {phase}"),
    }))
}

/// Hop 2's transport failure, rebuilt from fixed text and the origin: the transport's own
/// words may carry the signed URL. Always a retryable `network` error, as the contract has it.
fn hop2_failed(error: &Error, origin: &str, phase: Phase) -> Error {
    if error.is_timeout() {
        stalled(origin, phase, None)
    } else {
        Error::new(ErrorCode::Network, "Network error")
            .with_hint(format!("the download from {origin} failed in transit"))
            .retryable()
    }
}

/// Hop 1's transport failure, rebuilt from fixed text and the origin, keeping its kind,
/// status and whether it may be resent.
fn hop1_failed(error: &Error, origin: &str) -> Error {
    if error.is_timeout() {
        return hop1_timeout(origin);
    }
    let what = format!("the download request to {origin} failed");
    let rebuilt = if error.code() == ErrorCode::Network {
        Error::new(ErrorCode::Network, "Network error").with_hint(what)
    } else {
        Error::new(error.code(), what)
    };
    let rebuilt = match error.http_status() {
        Some(status) => rebuilt.with_status(status),
        None => rebuilt,
    };
    if error.is_retryable() {
        rebuilt.retryable()
    } else {
        rebuilt
    }
}

/// Hop 1 had no answer within the client's timeout.
fn hop1_timeout(origin: &str) -> Error {
    Error::network_timeout(Elapsed(format!(
        "the download request to {origin} timed out"
    )))
}

/// A hop-1 status that is neither a redirect nor a 2xx, mapped as any request's is (none of
/// which renders the URL), except that a 500 is not retryable: hop 1 never resends one.
fn status_error(status: StatusCode, headers: &HeaderMap, body: &[u8]) -> Error {
    let error = Error::from_response(status, &Method::GET, headers, body);
    if status == StatusCode::INTERNAL_SERVER_ERROR {
        error.not_retryable()
    } else {
        error
    }
}

fn request_id(headers: &HeaderMap) -> Option<&str> {
    headers
        .get("x-request-id")
        .and_then(|value| value.to_str().ok())
}

fn with_request_id(error: Error, headers: &HeaderMap) -> Error {
    match request_id(headers) {
        Some(id) => error.with_request_id(id),
        None => error,
    }
}

/// The URL hop 1 requests: `raw` on the base URL's origin. A path beginning with a single
/// `/` keeps its path and query; an absolute `http` or `https` URL keeps its path and query
/// and loses its origin, userinfo and fragment. Anything else is a `usage` error: empty, a
/// protocol-relative `//host` (or `/\host`, which the URL parser reads the same way), a
/// relative path, another scheme, an absolute URL without a host, or a control character
/// anywhere (the parser drops tabs and line breaks, which could join a `//`). The path and
/// query are set on a copy of the base URL, so the host is the base URL's by construction,
/// and checked again.
fn download_url(base: &Url, raw: &str) -> Result<Url, Error> {
    let refuse = || Error::usage("download URL must be a path or an absolute http or https URL");
    if raw.is_empty() {
        return Err(Error::usage("download URL is required"));
    }
    if raw.chars().any(char::is_control) {
        return Err(refuse());
    }
    let (path, query) = if let Some(rest) = raw.strip_prefix('/') {
        if rest.starts_with('/') || rest.starts_with('\\') {
            return Err(refuse());
        }
        let unfragmented = raw.split('#').next().unwrap_or_default();
        match unfragmented.split_once('?') {
            Some((path, query)) => (path.to_string(), Some(query.to_string())),
            None => (unfragmented.to_string(), None),
        }
    } else {
        let authority = ["http://", "https://"].iter().find_map(|scheme| {
            raw.get(..scheme.len())
                .filter(|prefix| prefix.eq_ignore_ascii_case(scheme))
                .map(|prefix| &raw[prefix.len()..])
        });
        match authority {
            Some(rest) if !rest.is_empty() && !rest.starts_with(['/', '\\', '?', '#']) => {}
            _ => return Err(refuse()),
        }
        let parsed = Url::parse(raw).map_err(|_| refuse())?;
        if parsed.host_str().is_none_or(str::is_empty) {
            return Err(refuse());
        }
        (
            parsed.path().to_string(),
            parsed.query().map(str::to_string),
        )
    };
    let mut url = base.clone();
    url.set_path(&path);
    url.set_query(query.as_deref());
    url.set_fragment(None);
    if !is_same_origin(&url, base) {
        return Err(refuse());
    }
    Ok(url)
}

/// The URL's last non-empty path segment as sent, percent-decoded once (kept as written when
/// it doesn't decode to UTF-8), or `download` when there is none or it would name a
/// directory: empty, `.`, `..`, or holding a `/` or `\` once decoded.
fn filename(url: &Url) -> String {
    url.path_segments()
        .and_then(|mut segments| segments.rfind(|segment| !segment.is_empty()))
        .map(|segment| {
            percent_decode_str(segment)
                .decode_utf8()
                .map_or_else(|_| segment.to_string(), Cow::into_owned)
        })
        .filter(|name| {
            !name.is_empty() && name != "." && name != ".." && !name.contains(['/', '\\'])
        })
        .unwrap_or_else(|| "download".to_string())
}

/// The URL as the hooks see it: its origin alone.
fn origin_url(url: &Url) -> Url {
    let mut shown = url.clone();
    shown.set_path("/");
    shown.set_query(None);
    shown.set_fragment(None);
    shown
}

pub(crate) fn origin(url: &Url) -> String {
    url.origin().ascii_serialization()
}

fn user_agent(client: &Client) -> Result<HeaderValue, Error> {
    HeaderValue::from_str(&client.shared.user_agent)
        .map_err(|_| Error::usage("the client's User-Agent is not a header value"))
}

/// An answer to dispatch on: a redirect (its body to be dropped unread) or a 2xx, the file.
struct Answer {
    status: StatusCode,
    headers: HeaderMap,
    body: Body,
}

/// What hop 1 settled on.
enum Hop1 {
    Answer(Answer),
    /// Any other status, its resends spent or none due: its error, and what arrived.
    Refused {
        error: Error,
        status: StatusCode,
        headers: HeaderMap,
        /// The start of its body.
        prefix: Bytes,
    },
}

/// Hop 1 as the client sends it itself: the `User-Agent` alone, under the client's own retry
/// settings. It is what the default executor is handed for a download ([`execute`]).
fn hop1_operation(client: &Client, target: &Url) -> Result<Operation, Error> {
    let shared = &client.shared;
    let mut operation = Operation::at(Method::GET, target.clone());
    operation.id = Cow::Borrowed(OPERATION);
    operation.info = operation_info();
    operation.headers = vec![(USER_AGENT, user_agent(client)?)];
    operation.idempotent = true;
    operation.retry = Some(RetryPolicy {
        attempts: shared.max_attempts.max(1),
        base_delay: shared.base_delay,
        retry_on: Cow::Borrowed(&RESENT),
    });
    operation.as_given = true;
    operation.no_cache = true;
    Ok(operation)
}

/// The start of a failure's body, for its error, read within the deadline when there is one;
/// empty when it can't be read in time.
async fn diagnostic(body: Body, deadline: Option<tokio::time::Instant>) -> Bytes {
    match deadline {
        Some(deadline) => tokio::time::timeout_at(deadline, body.prefix(MAX_ERROR_BODY_BYTES))
            .await
            .ok()
            .and_then(Result::ok),
        None => body.prefix(MAX_ERROR_BODY_BYTES).await.ok(),
    }
    .unwrap_or_default()
}

/// One attempt at hop 1, its answer awaited by the deadline when there is one.
async fn hop1_send(
    http: &dyn HttpClient,
    operation: &Operation,
    request: Request<Bytes>,
    deadline: Option<tokio::time::Instant>,
    origin: &str,
) -> Result<Response<Body>, Error> {
    let sending = async {
        match operation.options.get() {
            Some(options) => http.send_with_options(request, options).await,
            None => http.send(request).await,
        }
    };
    match deadline {
        Some(deadline) => tokio::time::timeout_at(deadline, sending)
            .await
            .unwrap_or_else(|_| Err(hop1_timeout(origin))),
        None => sending.await,
    }
    .map_err(|error| hop1_failed(&error, origin))
}

/// Hop 1 on the client's own stack, for a client with no executor and for the default executor
/// ([`execute`]) alike: the operation's headers and the auth strategy's credentials, resent on
/// a retryable transport failure or a status its retry policy names (429/502/503/504; a 500
/// never, whatever the policy) within the client's attempt cap, backoff and `Retry-After`
/// ceiling. The hooks see each attempt at the URL's origin. The shipped client's wait for an
/// answer is bounded by the client's timeout, which also bounds the reading of a failure's
/// diagnostic prefix; a 2xx's body is the file, the caller's to read for as long as it takes.
async fn hop1(client: &Client, operation: &Operation, target: &Url) -> Result<Hop1, Error> {
    let shared = &client.shared;
    let (http, bound) = shared.download.get(shared.timeout)?;
    let policy = client.policy_for(operation);
    let origin = origin(target);
    let shown = origin_url(target);
    let mut delay = policy.base_delay;
    let mut attempt = 1;
    loop {
        // Nothing of a download is cached, so nothing is carried across its attempts.
        let request = client.prepare(operation, target, &mut None).await?;
        let request = dressed(operation, &[], request)?;
        let info = RequestInfo {
            method: Method::GET,
            url: shown.clone(),
            attempt,
        };
        let mut end = RequestEnd::start(&shared.hooks, &info);
        let deadline = bound.map(|bound| tokio::time::Instant::now() + bound);
        let sent = hop1_send(http.as_ref(), operation, request, deadline, &origin).await;
        let (error, wait) = match sent {
            Err(error) => {
                let retryable = error.is_retryable();
                end.end(&RequestResult::failed(
                    None,
                    end.elapsed(),
                    &error,
                    retryable,
                    None,
                ));
                if !retryable || attempt >= policy.attempts {
                    return Err(error);
                }
                (error, None)
            }
            Ok(response) => {
                let status = response.status();
                let duration = end.elapsed();
                let (parts, body) = response.into_parts();
                let headers = parts.headers;
                if status.is_success() || REDIRECTS.contains(&status.as_u16()) {
                    end.end(&RequestResult {
                        status: Some(status),
                        duration,
                        error: None,
                        from_cache: false,
                        retryable: false,
                        retry_after: None,
                    });
                    return Ok(Hop1::Answer(Answer {
                        status,
                        headers,
                        body,
                    }));
                }
                let prefix = diagnostic(body, deadline).await;
                let error = status_error(status, &headers, &prefix);
                let resent = status != StatusCode::INTERNAL_SERVER_ERROR
                    && policy.retry_on.contains(&status.as_u16());
                let retry_after = resent.then(|| retry_after_seconds(&headers)).flatten();
                let wait = retry_after
                    .filter(|seconds| *seconds > 0)
                    .map(Duration::from_secs);
                end.end(&RequestResult::failed(
                    Some(status),
                    duration,
                    &error,
                    resent,
                    retry_after,
                ));
                if !resent
                    || attempt >= policy.attempts
                    || wait.is_some_and(|wait| wait > shared.max_retry_after)
                {
                    return Ok(Hop1::Refused {
                        error,
                        status,
                        headers,
                        prefix,
                    });
                }
                (error, wait)
            }
        };
        crate::trace::debug("Uploads.Download", attempt, "hop 1 failed, retrying");
        shared.hooks.on_retry(&info, attempt + 1, &error);
        client.wait(wait.unwrap_or(delay)).await;
        delay = client.next_delay(delay);
        attempt += 1;
    }
}

/// The default executor's hop 1: [`hop1`] over the request it was handed, answered as an
/// executor answers. A redirect's body is dropped unread, whatever its `Location`; a 2xx's, the
/// file, is read whole up to the client's limit, and a read that fails is not resent.
pub(crate) async fn execute(
    client: &Client,
    mut operation: Operation,
    target: &Url,
) -> Result<ExecutorResponse, Error> {
    operation.no_cache = true;
    let (status, headers, body) = match hop1(client, &operation, target).await? {
        Hop1::Answer(answer) if answer.status.is_success() => {
            let limit = client.shared.max_response_body_bytes;
            let origin = origin(target);
            let file = read_body(answer.body, limit, &Method::GET, &origin)
                .await
                .map_err(|error| {
                    if error.is_response_too_large() {
                        error
                    } else {
                        hop1_failed(&error, &origin)
                    }
                })?;
            (answer.status, answer.headers, file)
        }
        Hop1::Answer(answer) => (answer.status, answer.headers, Bytes::new()),
        Hop1::Refused {
            status,
            headers,
            prefix,
            ..
        } => (status, headers, prefix),
    };
    Ok(ExecutorResponse::new(status, headers, body))
}

/// Hop 1 through the app's executor: one `execute`, with the `User-Agent` alone and a retry
/// policy that resends 429/502/503/504 and never a 500, the hooks around it as attempt 1 at
/// the URL's origin. Its error is mapped as any request's and never resent here. An executor
/// that followed the redirect itself answers the file; its body is the bytes it read.
async fn hop1_executor(
    client: &Client,
    executor: &dyn RequestExecutor,
    target: &Url,
) -> Result<Answer, Error> {
    let shared = &client.shared;
    let mut headers = HeaderMap::new();
    headers.insert(USER_AGENT, user_agent(client)?);
    let request = ExecutorRequest {
        operation: operation_info(),
        method: Method::GET,
        url: target.clone(),
        headers,
        body: None,
        idempotent: true,
        request_options: RequestOptions::new(),
        skip_auth: false,
        retry_policy: RetryPolicy {
            attempts: shared.max_attempts.max(1),
            base_delay: shared.base_delay,
            retry_on: Cow::Borrowed(&RESENT),
        },
    };
    let info = RequestInfo {
        method: Method::GET,
        url: origin_url(target),
        attempt: 1,
    };
    let mut end = RequestEnd::start(&shared.hooks, &info);
    let response = match executor.execute(request).await.map_err(map_executor_error) {
        Ok(response) => response,
        Err(error) => {
            let retryable = error.is_retryable();
            end.end(&RequestResult::failed(
                None,
                end.elapsed(),
                &error,
                retryable,
                None,
            ));
            return Err(error);
        }
    };
    let duration = end.elapsed();
    let status = response.status;
    let outcome = final_status(status).and_then(|()| {
        if status.is_success() || REDIRECTS.contains(&status.as_u16()) {
            Ok(())
        } else {
            let kept = response.body.len().min(MAX_ERROR_BODY_BYTES);
            Err(status_error(
                status,
                &response.headers,
                &response.body[..kept],
            ))
        }
    });
    end.end(&RequestResult {
        status: Some(status),
        duration,
        error: outcome.as_ref().err(),
        from_cache: false,
        retryable: outcome.as_ref().is_err_and(Error::is_retryable),
        retry_after: None,
    });
    outcome?;
    let length = response.body.len() as u64;
    Ok(Answer {
        status,
        headers: response.headers,
        body: if status.is_success() {
            Body::from_stream(
                futures_util::stream::once(future::ready(Ok(response.body))),
                Some(length),
            )
        } else {
            Body::empty()
        },
    })
}

/// Hop 1's redirect target, resolved against the URL it answered, or why it isn't followed:
/// an `api_error` carrying the redirect's status that renders none of the `Location`. A
/// redirect to Fizzy's own sign-in (`/session`, `/session/…` on the base URL's origin), which
/// is how Fizzy answers a lapsed cookie session, is `auth_required`.
fn location(
    client: &Client,
    target: &Url,
    status: StatusCode,
    headers: &HeaderMap,
) -> Result<Url, Error> {
    let code = status.as_u16();
    let refused = |why: &str| {
        with_request_id(
            Error::api(
                code,
                format!("the download's redirect (HTTP {code}) {why}; not followed"),
            ),
            headers,
        )
    };
    let location = match headers.get(LOCATION) {
        None => return Err(refused("has no Location")),
        Some(value) => value
            .to_str()
            .map_err(|_| refused("names a Location that does not parse"))?,
    };
    if location.is_empty() {
        return Err(refused("has no Location"));
    }
    let mut url = target
        .join(location)
        .map_err(|_| refused("names a Location that does not parse"))?;
    url.set_fragment(None);
    let shared = &client.shared;
    if !url.username().is_empty() || url.password().is_some() {
        return Err(refused("names a Location carrying a username or password"));
    }
    let path = url.path();
    if is_same_origin(&url, &shared.base_url)
        && (path == "/session" || path.starts_with("/session/"))
    {
        return Err(with_request_id(
            Error::new(ErrorCode::AuthRequired, "Authentication failed")
                .with_status(code)
                .with_hint(
                    "Fizzy redirected the download to sign in: the session has expired or the credential isn't accepted",
                ),
            headers,
        ));
    }
    let named = url.host_str().is_some_and(|host| !host.is_empty());
    if named && (url.scheme() == "https" || permits_cleartext(&url, &shared.development_http_hosts))
    {
        Ok(url)
    } else {
        Err(refused("does not name an https URL"))
    }
}

/// Hop 2: one `GET` of the signed target on the storage client, with the `User-Agent` alone,
/// never resent, its redirect never followed, raced against the stall bound until the
/// answer comes. A 2xx's body is handed over behind [`Stalling`]; any other answer's is dropped
/// unread.
async fn hop2(client: &Client, target: &Url, filename: String) -> Result<DownloadResult, Error> {
    let shared = &client.shared;
    let http = shared.storage.get()?;
    let stall = shared.storage.stall;
    let origin = origin(target);
    let mut request = Request::builder()
        .method(Method::GET)
        .uri(target.as_str())
        .body(Bytes::new())
        .map_err(|_| {
            Error::new(
                ErrorCode::ApiError,
                format!("the download's redirect names a URL on {origin} the HTTP stack does not take; not followed"),
            )
        })?;
    request
        .headers_mut()
        .insert(USER_AGENT, user_agent(client)?);
    crate::trace::debug("Uploads.Download", 1, &format!("hop 2 GET on {origin}"));
    let answered = {
        let sending = std::pin::pin!(http.send(request));
        let waiting = std::pin::pin!(tokio::time::sleep(stall));
        match future::select(sending, waiting).await {
            Either::Left((answered, _)) => {
                answered.map_err(|error| hop2_failed(&error, &origin, Phase::Connecting))
            }
            Either::Right(((), _)) => Err(stalled(&origin, Phase::Awaiting, Some(stall))),
        }
    }?;
    let status = answered.status();
    let code = status.as_u16();
    if REDIRECTS.contains(&code) {
        return Err(with_request_id(
            Error::api(
                code,
                format!("redirect {code} on the signed download hop is not followed"),
            ),
            answered.headers(),
        ));
    }
    if !status.is_success() {
        return Err(with_request_id(
            Error::api(code, format!("download failed with status {code}")),
            answered.headers(),
        ));
    }
    let (parts, body) = answered.into_parts();
    let content_type = parts
        .headers
        .get(CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .filter(|value| !value.is_empty())
        .map(str::to_string);
    let content_length = parts
        .headers
        .get(CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.trim().parse::<u64>().ok())
        .or_else(|| body.content_length());
    let read_dropped = ReadDropped::default();
    let body = Body::from_timed_stream(
        Stalling {
            inner: body.into_stream(),
            limit: stall,
            origin,
            timer: None,
            waited: Duration::ZERO,
            read_dropped: read_dropped.clone(),
            done: false,
        },
        content_length,
        read_dropped,
    );
    Ok(DownloadResult {
        body,
        content_type,
        content_length,
        filename,
    })
}

/// Hop 2's body as the caller reads it. The stall clock runs only while a read is waiting:
/// armed when a poll finds no byte ready, stopped when the read is dropped unfinished (a
/// `select!` or a timeout the caller wraps it in) and run on from there by the next read,
/// and cleared when a byte comes. So time the caller spends between reads is never counted,
/// and reads given up on one after another still add up to the bound. A read that waits the
/// whole bound fails as a retryable `network` timeout naming the phase and the origin, and
/// ends the body.
struct Stalling {
    inner: Pin<Box<dyn Stream<Item = Result<Bytes, Error>> + Send>>,
    limit: Duration,
    origin: String,
    /// The waiting read's timer, and when it was armed.
    timer: Option<(Pin<Box<tokio::time::Sleep>>, tokio::time::Instant)>,
    /// What reads dropped unfinished since the last byte had waited.
    waited: Duration,
    /// When a [`Body::chunk`] future was last dropped: the read it timed stopped there.
    read_dropped: ReadDropped,
    done: bool,
}

impl Stalling {
    /// The read the clock was timing was dropped at `at`: what it waited is kept, its timer
    /// is not. A read that finished took its timer with it, so its drop changes nothing.
    fn stop(&mut self, at: tokio::time::Instant) {
        if let Some((_, armed)) = self.timer.take() {
            self.waited += at.saturating_duration_since(armed);
        }
    }

    /// A byte came: the clock starts again from nothing.
    fn reset(&mut self) {
        self.timer = None;
        self.waited = Duration::ZERO;
    }

    /// The body is over, ended by the server, a failure or the stall bound: the response
    /// stream goes with it, so a caller still holding the result holds no connection.
    fn finish(&mut self) {
        self.done = true;
        self.reset();
        self.inner = Box::pin(futures_util::stream::empty());
    }
}

impl Stream for Stalling {
    type Item = Result<Bytes, Error>;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        let this = &mut *self;
        if this.done {
            return Poll::Ready(None);
        }
        let dropped = this
            .read_dropped
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(at) = dropped {
            this.stop(at);
        }
        loop {
            match this.inner.as_mut().poll_next(cx) {
                Poll::Ready(Some(Ok(chunk))) if chunk.is_empty() => {}
                Poll::Ready(Some(Ok(chunk))) => {
                    this.reset();
                    return Poll::Ready(Some(Ok(chunk)));
                }
                Poll::Ready(Some(Err(error))) => {
                    this.finish();
                    return Poll::Ready(Some(Err(hop2_failed(
                        &error,
                        &this.origin,
                        Phase::Receiving,
                    ))));
                }
                Poll::Ready(None) => {
                    this.finish();
                    return Poll::Ready(None);
                }
                Poll::Pending => break,
            }
        }
        let rest = this.limit.saturating_sub(this.waited);
        let (timer, _) = this.timer.get_or_insert_with(|| {
            (
                Box::pin(tokio::time::sleep(rest)),
                tokio::time::Instant::now(),
            )
        });
        match timer.as_mut().poll(cx) {
            Poll::Ready(()) => {
                this.finish();
                Poll::Ready(Some(Err(stalled(
                    &this.origin,
                    Phase::Receiving,
                    Some(this.limit),
                ))))
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

impl UploadsService<'_> {
    /// Downloads a file Fizzy serves behind an authenticated URL: a rich-text attachment's
    /// `url` (a path, `/{account}/rails/active_storage/blobs/redirect/…`), an export's
    /// `download_url`, or any other blob URL on the API. The URL names its account; this
    /// scope's is not added. Answers the [`DownloadResult`], whose body streams the file.
    ///
    /// `url` is a path beginning with a single `/`, resolved against the base URL, or an absolute
    /// `http` or `https` URL, whose origin is replaced by the base URL's (its path and query
    /// are kept, its fragment dropped). Anything else is a `usage` error before any request.
    ///
    /// **Hop 1** is an authenticated `GET` of that URL with the client's credentials and
    /// `User-Agent` alone: no JSON headers, no request options, no response cache, no redirect
    /// followed. It is resent on a network failure and on 429, 502, 503 and 504 under the
    /// client's retry settings (`Retry-After` honoured up to its ceiling); a 500 is not, and is
    /// not retryable. On the shipped client, [`ClientBuilder::timeout`] bounds it until its answer
    /// has come; a client named with [`ClientBuilder::http_client`] keeps its own timeouts. Under a
    /// request executor it is one `execute`, whose retry policy excludes 500; an executor that
    /// followed the redirect itself has fetched the file. A [`Client::default_executor`] sends it
    /// as the client it came from would, timeout included, then holds a file it answers itself
    /// in memory, up to that client's response size cap. The request hooks see it at the URL's
    /// origin alone.
    ///
    /// A redirect is hop 2's target. A redirect to Fizzy's sign-in is `auth_required`. A
    /// `Location` that is missing, doesn't parse, carries a username or password, or isn't
    /// `https` (plain `http` only where the client allows it for its base URL) is an
    /// `api_error` with the redirect's status that renders none of it. A 2xx is the file itself.
    /// Any other status is mapped as for any request.
    ///
    /// **Hop 2** is one `GET` of the redirect's target on the client an upload's storage PUT goes
    /// out on ([`ClientBuilder::storage_http_client`]'s, else the shipped one), whatever its
    /// origin, with the `User-Agent` alone: no credentials, executor or hooks. It is never resent
    /// and follows no redirect (an `api_error`, "redirect N on the signed download hop is not
    /// followed"). Any other non-2xx is an `api_error`, "download failed with status N", whose
    /// body is not read.
    ///
    /// Hop 2 is bounded wherever no bytes move, never as a whole: the shipped storage client
    /// has 40 seconds to connect, and on any client the download allows two minutes from the
    /// request going out until the answer, and two minutes for each read of the body to get a
    /// byte. Time between your reads is not counted. A stall is a retryable `network` error whose
    /// [`Error::is_timeout`] is true and whose hint names the phase and the storage origin, from
    /// this call or from a read of the body. No error, hook or log line renders the target past
    /// its origin.
    ///
    /// ```no_run
    /// # async fn example(account: fizzy_sdk::AccountClient) -> Result<(), fizzy_sdk::Error> {
    /// let mut file = account
    ///     .uploads()
    ///     .download("/999/rails/active_storage/blobs/redirect/abc/report.pdf")
    ///     .await?;
    /// while let Some(chunk) = file.body.chunk().await? {
    ///     // write chunk to file.filename
    /// #   let _ = chunk;
    /// }
    /// # Ok(())
    /// # }
    /// ```
    ///
    /// [`ClientBuilder::timeout`]: crate::ClientBuilder::timeout
    /// [`Client::default_executor`]: crate::Client::default_executor
    /// [`ClientBuilder::http_client`]: crate::ClientBuilder::http_client
    /// [`ClientBuilder::storage_http_client`]: crate::ClientBuilder::storage_http_client
    pub async fn download(&self, url: &str) -> Result<DownloadResult, Error> {
        let client = self.scope().client();
        let target = download_url(&client.shared.base_url, url)?;
        let filename = filename(&target);
        let answer = if let Some(executor) = &client.shared.executor {
            Box::pin(hop1_executor(client, executor.as_ref(), &target)).await?
        } else {
            let operation = hop1_operation(client, &target)?;
            match Box::pin(hop1(client, &operation, &target)).await? {
                Hop1::Answer(answer) => answer,
                Hop1::Refused { error, .. } => return Err(error),
            }
        };
        if answer.status.is_success() {
            let content_type = answer
                .headers
                .get(CONTENT_TYPE)
                .and_then(|value| value.to_str().ok())
                .filter(|value| !value.is_empty())
                .map(str::to_string);
            let content_length = answer
                .headers
                .get(CONTENT_LENGTH)
                .and_then(|value| value.to_str().ok())
                .and_then(|value| value.trim().parse::<u64>().ok())
                .or_else(|| answer.body.content_length());
            return Ok(DownloadResult {
                body: answer.body,
                content_type,
                content_length,
                filename,
            });
        }
        drop(answer.body);
        let next = location(client, &target, answer.status, &answer.headers)?;
        Box::pin(hop2(client, &next, filename)).await
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    fn base() -> Url {
        Url::parse("https://fizzy.example/").unwrap()
    }

    #[test]
    fn a_path_or_an_absolute_url_lands_on_the_base_origin() {
        for (raw, want) in [
            (
                "/999/a/b.pdf?disposition=attachment#x",
                "https://fizzy.example/999/a/b.pdf?disposition=attachment",
            ),
            (
                "/999/q3%20report.pdf",
                "https://fizzy.example/999/q3%20report.pdf",
            ),
            (
                "https://elsewhere.example/999/x?y=1#f",
                "https://fizzy.example/999/x?y=1",
            ),
            (
                "HTTP://u:p@elsewhere.example:8443/999/x",
                "https://fizzy.example/999/x",
            ),
        ] {
            assert_eq!(download_url(&base(), raw).unwrap().as_str(), want, "{raw}");
        }
    }

    #[test]
    fn anything_else_is_a_usage_error() {
        for raw in [
            "",
            "//evil.example/x",
            "/\\evil.example/x",
            "/\t/evil.example/x",
            "/x\n",
            "relative/path",
            "ftp://host/x",
            "mailto:a@b",
            "https:///nohost",
            "http:/x",
            "https://",
            "javascript:alert(1)",
        ] {
            let error = download_url(&base(), raw).unwrap_err();
            assert_eq!(error.code(), ErrorCode::Usage, "{raw:?}");
        }
    }

    #[test]
    fn the_filename_is_the_last_segment_decoded() {
        for (raw, want) in [
            (
                "https://f.example/1/rails/active_storage/blobs/redirect/s/a%20b.png?disposition=attachment",
                "a b.png",
            ),
            ("https://f.example/", "download"),
            ("https://f.example/y/", "y"),
            ("https://f.example/1/export.zip", "export.zip"),
            ("https://f.example/1/%FF", "%FF"),
            ("https://f.example/1/%2E%2E", "download"),
            ("https://f.example/1/%2e%2e%2fetc%2fpasswd", "download"),
            ("https://f.example/1/..%5Cwin.ini", "download"),
            ("https://f.example/1/a%20b.png", "a b.png"),
            // The URL parser resolves dot segments first: "/.." is "/", and "/1/x/.." is "/1/".
            ("https://f.example/..", "download"),
            ("https://f.example/1/x/..", "1"),
        ] {
            assert_eq!(filename(&Url::parse(raw).unwrap()), want, "{raw}");
        }
    }
}
