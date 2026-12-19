//! The one error type every call answers with, its categories and their exit codes.

use std::fmt;

use serde::de::DeserializeOwned;

use crate::consistency::Freshness;
use crate::http::{HeaderMap, Method, StatusCode};

/// The call succeeded.
pub const EXIT_OK: i32 = 0;
/// Invalid arguments or flags.
pub const EXIT_USAGE: i32 = 1;
/// Resource not found.
pub const EXIT_NOT_FOUND: i32 = 2;
/// Not authenticated.
pub const EXIT_AUTH: i32 = 3;
/// Access denied.
pub const EXIT_FORBIDDEN: i32 = 4;
/// Rate limited (429).
pub const EXIT_RATE_LIMIT: i32 = 5;
/// Connection, DNS or timeout failure.
pub const EXIT_NETWORK: i32 = 6;
/// The server returned an error.
pub const EXIT_API: i32 = 7;
/// A name matched more than one record.
pub const EXIT_AMBIGUOUS: i32 = 8;
/// The server rejected the contents of the request (422).
pub const EXIT_VALIDATION: i32 = 9;
/// A cache-only read that nothing stored could answer, basecamp-sdk's code for `cache_miss`.
pub const EXIT_CACHE_MISS: i32 = 11;

/// The most of a failure's body an error keeps, mirroring Go's `MaxErrorBodyBytes`. A body
/// past it is kept up to the bound and no further: an error is diagnostic, and a server
/// answering a refusal with a megabyte of anything has said everything useful long before.
pub const MAX_ERROR_BODY_BYTES: usize = 10 * 1024;

/// The most of a server's own message an error's hint carries, mirroring Go's
/// `MaxErrorMessageBytes`. A longer one is cut and ends in `...`.
pub const MAX_ERROR_MESSAGE_BYTES: usize = 500;

/// Machine-readable error categories, shared with the other Fizzy SDKs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum ErrorCode {
    /// The call was built wrong: a bad argument, a plain-HTTP endpoint, a missing account.
    Usage,
    /// 404.
    NotFound,
    /// 401, or no credentials to send.
    AuthRequired,
    /// 403.
    Forbidden,
    /// 429, or the client's own rate limiter.
    RateLimit,
    /// No answer came back: connection, DNS, timeout, cancellation.
    Network,
    /// The server answered with a failure the other codes do not name, including every 5xx,
    /// and the calls the SDK refused for itself — see [`Error::refusal`].
    ApiError,
    /// 422.
    Validation,
    /// A name matched more than one record.
    Ambiguous,
    /// A cache-only read (`Cache-Control: only-if-cached`) that nothing stored could
    /// answer: a request executor's `ExecutorError::CacheMiss`, or a 504 answering such a
    /// request. Never retryable: the request asked not to reach Fizzy, and a resend cannot
    /// change the answer.
    CacheMiss,
    /// A read under [`FreshnessMode::Require`](crate::FreshnessMode::Require) whose
    /// response the server did not confirm reflects the client's writes (README,
    /// "Read-your-writes tokens"): [`Error::freshness`] says what it answered instead.
    /// Never retryable; exits 7.
    NotConfirmed,
    /// A keyed create the server refused in a way that leaves unknown whether it happened
    /// (README, "Idempotency keys"): a 409 `idempotency_outcome_unknown` or
    /// `idempotency_unreplayable`, or a 410 `idempotency_key_expired`.
    /// [`Error::idempotency_key`] names the key the request sent, so the create can be
    /// checked, or resent under the same key. Never retryable; exits 7.
    OutcomeUnknown,
}

impl ErrorCode {
    /// The code as the other SDKs spell it: `auth_required`, `rate_limit`.
    pub fn as_str(&self) -> &'static str {
        match self {
            ErrorCode::Usage => "usage",
            ErrorCode::NotFound => "not_found",
            ErrorCode::AuthRequired => "auth_required",
            ErrorCode::Forbidden => "forbidden",
            ErrorCode::RateLimit => "rate_limit",
            ErrorCode::Network => "network",
            ErrorCode::ApiError => "api_error",
            ErrorCode::Validation => "validation",
            ErrorCode::Ambiguous => "ambiguous",
            ErrorCode::CacheMiss => "cache_miss",
            ErrorCode::NotConfirmed => "not_confirmed",
            ErrorCode::OutcomeUnknown => "outcome_unknown",
        }
    }

    /// The process exit status a command should end with for this category.
    pub fn exit_code(&self) -> i32 {
        match self {
            ErrorCode::Usage => EXIT_USAGE,
            ErrorCode::NotFound => EXIT_NOT_FOUND,
            ErrorCode::AuthRequired => EXIT_AUTH,
            ErrorCode::Forbidden => EXIT_FORBIDDEN,
            ErrorCode::RateLimit => EXIT_RATE_LIMIT,
            ErrorCode::Network => EXIT_NETWORK,
            ErrorCode::ApiError | ErrorCode::NotConfirmed | ErrorCode::OutcomeUnknown => EXIT_API,
            ErrorCode::Validation => EXIT_VALIDATION,
            ErrorCode::Ambiguous => EXIT_AMBIGUOUS,
            ErrorCode::CacheMiss => EXIT_CACHE_MISS,
        }
    }
}

impl fmt::Display for ErrorCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// A call the SDK turned away itself, before anything was sent. It shares
/// [`ErrorCode::ApiError`] or [`ErrorCode::RateLimit`] with the server's own refusals and
/// is told apart by carrying no HTTP status and one of these.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Refusal {
    /// The scope's circuit breaker is open. See [`crate::resilience`].
    CircuitOpen,
    /// The scope already has as many calls in flight as its bulkhead allows.
    BulkheadFull,
    /// The client's own rate limiter has no token to spend.
    RateLimited,
}

/// The error every SDK call can answer with.
// Each flag is an independent fact a caller asks about by name; an enum of them would
// make no combination clearer.
#[allow(clippy::struct_excessive_bools)]
pub struct Error {
    code: ErrorCode,
    message: String,
    hint: Option<String>,
    http_status: Option<u16>,
    retryable: bool,
    request_id: Option<String>,
    refusal: Option<Refusal>,
    cancelled: bool,
    /// The transport gave up waiting for an answer. See [`Error::is_timeout`].
    timeout: bool,
    /// The cause is the box a request executor returned as `ExecutorError::Other`: what
    /// [`Error::executor_error`] reads, and what neither `Display` nor `Debug` renders.
    executor_cause: bool,
    source: Option<Box<dyn std::error::Error + Send + Sync>>,
    response_too_large: bool,
    /// A transport failure before the request left: the connection was never made, so the
    /// server cannot have run it. See [`Error::never_sent`].
    not_sent: bool,
    /// What only some errors carry, behind one pointer: inline, every `Result` in the
    /// crate would pass clippy's `result_large_err` bound.
    extras: Option<Box<Extras>>,
}

/// The rarer parts of an [`Error`].
#[derive(Debug, Default)]
struct Extras {
    /// What Fizzy answered the failure with, kept whole so a caller can read the server's
    /// own account of the refusal. See [`Error::body`].
    body: Option<Box<[u8]>>,
    /// What a `not_confirmed` read's response said instead of `fresh` (README,
    /// "Read-your-writes tokens").
    freshness: Option<Freshness>,
    /// The `Idempotency-Key` a keyed create sent, on any error it failed with (README,
    /// "Idempotency keys").
    idempotency_key: Option<String>,
}

impl Error {
    /// An error of a category, with a message.
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Error {
        Error {
            code,
            message: message.into(),
            hint: None,
            http_status: None,
            retryable: false,
            request_id: None,
            refusal: None,
            cancelled: false,
            timeout: false,
            executor_cause: false,
            source: None,
            response_too_large: false,
            not_sent: false,
            extras: None,
        }
    }

    /// The call was built wrong.
    pub fn usage(message: impl Into<String>) -> Error {
        Error::new(ErrorCode::Usage, message)
    }

    /// The call was built wrong, and here is what to do about it.
    pub fn usage_with_hint(message: impl Into<String>, hint: impl Into<String>) -> Error {
        Error::usage(message).with_hint(hint)
    }

    /// A record that is not there.
    pub fn not_found(resource: &str, identifier: impl fmt::Display) -> Error {
        Error::new(
            ErrorCode::NotFound,
            format!("{resource} not found: {identifier}"),
        )
        .with_status(404)
    }

    /// Credentials missing or refused.
    pub fn auth(message: impl Into<String>) -> Error {
        Error::new(ErrorCode::AuthRequired, message).with_status(401)
    }

    /// Access denied.
    pub fn forbidden(message: impl Into<String>) -> Error {
        Error::new(ErrorCode::Forbidden, message).with_status(403)
    }

    /// Access denied for want of scope, as a write answered 403 usually is.
    pub fn forbidden_scope() -> Error {
        Error::forbidden("Access denied: insufficient scope")
            .with_hint("Re-authenticate with full scope")
    }

    /// The rate-limit error a caller raises for itself, worded the way the other SDKs word
    /// theirs: "Rate limited". A 429 that came back from Fizzy reads "rate limited - try
    /// again later" instead — see [`Error::from_response`].
    pub fn rate_limit(retry_after: Option<u64>) -> Error {
        Error::new(ErrorCode::RateLimit, "Rate limited")
            .with_hint(retry_hint(retry_after))
            .with_status(429)
            .retryable()
    }

    /// The client's own rate limiter refused a call, so nothing was sent.
    pub fn rate_limited() -> Error {
        Error::new(ErrorCode::RateLimit, "rate limit exceeded").refusing_as(Refusal::RateLimited)
    }

    /// The scope's circuit breaker is open, so the SDK refused the call itself.
    pub fn circuit_open() -> Error {
        Error::new(ErrorCode::ApiError, "circuit breaker is open").refusing_as(Refusal::CircuitOpen)
    }

    /// The scope already has as many calls in flight as its bulkhead allows.
    pub fn bulkhead_full() -> Error {
        Error::new(ErrorCode::ApiError, "bulkhead is full").refusing_as(Refusal::BulkheadFull)
    }

    /// The caller dropped the future before it finished — a `tokio::time::timeout` that
    /// expired, a `select!` that took another branch. Nobody is waiting for this error: it
    /// is what the operation hooks are told the call ended as, so the bookkeeping every
    /// layer keeps per operation is closed out rather than left open.
    ///
    /// It is a [`ErrorCode::Network`] because that is what a call that never got an answer
    /// is. It is not retryable: there is nobody left to answer. It does not count against
    /// the circuit breaker — a deadline the caller chose says nothing about Fizzy.
    pub fn cancelled() -> Error {
        Error {
            cancelled: true,
            ..Error::new(ErrorCode::Network, "operation cancelled")
        }
    }

    /// No answer came back.
    pub fn network(source: impl std::error::Error + Send + Sync + 'static) -> Error {
        Error::new(ErrorCode::Network, "Network error")
            .with_hint(source.to_string())
            .retryable()
            .with_source(source)
    }

    /// No answer came back in the transport's own time. Retryable, and told apart from
    /// other transport failures by [`Error::is_timeout`].
    pub fn network_timeout(source: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> Error {
        let source = source.into();
        Error {
            timeout: true,
            hint: Some(source.to_string()),
            source: Some(source),
            ..Error::new(ErrorCode::Network, "Network error").retryable()
        }
    }

    /// A cache-only read that nothing stored could answer: `cache_miss`, not retryable,
    /// with no HTTP status.
    pub fn cache_miss() -> Error {
        Error::new(
            ErrorCode::CacheMiss,
            "cache miss: nothing stored answers this cache-only request",
        )
    }

    /// What a request executor's `ExecutorError::Other` surfaces as: a `network` error
    /// that owns the executor's box, unopened, as its cause. Neither `Display` nor `Debug`
    /// renders the cause: its message is the app's, and may name a credential.
    ///
    /// Not retryable: the error is the app's, and whether its own failure is worth another
    /// try is the app's to say, through the box it gets back from [`Error::executor_error`].
    /// The `network` code is only the slot Rust's one error type has for it; the SDK adds
    /// no classification of its own.
    pub(crate) fn from_executor(cause: Box<dyn std::error::Error + Send + Sync>) -> Error {
        Error {
            executor_cause: true,
            source: Some(cause),
            ..Error::new(ErrorCode::Network, "Network error")
        }
    }

    /// The error an app's request executor returned as `ExecutorError::Other`, when this
    /// error carries one: the same box, for `downcast_ref` to the executor's own type.
    /// `None` for every other error, a cause chained by anything else included.
    ///
    /// ```
    /// # fn check(error: &fizzy_sdk::Error) {
    /// if let Some(io) = error
    ///     .executor_error()
    ///     .and_then(|cause| cause.downcast_ref::<std::io::Error>())
    /// {
    ///     eprintln!("the app's own networking failed: {io}");
    /// }
    /// # }
    /// ```
    pub fn executor_error(&self) -> Option<&(dyn std::error::Error + Send + Sync + 'static)> {
        if self.executor_cause {
            self.source.as_deref()
        } else {
            None
        }
    }

    /// The server answered with a failure.
    pub fn api(status: u16, message: impl Into<String>) -> Error {
        Error::new(ErrorCode::ApiError, message).with_status(status)
    }

    /// A body the client refused to read, because reading it whole is what the caller
    /// would have gone on to do. It carries no HTTP status of its own: the answer never
    /// arrived in full, so there is nothing to report about it but the refusal.
    pub fn response_too_large(limit: usize, method: &Method, path: &str) -> Error {
        Error {
            response_too_large: true,
            ..Error::new(
                ErrorCode::ApiError,
                format!("{method} {path}: response body exceeds {limit} bytes"),
            )
        }
    }

    /// Puts a failure to read the body behind the error a status maps to, so a non-2xx
    /// answer whose body broke off still reports the status the answer carried.
    pub(crate) fn refusing(mut self, refusal: Error) -> Error {
        self.response_too_large = refusal.response_too_large;
        if self.hint.is_none() {
            self.hint = Some(refusal.to_string());
        }
        self.with_source(refusal)
    }

    /// The messages the server itself produced, joined. With none of them the error still
    /// says something: "validation error".
    pub fn validation(messages: &[String]) -> Error {
        let mut message = messages.join("; ");
        if message.is_empty() {
            message = "validation error".to_string();
        }
        Error::new(ErrorCode::Validation, message).with_status(422)
    }

    /// A name that matched more than one record. Up to five matches are named in the hint;
    /// beyond that the only useful advice is to narrow the search.
    pub fn ambiguous(resource: &str, matches: &[String]) -> Error {
        let hint = match matches.len() {
            1..=5 => format!("Did you mean: {}", matches.join(", ")),
            _ => "Be more specific".to_string(),
        };
        Error::new(ErrorCode::Ambiguous, format!("Ambiguous {resource}")).with_hint(hint)
    }

    /// Wraps an error from outside the SDK as an API error that reads the way the original
    /// did, for the callers that have to answer with this type and nothing better fits.
    pub fn from_std(source: impl std::error::Error + Send + Sync + 'static) -> Error {
        Error::new(ErrorCode::ApiError, source.to_string()).with_source(source)
    }

    /// Maps a non-2xx response onto the SDK's error vocabulary. The hint carries whatever
    /// message the server put in the body, when it sent one, and the body itself is kept on
    /// the error for a caller that needs more of it than a hint — see [`Error::body`].
    pub fn from_response(
        status: StatusCode,
        method: &Method,
        headers: &HeaderMap,
        body: &[u8],
    ) -> Error {
        let error = match status.as_u16() {
            401 => Error::auth("Authentication failed"),
            403 if method != Method::GET => Error::forbidden_scope(),
            403 => Error::forbidden("Access denied"),
            404 => Error::new(ErrorCode::NotFound, "Resource not found").with_status(404),
            422 => Error::new(ErrorCode::Validation, validation_message(body)).with_status(422),
            429 => Error::new(ErrorCode::RateLimit, "Rate limited - try again later")
                .with_hint(retry_hint(retry_after_seconds(headers)))
                .with_status(429)
                .retryable(),
            code => {
                let error = Error::api(code, format!("API error: {status}"));
                if status.is_server_error() {
                    match retry_after_seconds(headers) {
                        Some(seconds) => error.with_hint(retry_hint(Some(seconds))).retryable(),
                        None => error.retryable(),
                    }
                } else {
                    error
                }
            }
        };
        let error = match headers
            .get("x-request-id")
            .and_then(|value| value.to_str().ok())
        {
            Some(request_id) => error.with_request_id(request_id),
            None => error,
        };
        // A 422's message is already the server's account (validation_message), so it
        // takes no hint that would repeat it.
        let mut error = match (error.hint.is_none() && status != 422, server_message(body)) {
            (true, Some(message)) => error.with_hint(message),
            _ => error,
        };
        if !body.is_empty() {
            let kept = body.len().min(MAX_ERROR_BODY_BYTES);
            error.extras_mut().body = Some(Box::from(&body[..kept]));
        }
        error
    }

    /// Adds advice.
    pub fn with_hint(mut self, hint: impl Into<String>) -> Error {
        self.hint = Some(hint.into());
        self
    }

    /// Records the HTTP status.
    pub fn with_status(mut self, status: u16) -> Error {
        self.http_status = Some(status);
        self
    }

    /// Records the server's request id.
    pub fn with_request_id(mut self, request_id: impl Into<String>) -> Error {
        self.request_id = Some(request_id.into());
        self
    }

    /// Records what caused this.
    pub fn with_source(mut self, source: impl std::error::Error + Send + Sync + 'static) -> Error {
        self.source = Some(Box::new(source));
        self.executor_cause = false;
        self
    }

    /// The same error as `cache_miss` when it answers a cache-only request with 504: the
    /// status is kept, and it is not retryable.
    pub(crate) fn answering_only_if_cached(mut self, only_if_cached: bool) -> Error {
        if only_if_cached && self.http_status == Some(504) {
            self.code = ErrorCode::CacheMiss;
            self.message = "cache miss: nothing stored answers this cache-only request".into();
            self.retryable = false;
        }
        self
    }

    /// Marks the call as worth resending.
    pub fn retryable(mut self) -> Error {
        self.retryable = true;
        self
    }

    /// The same error, not worth resending.
    pub(crate) fn not_retryable(mut self) -> Error {
        self.retryable = false;
        self
    }

    /// A read under [`FreshnessMode::Require`](crate::FreshnessMode::Require) the server
    /// did not confirm fresh: `not_confirmed`, carrying what it answered and the response's
    /// status, never retryable.
    pub(crate) fn not_confirmed(freshness: Freshness, status: Option<u16>) -> Error {
        let mut error = Error::new(
            ErrorCode::NotConfirmed,
            format!("read not confirmed fresh: the server answered freshness {freshness}"),
        );
        error.http_status = status;
        error.extras_mut().freshness = Some(freshness);
        error
    }

    /// A keyed create's refusal that leaves its outcome unknown, built from the error the
    /// status mapped to: `outcome_unknown`, never retryable, carrying the status, the
    /// server's message, the request id, the body and the key the request sent.
    pub(crate) fn outcome_unknown(mapped: &Error, key: &str) -> Error {
        let message = mapped
            .body()
            .and_then(server_message)
            .unwrap_or_else(|| "the create may or may not have happened".to_string());
        let mut error = Error::new(ErrorCode::OutcomeUnknown, message)
            .with_hint("check whether it happened, or resend it under the same Idempotency-Key");
        error.http_status = mapped.http_status;
        error.request_id.clone_from(&mapped.request_id);
        error.extras_mut().body = mapped.body().map(Box::from);
        error.extras_mut().idempotency_key = Some(key.to_string());
        error
    }

    /// The same error carrying the `Idempotency-Key` a keyed create sent, unless it already
    /// carries one.
    pub(crate) fn with_idempotency_key(mut self, key: &str) -> Error {
        let extras = self.extras_mut();
        if extras.idempotency_key.is_none() {
            extras.idempotency_key = Some(key.to_string());
        }
        self
    }

    /// The same error marked as a transport failure before the request left: a connection
    /// never made, so a create it carried cannot have happened and sends no probe.
    pub(crate) fn never_sent(mut self) -> Error {
        self.not_sent = true;
        self
    }

    /// Whether this transport failure happened before the request left.
    pub(crate) fn is_never_sent(&self) -> bool {
        self.not_sent
    }

    fn extras_mut(&mut self) -> &mut Extras {
        self.extras.get_or_insert_with(Box::default)
    }

    fn refusing_as(mut self, refusal: Refusal) -> Error {
        self.refusal = Some(refusal);
        self
    }

    /// The category.
    pub fn code(&self) -> ErrorCode {
        self.code
    }

    /// What the response said in place of `Freshness: fresh`, on a `not_confirmed` error
    /// (README, "Read-your-writes tokens"); `None` on every other error.
    pub fn freshness(&self) -> Option<Freshness> {
        self.extras.as_ref().and_then(|extra| extra.freshness)
    }

    /// The `Idempotency-Key` the request sent, on an error a create (a POST the model does
    /// not mark idempotent) failed with: the caller's, or the one the SDK minted for the call
    /// (README, "Idempotency keys"). A create resent by hand under it, within the server's
    /// window, cannot happen twice. Always set on [`ErrorCode::OutcomeUnknown`]; `None` on
    /// every error of any other request.
    pub fn idempotency_key(&self) -> Option<&str> {
        self.extras
            .as_ref()
            .and_then(|extra| extra.idempotency_key.as_deref())
    }

    /// Whether the error is of this category.
    pub fn is_code(&self, code: ErrorCode) -> bool {
        self.code == code
    }

    /// The process exit status a command should end with for this error.
    pub fn exit_code(&self) -> i32 {
        self.code.exit_code()
    }

    /// What went wrong.
    pub fn message(&self) -> &str {
        &self.message
    }

    /// What to do about it, when there is advice.
    pub fn hint(&self) -> Option<&str> {
        self.hint.as_deref()
    }

    /// The HTTP status, when the server answered.
    pub fn http_status(&self) -> Option<u16> {
        self.http_status
    }

    /// Whether resending would be worth trying.
    pub fn is_retryable(&self) -> bool {
        self.retryable
    }

    /// The server's `X-Request-Id`, when it sent one.
    pub fn request_id(&self) -> Option<&str> {
        self.request_id.as_deref()
    }

    /// Which of the SDK's own layers turned the call away, when one did.
    pub fn refusal(&self) -> Option<Refusal> {
        self.refusal
    }

    /// The caller gave up on the call before it finished. See [`Error::cancelled`].
    pub fn is_cancelled(&self) -> bool {
        self.cancelled
    }

    /// The transport, or a request executor, gave up waiting for an answer.
    pub fn is_timeout(&self) -> bool {
        self.timeout
    }

    /// The answer was longer than the client will hold in memory, whether that refusal is
    /// the error itself or sits behind the status the answer carried.
    pub fn is_response_too_large(&self) -> bool {
        self.response_too_large
    }

    /// What Fizzy answered the failure with, up to [`MAX_ERROR_BODY_BYTES`]. A 422 describes
    /// the fields it objected to in the body, and this is where that account is kept. It is
    /// `None` when the answer carried no body, when the SDK raised the error itself, and
    /// when the body was too long to read.
    pub fn body(&self) -> Option<&[u8]> {
        self.extras.as_ref()?.body.as_deref()
    }

    /// The failure body read as `T`, or `None` when there is no body or it does not read as
    /// one.
    pub fn body_json<T: DeserializeOwned>(&self) -> Option<T> {
        serde_json::from_slice(self.body()?).ok()
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.hint {
            Some(hint) => write!(f, "{}: {hint}", self.message),
            None => f.write_str(&self.message),
        }
    }
}

/// Every field, but an executor's own error only by name: its message is the app's.
impl fmt::Debug for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let source: Option<&dyn fmt::Debug> = match &self.source {
            Some(_) if self.executor_cause => Some(&"<the request executor's own error>"),
            Some(source) => Some(source),
            None => None,
        };
        f.debug_struct("Error")
            .field("code", &self.code)
            .field("message", &self.message)
            .field("hint", &self.hint)
            .field("http_status", &self.http_status)
            .field("retryable", &self.retryable)
            .field("request_id", &self.request_id)
            .field("refusal", &self.refusal)
            .field("cancelled", &self.cancelled)
            .field("timeout", &self.timeout)
            .field("source", &source)
            .field("response_too_large", &self.response_too_large)
            .field(
                "body",
                &self
                    .extras
                    .as_ref()
                    .and_then(|extras| extras.body.as_deref()),
            )
            .field("not_sent", &self.not_sent)
            .field("freshness", &self.freshness())
            .field("idempotency_key", &self.idempotency_key())
            .finish()
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        self.source
            .as_deref()
            .map(|source| source as &(dyn std::error::Error + 'static))
    }
}

impl From<serde_json::Error> for Error {
    fn from(error: serde_json::Error) -> Error {
        Error::new(ErrorCode::ApiError, "unexpected JSON")
            .with_hint(error.to_string())
            .with_source(error)
    }
}

impl From<url::ParseError> for Error {
    fn from(error: url::ParseError) -> Error {
        Error::usage(format!("invalid URL: {error}")).with_source(error)
    }
}

fn retry_hint(retry_after: Option<u64>) -> String {
    match retry_after {
        Some(seconds) if seconds > 0 => format!("Try again in {seconds} seconds"),
        _ => "Try again later".to_string(),
    }
}

/// The wait `Retry-After` asks for, in seconds. The header carries either a count of
/// seconds or the HTTP-date the wait is over, and a date already past asks for no wait at
/// all.
pub(crate) fn retry_after_seconds(headers: &HeaderMap) -> Option<u64> {
    let asked = headers.get("retry-after")?.to_str().ok()?.trim();
    if let Ok(seconds) = asked.parse::<i64>() {
        u64::try_from(seconds).ok()
    } else {
        seconds_until(http_date(asked)?, jiff::Timestamp::now())
    }
}

/// An RFC 2822 date as the instant it names. jiff reads a leap second (`23:59:60`) as
/// `23:59:59`, a second before the moment the date means; chrono, which this replaced,
/// read it as the second after, and a wait that ended a second early would resend before
/// the server asked. So a leap second gets its second back.
fn http_date(value: &str) -> Option<jiff::Timestamp> {
    let parsed = jiff::fmt::rfc2822::DateTimeParser::new()
        .parse_timestamp(value)
        .ok()?;
    // Offsets are whole minutes, so a parsed leap second still ends in :59.
    if parsed.as_second().rem_euclid(60) == 59 && seconds_field(value) == Some(*b"60") {
        parsed.checked_add(jiff::SignedDuration::from_secs(1)).ok()
    } else {
        Some(parsed)
    }
}

/// The seconds of an RFC 2822 date's time of day, as written. RFC 2822 lets comments and
/// folding whitespace sit inside the date (`23:59 :60`, `GMT (23:59:60)`), so comments are
/// dropped and whitespace beside a colon is closed up first; after that the time of day is
/// the only `h:mm:ss` left, since a zone carries no colon.
fn seconds_field(value: &str) -> Option<[u8; 2]> {
    let mut bare = Vec::with_capacity(value.len());
    let (mut depth, mut escaped) = (0usize, false);
    for &b in value.as_bytes() {
        if depth > 0 {
            match b {
                _ if escaped => escaped = false,
                b'\\' => escaped = true,
                b'(' => depth += 1,
                b')' => depth -= 1,
                _ => {}
            }
        } else if b == b'(' {
            depth = 1;
            bare.push(b' ');
        } else {
            bare.push(b);
        }
    }
    // One pass: a run of whitespace is held until the next byte shows whether a colon sits
    // on either side of it, and dropped if one does.
    let mut closed: Vec<u8> = Vec::with_capacity(bare.len());
    let mut pending = false;
    for &b in &bare {
        if b.is_ascii_whitespace() {
            pending = true;
            continue;
        }
        if pending && b != b':' && closed.last().is_some_and(|&c| c != b':') {
            closed.push(b' ');
        }
        pending = false;
        closed.push(b);
    }
    closed.split(u8::is_ascii_whitespace).find_map(|token| {
        let mut parts = token.split(|&b| b == b':');
        match (parts.next(), parts.next(), parts.next(), parts.next()) {
            (Some(h), Some(m), Some(&[s1, s2]), None)
                if (1..=2).contains(&h.len())
                    && h.iter().all(u8::is_ascii_digit)
                    && m.len() == 2
                    && m.iter().all(u8::is_ascii_digit)
                    && s1.is_ascii_digit()
                    && s2.is_ascii_digit() =>
            {
                Some([s1, s2])
            }
            _ => None,
        }
    })
}

/// The whole seconds from `now` until `until`, counting a started second as one: the date
/// names the moment the wait is over, so rounding down would resend before it.
fn seconds_until(until: jiff::Timestamp, now: jiff::Timestamp) -> Option<u64> {
    let left = until.duration_since(now);
    let whole = left.as_secs();
    let started = left > jiff::SignedDuration::from_secs(whole);
    u64::try_from(if started { whole + 1 } else { whole }).ok()
}

fn server_message(body: &[u8]) -> Option<String> {
    let value: serde_json::Value = serde_json::from_slice(body).ok()?;
    let message = value
        .get("message")
        .or_else(|| value.get("error"))?
        .as_str()?;
    Some(truncate(message, MAX_ERROR_MESSAGE_BYTES))
}

/// The message for a 422. Fizzy answers one with `{"error": "..."}`, or with Rails'
/// per-field errors, `{"avatar": ["must be a JPEG, PNG, GIF, or WebP image"]}` (Fizzy's
/// docs/api/README.md, "Error Responses"). The message is the server's own non-empty
/// `error` string, then its `message` string; failing those, the field errors, each
/// `field: message, message`, joined with `; ` in sorted key order (byte order, as every
/// SDK sorts); failing that, "Validation failed". A field's value counts when it is a
/// non-empty string or a list of strings (empty strings and nulls dropped); any other value
/// is skipped. A list-valued `message` or `error` is a field like any other. The whole
/// is cut to [`MAX_ERROR_MESSAGE_BYTES`].
fn validation_message(body: &[u8]) -> String {
    let message = match serde_json::from_slice::<serde_json::Value>(body) {
        Ok(serde_json::Value::Object(fields)) => {
            let server = ["error", "message"]
                .iter()
                .find_map(|key| fields.get(*key)?.as_str().filter(|s| !s.is_empty()));
            server.map_or_else(|| field_errors(&fields), str::to_string)
        }
        _ => String::new(),
    };
    if message.is_empty() {
        "Validation failed".to_string()
    } else {
        truncate(&message, MAX_ERROR_MESSAGE_BYTES)
    }
}

/// Rails' field errors, each `field: message, message`, joined with `; ` in sorted key
/// order; empty when no field has a usable message.
fn field_errors(fields: &serde_json::Map<String, serde_json::Value>) -> String {
    let mut names: Vec<&String> = fields.keys().collect();
    names.sort();
    let parts: Vec<String> = names
        .into_iter()
        .filter_map(|name| {
            let messages = field_messages(&fields[name.as_str()]);
            (!messages.is_empty()).then(|| format!("{name}: {}", messages.join(", ")))
        })
        .collect();
    parts.join("; ")
}

/// A field's messages: one non-empty string, or a list of strings and nulls.
fn field_messages(value: &serde_json::Value) -> Vec<&str> {
    match value {
        serde_json::Value::String(message) if !message.is_empty() => vec![message.as_str()],
        serde_json::Value::Array(items)
            if items.iter().all(|item| item.is_string() || item.is_null()) =>
        {
            items
                .iter()
                .filter_map(serde_json::Value::as_str)
                .filter(|message| !message.is_empty())
                .collect()
        }
        _ => Vec::new(),
    }
}

/// Cuts a message to `limit` characters, saying so with a trailing `...`, the way Go's
/// `truncateString` does.
pub(crate) fn truncate(message: &str, limit: usize) -> String {
    if message.chars().count() <= limit {
        message.to_string()
    } else {
        let kept: String = message.chars().take(limit.saturating_sub(3)).collect();
        format!("{kept}...")
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use jiff::{SignedDuration, Timestamp};

    fn at(millis: i64) -> Timestamp {
        Timestamp::from_millisecond(1_700_000_000_000 + millis).unwrap()
    }

    #[test]
    fn a_started_second_counts_as_a_whole_one() {
        assert_eq!(seconds_until(at(2_000), at(0)), Some(2));
        assert_eq!(seconds_until(at(2_000), at(50)), Some(2));
        assert_eq!(seconds_until(at(2_000), at(1_050)), Some(1));
        assert_eq!(seconds_until(at(2_000), at(1_999)), Some(1));
        assert_eq!(
            seconds_until(at(2_000), at(0) - SignedDuration::from_nanos(1)),
            Some(3)
        );
    }

    #[test]
    fn a_date_already_past_asks_for_no_wait() {
        assert_eq!(seconds_until(at(0), at(0)), Some(0));
        assert_eq!(seconds_until(at(0), at(500)), Some(0));
        assert_eq!(seconds_until(at(0), at(1_500)), None);
    }

    #[test]
    fn retry_after_reads_seconds_and_dates() {
        let mut headers = HeaderMap::new();
        headers.insert("retry-after", "7".parse().unwrap());
        assert_eq!(retry_after_seconds(&headers), Some(7));
        headers.insert(
            "retry-after",
            "Wed, 21 Oct 2015 07:28:00 GMT".parse().unwrap(),
        );
        assert_eq!(retry_after_seconds(&headers), None);
        headers.insert("retry-after", "soon".parse().unwrap());
        assert_eq!(retry_after_seconds(&headers), None);
    }

    // The date forms RFC 2822 parsing accepted under chrono, which this replaced, and the
    // ones it refused. A generated differential of the two agrees on IMF-fixdate, a missing
    // weekday and numeric offsets. Where both read a date they read the same instant (a leap
    // second only once `http_date` gives its second back). Which shapes each accepts still
    // differs, in both directions, on ones an HTTP-date does not carry: zone names RFC 2822
    // does not list, out-of-range offsets, comments glued to the zone or more than one,
    // folding whitespace in odd places, and the far ends of the calendar.
    #[test]
    fn retry_after_dates_read_as_rfc_2822() {
        let parse = |s: &str| http_date(s).map(Timestamp::as_second);
        let fixdate = Some(1_445_412_480);
        assert_eq!(parse("Wed, 21 Oct 2015 07:28:00 GMT"), fixdate);
        assert_eq!(parse("21 Oct 2015 07:28:00 GMT"), fixdate);
        assert_eq!(parse("Wed, 21 Oct 2015 07:28:00 +0000"), fixdate);
        assert_eq!(parse("Wed, 21 Oct 2015 09:28:00 +0200"), fixdate);
        assert_eq!(parse("Thu, 21 Oct 2015 07:28:00 GMT"), None);
        assert_eq!(parse("Wednesday, 21-Oct-15 07:28:00 GMT"), None);
        assert_eq!(parse("Wed Oct 21 07:28:00 2015"), None);
    }

    #[test]
    fn a_leap_second_date_names_the_second_after_it() {
        let midnight = Some(1_483_228_800);
        assert_eq!(
            http_date("Sat, 31 Dec 2016 23:59:60 GMT").map(Timestamp::as_second),
            midnight
        );
        assert_eq!(
            http_date("Sat, 31 Dec 2016 23:59:59 GMT").map(Timestamp::as_second),
            Some(1_483_228_799)
        );
        // Half a second before the leap second, the wait is two whole seconds, as chrono
        // counted it, not one.
        let now = Timestamp::from_millisecond(1_483_228_798_500).unwrap();
        let until = http_date("Sat, 31 Dec 2016 23:59:60 GMT").unwrap();
        assert_eq!(seconds_until(until, now), Some(2));
        // Comments and folding whitespace may sit inside the time; only the time of day
        // decides.
        for leap in [
            "Sat, 31 Dec 2016 23:59 :60 GMT",
            "Sat, 31 Dec 2016 23: 59:60 GMT",
            "Sat, 31 Dec 2016 23:59:60 GMT (a comment)",
        ] {
            assert_eq!(
                http_date(leap).map(Timestamp::as_second),
                midnight,
                "{leap}"
            );
        }
        // A long run of folding whitespace still closes up around the colon.
        let spaced = format!("31 Dec 2016 23:59{}:60 GMT", " ".repeat(64_000));
        assert_eq!(seconds_field(&spaced), Some(*b"60"));
        for not_leap in [
            "Sat, 31 Dec 2016 23:59:59 GMT ( 1:00:60 )",
            "Sat, 31 Dec 2016 23:59:59 GMT (12:60:60)",
            "Sat, 31 Dec 2016 23:59:59 GMT (x (23:59:60))",
        ] {
            assert_eq!(
                http_date(not_leap).map(Timestamp::as_second),
                Some(1_483_228_799),
                "{not_leap}"
            );
        }
    }

    #[test]
    fn every_code_has_an_exit_status_and_a_name() {
        let codes = [
            (ErrorCode::Usage, "usage", 1),
            (ErrorCode::NotFound, "not_found", 2),
            (ErrorCode::AuthRequired, "auth_required", 3),
            (ErrorCode::Forbidden, "forbidden", 4),
            (ErrorCode::RateLimit, "rate_limit", 5),
            (ErrorCode::Network, "network", 6),
            (ErrorCode::ApiError, "api_error", 7),
            (ErrorCode::Validation, "validation", 9),
            (ErrorCode::Ambiguous, "ambiguous", 8),
            (ErrorCode::CacheMiss, "cache_miss", 11),
        ];
        for (code, name, exit) in codes {
            assert_eq!(code.as_str(), name);
            assert_eq!(code.exit_code(), exit);
        }
    }

    #[test]
    fn refusals_carry_no_status_and_say_which_layer() {
        assert_eq!(Error::circuit_open().refusal(), Some(Refusal::CircuitOpen));
        assert_eq!(
            Error::bulkhead_full().refusal(),
            Some(Refusal::BulkheadFull)
        );
        assert_eq!(Error::rate_limited().refusal(), Some(Refusal::RateLimited));
        assert_eq!(Error::rate_limited().code(), ErrorCode::RateLimit);
        assert_eq!(Error::circuit_open().http_status(), None);
        assert_eq!(Error::api(500, "boom").refusal(), None);
    }
}
