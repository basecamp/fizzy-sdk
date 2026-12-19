//! A request that has not been sent yet, and the retry policy it carries.

use std::borrow::Cow;
use std::fmt::Display;
use std::time::Duration;

use bytes::Bytes;
use serde::Serialize;
use url::Url;

use crate::error::Error;
use crate::http::{HeaderName, HeaderValue, Method};
use crate::observability::OperationInfo;
use crate::request_options::{Carried, RequestOptions};
use crate::route::Route;

/// The statuses a call is resent on when nothing more specific says: what the behavior
/// model gives every retried operation.
pub const DEFAULT_RETRY_ON: &[u16] = &[429, 500, 503];

/// How many times an operation may be sent, and how the waits between attempts grow. Every
/// operation carries one: a modelled route's comes from the behavior model, a raw call's
/// from the client, and both are held under the client's own ceilings.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct RetryPolicy {
    /// Total attempts, the first included. One means the call is never resent.
    pub attempts: u32,
    /// The first backoff, doubled after every attempt.
    pub base_delay: Duration,
    /// The statuses that are resent.
    pub retry_on: Cow<'static, [u16]>,
}

impl RetryPolicy {
    /// A call sent once and never resent.
    pub fn none() -> RetryPolicy {
        RetryPolicy {
            attempts: 1,
            base_delay: Duration::ZERO,
            retry_on: Cow::Borrowed(&[]),
        }
    }

    /// Whether an answer with this status is resent.
    pub fn retries(&self, status: u16) -> bool {
        self.attempts > 1 && self.retry_on.contains(&status)
    }
}

/// A request the client has not sent yet. Generated service methods build one from a
/// [`Route`]; [`crate::Client::request`] builds one for anything the model does not cover.
#[derive(Clone)]
// Independent per-request switches (idempotent, no_cache, as_given, skip_auth, keyed,
// probe), not states of one machine: an enum would only rename them.
#[allow(clippy::struct_excessive_bools)]
pub struct Operation {
    pub(crate) id: Cow<'static, str>,
    pub(crate) info: OperationInfo,
    pub(crate) method: Method,
    pub(crate) path: String,
    pub(crate) url: Option<Url>,
    pub(crate) query: Vec<(String, String)>,
    pub(crate) headers: Vec<(HeaderName, HeaderValue)>,
    pub(crate) body: Option<Body>,
    pub(crate) idempotent: bool,
    /// `None` until the client sends it, when the client's defaults and ceilings are
    /// applied; `Some` once the route or the caller has said.
    pub(crate) retry: Option<RetryPolicy>,
    pub(crate) no_cache: bool,
    /// Query parameters the walk requires that a page sibling was called without: a first
    /// page cannot be read without them, a continuation carries its own query.
    pub(crate) missing_query: Vec<String>,
    /// The call's request options, from the client scope it was started on: sent with every
    /// request it makes, never read for its values.
    pub(crate) options: Carried,
    /// A request executor's body, kept whole so a file or stream is opened per attempt and
    /// progress reported; a bytes body is in `body` too. Only the default executor sets it.
    pub(crate) upload: Option<crate::executor::RequestBody>,
    /// The headers are sent as given: the default executor's request already carries the
    /// `User-Agent`, `Accept` and `Content-Type` its client chose.
    pub(crate) as_given: bool,
    /// Sent without the client's auth strategy: the request carries only the credentials
    /// in its own headers. Set by the magic-link flow, which signs in before there are any.
    pub(crate) skip_auth: bool,
    /// A create: a modelled POST the model does not mark idempotent (README, "Idempotency
    /// keys"). Its call carries an `Idempotency-Key`, and `retry` is its retry block, used
    /// only while the client's origin honours keys. A caller's `idempotent(true)` takes it
    /// out of the rules, as the other SDKs' idempotent marker does.
    pub(crate) keyed: bool,
    /// The one `GetMyIdentity` a create sends to learn its origin's support: no token on
    /// it, and nothing of its answer kept but what it says about support.
    pub(crate) probe: bool,
}

#[derive(Clone)]
pub(crate) struct Body {
    pub(crate) content_type: String,
    pub(crate) bytes: Bytes,
}

/// The body never prints: a request body may carry an email address or a token, and
/// `{:?}` of an operation is the kind of thing that ends up in a log.
impl std::fmt::Debug for Body {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Body")
            .field("content_type", &self.content_type)
            .field("len", &self.bytes.len())
            .finish()
    }
}

impl std::fmt::Debug for Operation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Operation")
            .field("id", &self.id)
            .field("method", &self.method)
            .field("path", &self.path)
            .field("query", &self.query)
            .field("body", &self.body)
            .field("idempotent", &self.idempotent)
            .field("retry", &self.retry)
            .finish_non_exhaustive()
    }
}

impl Operation {
    pub(crate) fn for_route(
        route: &'static Route,
        account_id: Option<&str>,
        params: &[&dyn Display],
    ) -> Result<Operation, Error> {
        let path = route.try_fill(account_id, params)?;
        let retry = route
            .retry
            .map_or_else(RetryPolicy::none, |retry| RetryPolicy {
                attempts: retry.max,
                base_delay: Duration::from_millis(retry.base_delay_ms),
                retry_on: Cow::Borrowed(retry.retry_on),
            });
        Ok(Operation {
            id: Cow::Borrowed(route.id),
            info: OperationInfo {
                service: Cow::Borrowed(route.service),
                operation: Cow::Borrowed(route.id),
                resource_type: Cow::Borrowed(route.resource_type),
                is_mutation: !route.readonly,
                resource_id: None,
            },
            method: route.method.clone(),
            path,
            url: None,
            query: Vec::new(),
            headers: Vec::new(),
            body: None,
            idempotent: route.idempotent,
            retry: Some(retry),
            no_cache: false,
            missing_query: Vec::new(),
            options: Carried::default(),
            upload: None,
            as_given: false,
            skip_auth: false,
            keyed: route.method == Method::POST && !route.idempotent,
            probe: false,
        })
    }

    /// A call for a path the model does not cover. Everything but a POST is taken as safe
    /// to resend, which is how Fizzy's other SDKs treat their raw verbs; a POST is sent
    /// once unless [`Operation::idempotent`] says otherwise.
    pub(crate) fn raw(method: Method, path: String) -> Operation {
        let idempotent = method != Method::POST;
        let id = format!("{method} {path}");
        // Scoped by verb, not path: the breaker and bulkhead keep one entry per operation
        // for the client's life, and raw paths are as many as the caller's resources.
        let info = OperationInfo {
            service: Cow::Borrowed("Raw"),
            operation: Cow::Owned(method.to_string()),
            resource_type: Cow::Borrowed("raw"),
            is_mutation: method != Method::GET,
            resource_id: None,
        };
        Operation {
            id: Cow::Owned(id),
            info,
            method,
            path,
            url: None,
            query: Vec::new(),
            headers: Vec::new(),
            body: None,
            idempotent,
            retry: None,
            no_cache: false,
            missing_query: Vec::new(),
            options: Carried::default(),
            upload: None,
            as_given: false,
            skip_auth: false,
            keyed: false,
            probe: false,
        }
    }

    pub(crate) fn at(method: Method, url: Url) -> Operation {
        let mut operation = Operation::raw(method, url.path().to_string());
        operation.url = Some(url);
        operation
    }

    /// Whether the call carries an `Idempotency-Key` under the README's "Idempotency keys":
    /// a create the caller has not marked idempotent.
    pub(crate) fn is_keyed(&self) -> bool {
        self.keyed && !self.idempotent
    }

    /// The request options this operation carries, when its client scope set any. See
    /// [`crate::Client::with_request_options`].
    pub fn request_options(&self) -> Option<&RequestOptions> {
        self.options.0.as_deref()
    }

    /// The operation id, or `METHOD /path` for a raw call.
    pub fn id(&self) -> &str {
        &self.id
    }

    /// The HTTP method.
    pub fn method(&self) -> &Method {
        &self.method
    }

    /// The path, account and parameters filled in.
    pub fn path(&self) -> &str {
        &self.path
    }

    /// The retry policy the operation will be sent under, once one has been settled.
    pub fn retry_policy(&self) -> Option<&RetryPolicy> {
        self.retry.as_ref()
    }

    /// Adds a query parameter.
    pub fn query(&mut self, name: &str, value: impl Display) -> &mut Operation {
        self.query.push((name.to_string(), value.to_string()));
        self
    }

    /// Notes a query parameter the walk requires and a page sibling was not given. The
    /// first page is refused without it; a continuation, which carries its own query, is not.
    pub(crate) fn missing_query(&mut self, name: &str) -> &mut Operation {
        self.missing_query.push(name.to_string());
        self
    }

    /// Adds a query parameter when there is a value for it.
    pub fn query_optional<T: Display>(&mut self, name: &str, value: Option<&T>) -> &mut Operation {
        if let Some(value) = value {
            self.query(name, value);
        }
        self
    }

    /// Adds a query parameter once per value, the way Rails reads `ids[]=1&ids[]=2`.
    pub fn query_all<T: Display>(&mut self, name: &str, values: &[T]) -> &mut Operation {
        for value in values {
            self.query(name, value);
        }
        self
    }

    /// Adds a repeated query parameter when there are values for it.
    pub fn query_all_optional<T: Display>(
        &mut self,
        name: &str,
        values: Option<&[T]>,
    ) -> &mut Operation {
        if let Some(values) = values {
            self.query_all(name, values);
        }
        self
    }

    /// Adds a header of the caller's own. Credentials go on through the client's
    /// [`crate::AuthStrategy`], not here.
    pub fn header(&mut self, name: HeaderName, value: HeaderValue) -> &mut Operation {
        self.headers.push((name, value));
        self
    }

    /// Sends a JSON body.
    pub fn json<T: Serialize + ?Sized>(&mut self, body: &T) -> Result<&mut Operation, Error> {
        self.body_bytes("application/json", Bytes::from(serde_json::to_vec(body)?));
        Ok(self)
    }

    /// A body the caller encoded, for the representations the model does not describe.
    pub fn body_bytes(&mut self, content_type: impl Into<String>, bytes: Bytes) -> &mut Operation {
        self.body = Some(Body {
            content_type: content_type.into(),
            bytes,
        });
        self
    }

    /// Replaces the whole of what the operation announces itself as to the client's
    /// [`crate::observability::Hooks`].
    pub fn info(&mut self, info: OperationInfo) -> &mut Operation {
        self.info = info;
        self
    }

    /// Sends without the client's auth strategy, on every attempt and redirect hop, and
    /// under an executor through [`crate::ExecutorRequest::skip_auth`].
    pub(crate) fn skip_auth(&mut self) -> &mut Operation {
        self.skip_auth = true;
        self
    }

    /// Announces the operation as something other than the route it sends.
    pub fn operation_name(&mut self, name: impl Into<Cow<'static, str>>) -> &mut Operation {
        self.info.operation = name.into();
        self
    }

    /// Names the kind of record the operation acts on.
    pub fn resource_type(&mut self, resource_type: impl Into<Cow<'static, str>>) -> &mut Operation {
        self.info.resource_type = resource_type.into();
        self
    }

    /// Names the record the operation acts on. Generated methods set this from the path
    /// parameter that names it.
    pub fn resource_id(&mut self, resource_id: impl Display) -> &mut Operation {
        self.info.resource_id = Some(resource_id.to_string());
        self
    }

    /// Marks the operation as safe to resend, or not, regardless of its HTTP method. A POST
    /// marked idempotent is retried like a GET.
    pub fn idempotent(&mut self, idempotent: bool) -> &mut Operation {
        self.idempotent = idempotent;
        self
    }

    /// Sends the operation once, whatever the route or the client would have allowed.
    pub fn no_retry(&mut self) -> &mut Operation {
        self.retry = Some(RetryPolicy::none());
        self
    }

    /// Sends the operation under a policy of the caller's own. The client's ceilings still
    /// apply.
    pub fn retry(&mut self, policy: RetryPolicy) -> &mut Operation {
        self.retry = Some(policy);
        self
    }

    /// Reads past the response cache for this send, so the answer is Fizzy's own.
    pub fn no_cache(&mut self) -> &mut Operation {
        self.no_cache = true;
        self
    }
}

#[cfg(test)]
mod raw_scope {
    use super::*;

    #[test]
    fn raw_calls_share_one_scope_per_verb() {
        let one = Operation::raw(Method::GET, "/999/cards/1".to_string());
        let two = Operation::raw(Method::GET, "/999/cards/2".to_string());
        assert_eq!(one.info.operation, two.info.operation);
        assert_eq!(one.info.operation, "GET");
        assert_eq!(one.id, "GET /999/cards/1");
    }
}
