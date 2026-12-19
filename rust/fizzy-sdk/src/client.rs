//! The client, its builder, the account-scoped client and the request pipeline they
//! share: hooks, credentials, retries, redirects and the response cache.

use std::borrow::Cow;
use std::fmt::Display;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bytes::Bytes;
use futures_util::StreamExt;
use serde::de::DeserializeOwned;
use url::Url;

use crate::auth::{
    AuthStrategy, BearerAuth, CookieAuth, NoAuth, StaticTokenProvider, TokenProvider,
};
use crate::cache::{CachedResponse, FileCache, ResponseCache, cache_key};
use crate::config::Config;
use crate::consistency::{
    Clock, FRESH_AFTER, FreshAfterJar, Freshness, FreshnessMode, IDEMPOTENCY_KEY,
    IdempotencySupport, REFUSAL_IN_PROGRESS, REFUSAL_UNSUPPORTED, error_body_code,
    mint_idempotency_key, refuses_outcome_unknown,
};
use crate::error::{Error, ErrorCode, MAX_ERROR_BODY_BYTES, retry_after_seconds};
use crate::executor::{
    DefaultExecutor, ExecutorRequest, ExecutorResponse, RequestBody, RequestExecutor, final_status,
    map_executor_error,
};
use crate::http::header::{
    ACCEPT, AUTHORIZATION, CACHE_CONTROL, CONTENT_LENGTH, CONTENT_TYPE, COOKIE, ETAG, HeaderName,
    IF_MODIFIED_SINCE, IF_NONE_MATCH, LINK, USER_AGENT,
};
use crate::http::{
    Body, HeaderMap, HeaderValue, HttpClient, Method, Request, Response as HttpResponse, StatusCode,
};
use crate::observability::{
    Hooks, NoopHooks, OperationInfo, OperationState, RequestInfo, RequestResult,
};
use crate::operation::{DEFAULT_RETRY_ON, Operation, RetryPolicy};
use crate::pagination::Page;
use crate::request_options::{CachePolicy, Carried, RequestOptions};
use crate::route::Route;
use crate::security::{is_localhost, is_same_origin, require_secure_endpoint_allowing};
use crate::version::default_user_agent;

/// How long the shipped HTTP client gives an answer to arrive.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(30);
/// How many times a raw call is sent, the first attempt included, and the ceiling on what a
/// modelled route may ask for. Three, as the behavior model gives every retried operation
/// and as the Go client counts its `MaxRetries`.
pub const DEFAULT_MAX_ATTEMPTS: u32 = 3;
/// The first backoff for a raw call.
pub const DEFAULT_BASE_DELAY: Duration = Duration::from_secs(1);
/// The longest the client waits between attempts, however many it has made. The backoff's
/// job is to stop hammering, and thirty seconds does it; a caller who raised the retry
/// count would otherwise be waiting minutes on a server that is not coming back. Move it
/// with [`ClientBuilder::max_delay`].
pub const DEFAULT_MAX_DELAY: Duration = Duration::from_secs(30);
/// The longest `Retry-After` the client sits out. Past it the answer is handed back as the
/// rate-limit error it is, with the wait in the hint, rather than the call blocking for
/// an hour. Move it with [`ClientBuilder::max_retry_after`].
pub const DEFAULT_MAX_RETRY_AFTER: Duration = Duration::from_secs(60);
/// The most random time added to a backoff.
pub const DEFAULT_MAX_JITTER: Duration = Duration::from_millis(100);
/// How many pages a walk reads before stopping.
pub const DEFAULT_MAX_PAGES: usize = 10_000;
/// The most of an answer the client holds in memory.
pub const DEFAULT_MAX_RESPONSE_BODY_BYTES: usize = 10 << 20;

/// How many redirects one request may go through before the client gives up on it.
const MAX_REDIRECTS: usize = 10;

/// A Fizzy client: one set of credentials on one origin. Most of the API is scoped to an
/// account, reached with [`Client::for_account`]; what is not — sessions, identity, access
/// tokens — hangs off the client itself.
///
/// Clients are cheap to clone and share their connection pool, credentials and cache.
#[derive(Clone)]
pub struct Client {
    pub(crate) shared: Arc<Shared>,
    /// The request options every call made through this copy carries; `None` for the
    /// empty default. Set with [`Client::with_request_options`].
    pub(crate) options: Option<Arc<RequestOptions>>,
}

pub(crate) struct Shared {
    pub(crate) config: Config,
    pub(crate) base_url: Url,
    pub(crate) http: Arc<dyn HttpClient>,
    pub(crate) auth: Arc<dyn AuthStrategy>,
    pub(crate) user_agent: String,
    pub(crate) max_attempts: u32,
    pub(crate) base_delay: Duration,
    pub(crate) max_delay: Duration,
    pub(crate) max_retry_after: Duration,
    pub(crate) max_jitter: Duration,
    pub(crate) max_pages: usize,
    pub(crate) max_response_body_bytes: usize,
    pub(crate) cache: Option<Arc<dyn ResponseCache>>,
    pub(crate) hooks: Arc<dyn Hooks>,
    /// The app's request executor: every API request goes through it once, and none of
    /// the above but the hooks, the base URL, the user agent and the caps is used.
    pub(crate) executor: Option<Arc<dyn RequestExecutor>>,
    /// What an upload's storage PUT goes out on (`crate::uploads`): never `http` above,
    /// never the executor.
    pub(crate) storage: StorageClient,
    /// The hosts that may use plain HTTP besides localhost, normalized
    /// ([`ClientBuilder::development_http_hosts`]). An HTTPS exemption only: every
    /// same-origin check applies to them unchanged.
    pub(crate) development_http_hosts: Vec<String>,
    /// The read-your-writes tokens every call on this client shares (README,
    /// "Read-your-writes tokens").
    pub(crate) fresh_after: FreshAfterJar,
    /// What this client knows about its origin's support for `Idempotency-Key` (README,
    /// "Idempotency keys").
    pub(crate) idempotency: IdempotencySupport,
}

/// The HTTP client an upload's bytes go to storage on (the PUT to `direct_upload.url`).
/// It is never the client's own [`HttpClient`] or its executor: those carry the API's
/// credentials, and the storage URL authenticates itself. A caller names one with
/// [`ClientBuilder::storage_http_client`]; otherwise the SDK builds its shipped client on
/// first use, with no timeout of its own but the connect bound (`crate::uploads`), and
/// without the `reqwest` feature there is none. The stall bound the upload's watchdog
/// holds the PUT to rides along: two minutes, shorter only under the conformance seam.
#[derive(Clone)]
pub(crate) struct StorageClient {
    http: StorageHttp,
    /// How long the PUT may go with no bytes moving (`crate::uploads`).
    pub(crate) stall: Duration,
}

#[derive(Clone)]
enum StorageHttp {
    /// The caller's own, from [`ClientBuilder::storage_http_client`].
    Named(Arc<dyn HttpClient>),
    /// The shipped client, built once on the first upload.
    Shipped(std::sync::OnceLock<Arc<dyn HttpClient>>),
}

impl StorageClient {
    #[cfg(all(test, not(feature = "reqwest")))]
    pub(crate) fn shipped_for_test() -> StorageClient {
        storage_client(None, crate::uploads::STORAGE_STALL_TIMEOUT)
    }

    /// The client: the caller's, else the shipped one, built on first use.
    pub(crate) fn get(&self) -> Result<Arc<dyn HttpClient>, Error> {
        match &self.http {
            StorageHttp::Named(http) => Ok(http.clone()),
            StorageHttp::Shipped(built) => {
                if let Some(http) = built.get() {
                    return Ok(http.clone());
                }
                let http = shipped_storage_client()?;
                Ok(built.get_or_init(|| http).clone())
            }
        }
    }
}

/// A client scoped to one account: every path it sends starts with the account id. Made
/// with [`Client::for_account`].
#[derive(Clone)]
pub struct AccountClient {
    client: Client,
    account_id: String,
}

impl std::fmt::Debug for Client {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Client")
            .field("base_url", &self.shared.base_url.as_str())
            .field("user_agent", &self.shared.user_agent)
            .field("request_options", &self.options)
            .finish_non_exhaustive()
    }
}

impl std::fmt::Debug for AccountClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("AccountClient")
            .field("account_id", &self.account_id)
            .field("client", &self.client)
            .finish()
    }
}

impl AccountClient {
    /// The client underneath.
    pub fn client(&self) -> &Client {
        &self.client
    }

    /// The client's read-your-writes tokens, shared with every account client derived from
    /// the same [`Client`] (README, "Read-your-writes tokens").
    pub fn fresh_after(&self) -> &FreshAfterJar {
        self.client.fresh_after()
    }

    /// The account every call is scoped to.
    pub fn account_id(&self) -> &str {
        &self.account_id
    }

    /// The scope generated services send through.
    pub fn scope(&self) -> Scope<'_> {
        Scope {
            client: &self.client,
            account_id: Some(&self.account_id),
        }
    }

    /// A copy of this client whose every call carries `options`: every generated
    /// operation, every page a walk from it fetches, and the raw verbs. Each request such a
    /// call makes — each retry attempt, each same-origin redirect hop, each page — gets the
    /// caller's headers, then the `configure` hook, and goes to
    /// [`HttpClient::send_with_options`] with
    /// the options. This client is unchanged, and the copy replaces any options it carried;
    /// empty options give a copy that behaves as an unscoped client does.
    ///
    /// ```no_run
    /// # async fn run(account: fizzy_sdk::AccountClient) -> Result<(), fizzy_sdk::Error> {
    /// use fizzy_sdk::RequestOptions;
    ///
    /// // A type the application owns; its transport reads it back from the options.
    /// #[derive(Clone)]
    /// enum Screen { Home }
    ///
    /// let options = RequestOptions::new()
    ///     .value(Screen::Home)
    ///     .header("X-Request-Tag", "home-screen");
    /// let board = account.with_request_options(options).boards().get("42").await?;
    /// # let _ = board;
    /// # Ok(())
    /// # }
    /// ```
    #[must_use]
    pub fn with_request_options(&self, options: RequestOptions) -> AccountClient {
        AccountClient {
            client: self.client.with_request_options(options),
            account_id: self.account_id.clone(),
        }
    }

    /// The request options this client's calls carry, when it carries any.
    pub fn request_options(&self) -> Option<&RequestOptions> {
        self.client.request_options()
    }

    /// Whether upload progress is reported as bytes go out; see
    /// [`Client::supports_upload_progress`].
    pub fn supports_upload_progress(&self) -> bool {
        self.client.supports_upload_progress()
    }
}

/// What a generated service sends through: the client, and the account when there is one.
#[derive(Clone, Copy)]
pub struct Scope<'a> {
    client: &'a Client,
    account_id: Option<&'a str>,
}

impl<'a> Scope<'a> {
    /// The client underneath.
    pub fn client(&self) -> &'a Client {
        self.client
    }

    /// The account, when the scope has one.
    pub fn account_id(&self) -> Option<&'a str> {
        self.account_id
    }

    /// Starts a request for a modelled route. An account-scoped route needs an account,
    /// and asks for one as a usage error rather than sending a path with a hole in it.
    pub fn operation(
        &self,
        route: &'static Route,
        params: &[&dyn Display],
    ) -> Result<Operation, Error> {
        if route.account_scoped && self.account_id.is_none() {
            return Err(Error::usage_with_hint(
                format!("{} needs an account", route.id),
                "reach it through Client::for_account",
            ));
        }
        let account_id = if route.account_scoped {
            self.account_id
        } else {
            None
        };
        let mut operation = Operation::for_route(route, account_id, params)?;
        operation.options = Carried(self.client.options.clone());
        Ok(operation)
    }
}

/// What came back from Fizzy, before it is decoded.
#[derive(Clone)]
#[non_exhaustive]
pub struct Response {
    /// The status.
    pub status: StatusCode,
    /// The headers.
    pub headers: HeaderMap,
    /// The body, read whole.
    pub body: Bytes,
    /// Where the answer came from, once any redirects were followed.
    pub url: Url,
    /// The body came out of the response cache: Fizzy answered 304 and the client read the
    /// entry it was holding.
    pub from_cache: bool,
}

/// The body never prints, and the headers print redacted: an answer may carry a session
/// cookie or a person's details, and `{:?}` of a response is the kind of thing that ends
/// up in a log.
impl std::fmt::Debug for Response {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Response")
            .field("status", &self.status)
            .field("headers", &crate::security::redact_headers(&self.headers))
            .field("body_len", &self.body.len())
            .field("url", &self.url.as_str())
            .field("from_cache", &self.from_cache)
            .finish()
    }
}

impl Response {
    /// Decodes the body as JSON. A body that does not read as `T` is an API error carrying
    /// the answer's status and request id, so the failure can still be traced.
    pub fn json<T: DeserializeOwned>(&self) -> Result<T, Error> {
        let status = self.status.as_u16();
        let error = if self.body.is_empty() {
            Error::api(status, "empty response body")
        } else {
            match serde_json::from_slice(&self.body) {
                Ok(value) => return Ok(value),
                Err(error) => Error::api(status, "unexpected JSON")
                    .with_hint(error.to_string())
                    .with_source(error),
            }
        };
        Err(match self.header("x-request-id") {
            Some(request_id) => error.with_request_id(request_id),
            None => error,
        })
    }

    /// A header, when it is there and reads as text.
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).and_then(|value| value.to_str().ok())
    }
}

/// How a raw call is retried, where the defaults are not what the caller wants. These are
/// the SDK's own retry knobs for the raw verbs (`get_with`, `post_with`, ...), read by its
/// retry loop; per-call options for the transport are [`crate::RequestOptions`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RetryOptions {
    /// Send once, whatever the method.
    pub no_retry: bool,
    /// Resend a POST the way a GET is resent.
    pub idempotent: bool,
}

impl RetryOptions {
    /// The defaults: everything but a POST is retried.
    pub fn new() -> RetryOptions {
        RetryOptions::default()
    }

    /// Send once.
    pub fn no_retry(mut self) -> RetryOptions {
        self.no_retry = true;
        self
    }

    /// Treat the call as safe to resend.
    pub fn idempotent(mut self) -> RetryOptions {
        self.idempotent = true;
        self
    }

    pub(crate) fn apply(&self, mut operation: Operation) -> Operation {
        if self.idempotent {
            operation.idempotent(true);
        }
        if self.no_retry {
            operation.no_retry();
        }
        operation
    }
}

/// Builds a [`Client`].
pub struct ClientBuilder {
    config: Config,
    auth: Option<Arc<dyn AuthStrategy>>,
    http: Option<Arc<dyn HttpClient>>,
    user_agent: String,
    timeout: Duration,
    max_attempts: u32,
    base_delay: Duration,
    max_delay: Duration,
    max_retry_after: Duration,
    max_jitter: Duration,
    max_pages: usize,
    max_response_body_bytes: usize,
    cache: Option<Arc<dyn ResponseCache>>,
    pub(crate) hooks: Arc<dyn Hooks>,
    executor: Option<Arc<dyn RequestExecutor>>,
    storage: Option<Arc<dyn HttpClient>>,
    storage_stall: Duration,
    development_http_hosts: Vec<String>,
    /// The clock the token jar ages by: the monotonic clock, or a test's.
    fresh_after_clock: Option<Clock>,
}

impl ClientBuilder {
    /// A builder over a config, with nothing else decided.
    pub fn new(config: Config) -> ClientBuilder {
        ClientBuilder {
            config,
            auth: None,
            http: None,
            user_agent: default_user_agent(),
            timeout: DEFAULT_TIMEOUT,
            max_attempts: DEFAULT_MAX_ATTEMPTS,
            base_delay: DEFAULT_BASE_DELAY,
            max_delay: DEFAULT_MAX_DELAY,
            max_retry_after: DEFAULT_MAX_RETRY_AFTER,
            max_jitter: DEFAULT_MAX_JITTER,
            max_pages: DEFAULT_MAX_PAGES,
            max_response_body_bytes: DEFAULT_MAX_RESPONSE_BODY_BYTES,
            cache: None,
            hooks: Arc::new(NoopHooks),
            executor: None,
            storage: None,
            storage_stall: crate::uploads::STORAGE_STALL_TIMEOUT,
            development_http_hosts: Vec::new(),
            fresh_after_clock: None,
        }
    }

    /// Ages the token jar by `clock`, for this crate's tests.
    #[cfg(test)]
    pub(crate) fn fresh_after_clock(mut self, clock: Clock) -> ClientBuilder {
        self.fresh_after_clock = Some(clock);
        self
    }

    fn jar(&self) -> FreshAfterJar {
        self.fresh_after_clock
            .clone()
            .map_or_else(FreshAfterJar::new, FreshAfterJar::with_clock)
    }

    /// Sends `Authorization: Bearer` from a token provider.
    pub fn token_provider(self, provider: impl TokenProvider + 'static) -> ClientBuilder {
        self.auth_strategy(BearerAuth::new(provider))
    }

    /// Sends `Authorization: Bearer` with a fixed access token.
    pub fn access_token(self, token: impl Into<crate::types::SensitiveString>) -> ClientBuilder {
        self.token_provider(StaticTokenProvider::new(token))
    }

    /// Sends `Cookie: session_token=` with a fixed session token, as a magic-link login
    /// hands out.
    pub fn session_token(self, token: impl Into<crate::types::SensitiveString>) -> ClientBuilder {
        self.auth_strategy(CookieAuth::new(StaticTokenProvider::new(token)))
    }

    /// Puts credentials on with something of the caller's own.
    pub fn auth_strategy(mut self, strategy: impl AuthStrategy + 'static) -> ClientBuilder {
        self.auth = Some(Arc::new(strategy));
        self
    }

    /// Replaces the HTTP client every request goes out on. The one supplied must not
    /// follow redirects; see [`HttpClient`]. The timeout set on the builder is then ignored
    /// — a timeout belongs to the client that can enforce it.
    pub fn http_client(mut self, http: impl HttpClient + 'static) -> ClientBuilder {
        self.http = Some(Arc::new(http));
        self
    }

    /// The HTTP client an upload's bytes go to storage on
    /// ([`UploadsService::upload`](crate::services::uploads::UploadsService::upload)'s PUT
    /// to the `direct_upload.url` Fizzy answers). That request carries no credential of the
    /// client's and goes through neither [`ClientBuilder::http_client`]'s client nor an
    /// executor, so a proxy or TLS roots the storage hop needs are set here. Without one,
    /// the SDK's shipped client is built on the first upload: 40 seconds to connect
    /// (TCP, TLS and a proxy's `CONNECT` together), and no timeout on the transfer as a
    /// whole; [`ClientBuilder::timeout`] bounds API requests, not this PUT. Without the
    /// `reqwest` feature there is no shipped client, and an upload is a `usage` error
    /// until one is named.
    ///
    /// Whichever client sends it, the upload holds the PUT to its two-minute stall bound
    /// (no byte of the file taken, or no answer once the file is sent); a timeout of the
    /// named client's own still applies on top, so one that caps a whole request caps
    /// every upload at it.
    ///
    /// The client must not follow redirects ([`HttpClient`]), and should not add
    /// credentials of its own: the storage URL is signed for this one request.
    pub fn storage_http_client(mut self, http: impl HttpClient + 'static) -> ClientBuilder {
        self.storage = Some(Arc::new(http));
        self
    }

    /// Shortens the upload's storage stall bound (two minutes) to `stall`, so the
    /// conformance runner and the SDK's own tests can hold a storage PUT open past it
    /// without waiting minutes. Compiled only under the private `__conformance` feature,
    /// which only they turn on: the bound is a constant, not configuration.
    #[cfg(feature = "__conformance")]
    #[doc(hidden)]
    pub fn storage_stall_timeout_for_conformance(mut self, stall: Duration) -> ClientBuilder {
        self.storage_stall = stall;
        self
    }

    /// Replaces the `User-Agent`.
    pub fn user_agent(mut self, user_agent: impl Into<String>) -> ClientBuilder {
        self.user_agent = user_agent.into();
        self
    }

    /// How long the HTTP client the SDK ships gives an answer to arrive. It has no effect on
    /// one supplied with [`ClientBuilder::http_client`].
    pub fn timeout(mut self, timeout: Duration) -> ClientBuilder {
        self.timeout = timeout;
        self
    }

    /// How many times a raw call is sent, the first attempt included, and the most a
    /// modelled route may be sent whatever the behavior model says. One sends everything
    /// once; zero reads as one.
    pub fn max_attempts(mut self, max_attempts: u32) -> ClientBuilder {
        self.max_attempts = max_attempts.max(1);
        self
    }

    /// The first backoff for a raw call.
    pub fn base_delay(mut self, base_delay: Duration) -> ClientBuilder {
        self.base_delay = base_delay;
        self
    }

    /// The longest wait between attempts, whatever the backoff or the route's own base
    /// delay would have made it.
    pub fn max_delay(mut self, max_delay: Duration) -> ClientBuilder {
        self.max_delay = max_delay;
        self
    }

    /// The longest `Retry-After` the client sits out before handing the answer back.
    pub fn max_retry_after(mut self, max_retry_after: Duration) -> ClientBuilder {
        self.max_retry_after = max_retry_after;
        self
    }

    /// The most random time added to a backoff. Zero makes the waits exact.
    pub fn max_jitter(mut self, max_jitter: Duration) -> ClientBuilder {
        self.max_jitter = max_jitter;
        self
    }

    /// How many pages a walk reads before stopping.
    pub fn max_pages(mut self, max_pages: usize) -> ClientBuilder {
        self.max_pages = max_pages;
        self
    }

    /// The most an answer may deliver before the client refuses to hold it. Zero asks for
    /// the default: the cap cannot be lifted, only moved.
    pub fn max_response_body_bytes(mut self, bytes: usize) -> ClientBuilder {
        self.max_response_body_bytes = bytes;
        self
    }

    /// Caches JSON reads by `ETag`. Without this, `config.cache_enabled` decides whether a
    /// [`FileCache`] in `config.cache_dir` is used.
    pub fn cache(mut self, cache: impl ResponseCache + 'static) -> ClientBuilder {
        self.cache = Some(Arc::new(cache));
        self
    }

    /// Reports every operation and every request the client makes. Several sets of hooks
    /// go on as one with [`crate::observability::ChainHooks`].
    pub fn hooks(mut self, hooks: impl Hooks + 'static) -> ClientBuilder {
        self.hooks = Arc::new(hooks);
        self
    }

    /// Sends every API request through an executor of the app's own, once (basecamp-sdk SPEC
    /// §13 "Request Executor"). The client then has no stack of its own: no credentials,
    /// no retries, no redirects, no response cache. Its hooks still fire, with the attempt
    /// always 1, and the answer is mapped onto [`Error`] as the default stack maps its own.
    ///
    /// Credentials given beside an executor are accepted and never used: the executor
    /// authenticates. [`ClientBuilder::http_client`] or [`ClientBuilder::cache`] beside one
    /// is refused at [`ClientBuilder::build`], since both belong to the default stack, and so
    /// is `config.cache_enabled` set to `true` (`FIZZY_CACHE_ENABLED` through
    /// [`Config::with_env`](crate::Config::with_env) included). To keep the SDK's own stack and wrap it, take it
    /// from another client with [`Client::default_executor`].
    pub fn executor(mut self, executor: impl RequestExecutor + 'static) -> ClientBuilder {
        self.executor = Some(Arc::new(executor));
        self
    }

    /// Hosts that may use plain `http`, as localhost may: for an app, CLI or MCP server
    /// talking to a Fizzy on the LAN or a self-hosted development box that no localhost form
    /// covers, say `http://fizzy.10.0.1.1.nip.io:3006`. **Set it only in debug builds**, the
    /// way Apple's ATS `NSExceptionDomains` or Android's `network_security_config`
    /// `cleartextTrafficPermitted` is.
    ///
    /// Each entry is a bare host — a name or an IPv4 address — with no scheme, port, path,
    /// userinfo or wildcard; [`ClientBuilder::build`] refuses a malformed one with `usage`.
    /// A host matches exactly, case-insensitively, at any port: listing `a.test` does not
    /// admit `x.a.test`. A listed host may then be the base URL over plain `http`, and so
    /// may an absolute URL, a redirect or a pagination `Link` on that base URL's own origin.
    ///
    /// It exempts those hosts from HTTPS only, never from the same-origin rule: an absolute
    /// URL, a redirect, a pagination `Link` or a credential still goes only to the base URL's
    /// origin, and listing a second host does not let a request reach it. An `https` base
    /// never follows anything down to a listed `http` host. Each call replaces the list; the
    /// default is empty. Code only: nothing reads it from the environment or a config file.
    /// [`MagicLinkFlow::from_builder`](crate::MagicLinkFlow::from_builder) over this builder
    /// signs in to such a host under the same rule.
    pub fn development_http_hosts<I, S>(mut self, hosts: I) -> ClientBuilder
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.development_http_hosts = hosts.into_iter().map(Into::into).collect();
        self
    }

    /// Builds the client, refusing a base URL that would carry credentials over plain HTTP
    /// anywhere but this machine or a listed development host, and a malformed development
    /// host.
    pub fn build(mut self) -> Result<Client, Error> {
        if let Some(executor) = self.executor.take() {
            return self.build_on_executor(executor);
        }
        let fresh_after = self.jar();
        let development_http_hosts = development_hosts(&self.development_http_hosts)?;
        let base_url = parse_base_url(&self.config.base_url, &development_http_hosts)?;
        let auth = self
            .auth
            .ok_or_else(|| Error::usage("a token provider or auth strategy is required"))?;
        if self.timeout.is_zero() {
            return Err(Error::usage("timeout must be greater than zero"));
        }
        if self.max_pages == 0 {
            return Err(Error::usage("max pages must be greater than zero"));
        }
        let http = match self.http {
            Some(http) => http,
            None => shipped_http_client(self.timeout)?,
        };
        let cache =
            match (self.cache, self.config.cache_enabled) {
                (Some(cache), _) => Some(cache),
                (None, true) => Some(Arc::new(FileCache::new(self.config.cache_dir.clone()))
                    as Arc<dyn ResponseCache>),
                (None, false) => None,
            };
        let max_response_body_bytes = match self.max_response_body_bytes {
            0 => DEFAULT_MAX_RESPONSE_BODY_BYTES,
            bytes => bytes,
        };
        let shared = Shared {
            config: self.config,
            base_url,
            http,
            auth,
            user_agent: self.user_agent,
            max_attempts: self.max_attempts,
            base_delay: self.base_delay.min(self.max_delay),
            max_delay: self.max_delay,
            max_retry_after: self.max_retry_after,
            max_jitter: self.max_jitter,
            max_pages: self.max_pages,
            max_response_body_bytes,
            cache,
            hooks: self.hooks,
            executor: None,
            fresh_after,
            idempotency: IdempotencySupport::default(),
            storage: storage_client(self.storage, self.storage_stall),
            development_http_hosts,
        };
        Ok(Client {
            shared: Arc::new(shared),
            options: None,
        })
    }

    fn build_on_executor(self, executor: Arc<dyn RequestExecutor>) -> Result<Client, Error> {
        if self.http.is_some() {
            return Err(Error::usage(
                "a client with a request executor takes no HTTP client: the HTTP client belongs to the default executor",
            ));
        }
        if self.cache.is_some() {
            return Err(Error::usage(
                "a client with a request executor takes no response cache: the cache belongs to the default executor",
            ));
        }
        if self.config.cache_enabled {
            return Err(Error::usage(
                "a client with a request executor takes no response cache: config.cache_enabled turns on the default executor's cache; leave it off beside an executor",
            ));
        }
        let development_http_hosts = development_hosts(&self.development_http_hosts)?;
        let base_url = parse_base_url(&self.config.base_url, &development_http_hosts)?;
        if self.max_pages == 0 {
            return Err(Error::usage("max pages must be greater than zero"));
        }
        let max_response_body_bytes = match self.max_response_body_bytes {
            0 => DEFAULT_MAX_RESPONSE_BODY_BYTES,
            bytes => bytes,
        };
        let fresh_after = self.jar();
        let shared = Shared {
            config: self.config,
            base_url,
            http: Arc::new(NoHttpClient),
            auth: Arc::new(NoAuth),
            user_agent: self.user_agent,
            // Never retried here; these cap the retry policy each request hands the
            // executor, as they would cap this client's own.
            max_attempts: self.max_attempts,
            base_delay: self.base_delay.min(self.max_delay),
            max_delay: self.max_delay,
            max_retry_after: self.max_retry_after,
            max_jitter: self.max_jitter,
            max_pages: self.max_pages,
            max_response_body_bytes,
            cache: None,
            hooks: self.hooks,
            executor: Some(executor),
            fresh_after,
            idempotency: IdempotencySupport::default(),
            storage: storage_client(self.storage, self.storage_stall),
            development_http_hosts,
        };
        Ok(Client {
            shared: Arc::new(shared),
            options: None,
        })
    }
}

/// The HTTP client of a client built on an executor: every API request goes through the
/// executor, so nothing is ever sent on it.
struct NoHttpClient;

#[async_trait::async_trait]
impl HttpClient for NoHttpClient {
    async fn send(&self, _request: Request<Bytes>) -> Result<HttpResponse<Body>, Error> {
        Err(Error::usage(
            "a client built on a request executor sends through the executor",
        ))
    }
}

/// The retry policy of a request described from outside: the client defaults'.
pub(crate) fn default_retry_policy() -> RetryPolicy {
    RetryPolicy {
        attempts: DEFAULT_MAX_ATTEMPTS,
        base_delay: DEFAULT_BASE_DELAY,
        retry_on: Cow::Borrowed(DEFAULT_RETRY_ON),
    }
}

impl Client {
    /// A builder over a config.
    pub fn builder(config: Config) -> ClientBuilder {
        ClientBuilder::new(config)
    }

    /// A client with the default settings and a bearer token, on the HTTP client the SDK
    /// ships. Without the `reqwest` feature there is no such client, and a
    /// [`ClientBuilder`] with an [`HttpClient`] of the application's own is the way in.
    #[cfg(feature = "reqwest")]
    #[cfg_attr(docsrs, doc(cfg(feature = "reqwest")))]
    pub fn new(config: Config, provider: impl TokenProvider + 'static) -> Result<Client, Error> {
        Client::builder(config).token_provider(provider).build()
    }

    /// The config the client was built from.
    pub fn config(&self) -> &Config {
        &self.shared.config
    }

    /// The origin every call goes to.
    pub fn base_url(&self) -> &Url {
        &self.shared.base_url
    }

    /// How many pages a walk reads before stopping.
    pub fn max_pages(&self) -> usize {
        self.shared.max_pages
    }

    /// A copy of this client whose every call carries `options`, as
    /// [`AccountClient::with_request_options`] does for an account: the account-free
    /// services (identity, sessions, access tokens, ...), the raw verbs, and any
    /// [`AccountClient`] made from the copy with [`Client::for_account`]. This client is
    /// unchanged, and the copy replaces any options it carried.
    #[must_use]
    pub fn with_request_options(&self, options: RequestOptions) -> Client {
        Client {
            shared: self.shared.clone(),
            options: (!options.is_empty()).then(|| Arc::new(options)),
        }
    }

    /// The request options this client's calls carry, when it carries any.
    pub fn request_options(&self) -> Option<&RequestOptions> {
        self.options.as_deref()
    }

    /// Whether upload progress is reported as bytes go out: the executor's
    /// [`RequestExecutor::supports_upload_progress`] on a client built with one, `true` for
    /// the SDK's own stack. When it is `false`, a body's progress callback may never fire;
    /// show an indeterminate state.
    pub fn supports_upload_progress(&self) -> bool {
        self.shared
            .executor
            .as_ref()
            .is_none_or(RequestExecutor::supports_upload_progress)
    }

    /// This client's own stack as a [`DefaultExecutor`]: its credentials, retries,
    /// redirects, response cache and HTTP client, to wrap and hand to another client's
    /// [`ClientBuilder::executor`]. It fires none of this client's hooks, and carries no
    /// request options of its own. `None` for a client built on an executor, which has no
    /// stack of its own.
    pub fn default_executor(&self) -> Option<DefaultExecutor> {
        if self.shared.executor.is_some() {
            return None;
        }
        let shared = &self.shared;
        let stack = Shared {
            config: shared.config.clone(),
            base_url: shared.base_url.clone(),
            http: shared.http.clone(),
            auth: shared.auth.clone(),
            user_agent: shared.user_agent.clone(),
            max_attempts: shared.max_attempts,
            base_delay: shared.base_delay,
            max_delay: shared.max_delay,
            max_retry_after: shared.max_retry_after,
            max_jitter: shared.max_jitter,
            max_pages: shared.max_pages,
            max_response_body_bytes: shared.max_response_body_bytes,
            cache: shared.cache.clone(),
            hooks: Arc::new(NoopHooks),
            executor: None,
            storage: shared.storage.clone(),
            development_http_hosts: shared.development_http_hosts.clone(),
            // Its own: the client it serves keeps the tokens and the support it learns, from
            // the headers this stack answers with.
            fresh_after: FreshAfterJar::new(),
            idempotency: IdempotencySupport::default(),
        };
        Some(DefaultExecutor {
            client: Client {
                shared: Arc::new(stack),
                options: None,
            },
        })
    }

    /// The client's read-your-writes tokens (README, "Read-your-writes tokens"): what a
    /// write's `Fresh-After` left, sent on every read for 15 s. Shared by every copy of this
    /// client and every account client derived from it; read or seed it to carry a token
    /// to or from traffic the SDK does not send.
    pub fn fresh_after(&self) -> &FreshAfterJar {
        &self.shared.fresh_after
    }

    /// A client scoped to one account. The id goes into every path as one segment,
    /// percent-encoded as any path parameter is, so only the values no encoding can keep
    /// in one segment are refused here: empty, `.` and `..`. Fizzy checks the rest on
    /// the first call.
    pub fn for_account(&self, account_id: impl Into<String>) -> Result<AccountClient, Error> {
        let account_id = account_id.into();
        if account_id.is_empty() || account_id == "." || account_id == ".." {
            return Err(Error::usage(format!("invalid account id {account_id:?}")));
        }
        Ok(AccountClient {
            client: self.clone(),
            account_id,
        })
    }

    /// A client scoped to the account the config names, when it names one.
    pub fn for_configured_account(&self) -> Result<AccountClient, Error> {
        match &self.shared.config.account {
            Some(account_id) => self.for_account(account_id.clone()),
            None => Err(Error::usage_with_hint(
                "no account configured",
                "set FIZZY_ACCOUNT or Config::account, or call Client::for_account",
            )),
        }
    }

    /// The scope the account-free services send through.
    pub fn scope(&self) -> Scope<'_> {
        Scope {
            client: self,
            account_id: None,
        }
    }

    /// Starts a request for one of the modelled routes that needs no account. Generated
    /// service methods go through [`Scope::operation`]; reach for this directly only to
    /// add headers or query parameters they do not expose.
    pub fn operation(
        &self,
        route: &'static Route,
        params: &[&dyn Display],
    ) -> Result<Operation, Error> {
        self.scope().operation(route, params)
    }

    /// Starts a request for a path the model does not cover. The path is relative to the
    /// base URL and gets the same credentials and retry treatment as a modelled one.
    pub fn request(&self, method: Method, path: impl Into<String>) -> Operation {
        let mut operation = Operation::raw(method, path.into());
        operation.options = Carried(self.options.clone());
        operation
    }

    /// Sends an operation and decodes its JSON body.
    pub async fn send<T: DeserializeOwned>(&self, operation: Operation) -> Result<T, Error> {
        self.execute(operation).await?.json()
    }

    /// Sends an operation that may also succeed with no content, and decodes its JSON body
    /// when there is one: `Some` on a 2xx with a body, `None` on a 204. Anything else that
    /// does not decode (a 200 with an empty body included) is the error [`Self::send`]
    /// gives, never an empty value.
    pub async fn send_optional<T: DeserializeOwned>(
        &self,
        operation: Operation,
    ) -> Result<Option<T>, Error> {
        let response = self.execute(operation).await?;
        if response.status == StatusCode::NO_CONTENT {
            Ok(None)
        } else {
            response.json().map(Some)
        }
    }

    /// Sends an operation whose answer carries no body worth reading.
    pub async fn send_unit(&self, operation: Operation) -> Result<(), Error> {
        self.execute(operation).await.map(|_| ())
    }

    /// Sends a paginated read and keeps the cursor Fizzy answered with.
    pub async fn send_page<T: DeserializeOwned>(
        &self,
        operation: Operation,
    ) -> Result<Page<T>, Error> {
        let info = operation.info.clone();
        let retry = Some(self.policy_for(&operation));
        let options = operation.options.clone();
        let response = self.execute(operation).await?;
        Ok(Page::new(response.json::<T>()?, &response, info, retry).carrying(options))
    }

    /// Sends an operation: asks the hooks whether it may run, applies credentials, retries
    /// transient failures under the operation's policy, and answers a cached body on 304.
    /// Non-2xx statuses become errors.
    pub async fn execute(&self, operation: Operation) -> Result<Response, Error> {
        let work = self.dispatch(&operation);
        #[cfg(feature = "tracing")]
        let work = {
            use tracing::Instrument;
            let span = tracing::info_span!(
                "fizzy.operation",
                operation = %operation.info.operation,
                service = %operation.info.service,
                http.status = tracing::field::Empty,
                request_id = tracing::field::Empty,
            );
            async move {
                let outcome = work.await;
                let span = tracing::Span::current();
                match &outcome {
                    Ok(response) => {
                        span.record("http.status", response.status.as_u16());
                        if let Some(id) = response.header("x-request-id") {
                            span.record("request_id", id);
                        }
                    }
                    Err(error) => {
                        if let Some(status) = error.http_status() {
                            span.record("http.status", status);
                        }
                        if let Some(id) = error.request_id() {
                            span.record("request_id", id);
                        }
                    }
                }
                outcome
            }
            .instrument(span)
        };
        self.instrument(&operation, work).await
    }

    /// Runs one operation inside the hook lifecycle every call shares.
    ///
    /// The end is reported from a drop guard rather than after the await, because the await
    /// may never return: a caller's `tokio::time::timeout` or `select!` can drop the future
    /// mid-flight, and a start with no end leaves the bulkhead a permit short and the
    /// circuit breaker a call short for the life of the client. Dropped that way, the
    /// operation ends as [`Error::cancelled`].
    async fn instrument<T>(
        &self,
        operation: &Operation,
        work: impl Future<Output = Result<T, Error>>,
    ) -> Result<T, Error> {
        let hooks = &self.shared.hooks;
        hooks.on_operation_gate(&operation.info).await?;

        let mut running = Running {
            hooks,
            info: &operation.info,
            state: Some(hooks.on_operation_start(&operation.info)),
            started: Instant::now(),
        };
        let outcome = work.await;
        running.finished(outcome.as_ref().map(|_| ()));
        outcome
    }

    /// One call: a create under the README's "Idempotency keys", anything else as it is,
    /// and a read under [`FreshnessMode::Require`] held to its `Freshness`.
    async fn dispatch(&self, operation: &Operation) -> Result<Response, Error> {
        let url = self.url_for(operation)?;
        // Refused here, before any request, never dropped or let through.
        let caller = operation.options.validated_headers()?;
        let cache_only = CachePolicy::of(&operation.method, &operation.options)
            == CachePolicy::CacheOnly
            || caller_only_if_cached(&caller);
        // Boxed, both: the retry loop's state, inline, would carry every caller's future
        // (a page walk's stream among them) past what it holds comfortably.
        let response = if operation.is_keyed() {
            Box::pin(self.send_keyed(operation, url, &caller)).await
        } else {
            Box::pin(self.send_once(operation, url, &caller)).await
        }?;
        self.confirmed(operation, cache_only, response)
    }

    /// A create (README, "Idempotency keys"): the caller's `Idempotency-Key` as given, or one
    /// minted here, once per call, so every attempt carries the same value. A minted key
    /// the server refuses as unsupported is answered by one resend without it, a new
    /// request never retried itself; every other error carries the key.
    async fn send_keyed(
        &self,
        operation: &Operation,
        url: Url,
        caller: &[(HeaderName, HeaderValue)],
    ) -> Result<Response, Error> {
        let given = caller
            .iter()
            .find(|(name, _)| name == IDEMPOTENCY_KEY)
            .map(|(_, key)| key.clone());
        let minted = given.is_none();
        let key = given.unwrap_or_else(mint_idempotency_key);
        let mut keyed = operation.clone();
        if minted {
            keyed
                .headers
                .push((HeaderName::from_static(IDEMPOTENCY_KEY), key.clone()));
        }
        match self.send_once(&keyed, url.clone(), caller).await {
            Err(error) if minted && refuses_unsupported(&error) => {
                let mut bare = operation.clone();
                bare.keyed = false;
                bare.retry = Some(RetryPolicy::none());
                self.send_once(&bare, url, caller).await
            }
            Err(error) => Err(keyed_error(error, &key)),
            sent => sent,
        }
    }

    /// A read under [`FreshnessMode::Require`] succeeds only when its response says
    /// `Freshness: fresh` (README, "Read-your-writes tokens"). A cache-only read, or an
    /// answer from anywhere but the API origin, confirms nothing.
    fn confirmed(
        &self,
        operation: &Operation,
        cache_only: bool,
        response: Response,
    ) -> Result<Response, Error> {
        let read = matches!(operation.method, Method::GET | Method::HEAD);
        if !read || operation.probe || operation.options.freshness() != FreshnessMode::Require {
            return Ok(response);
        }
        let freshness = if cache_only || !is_same_origin(&response.url, &self.shared.base_url) {
            Freshness::Unknown
        } else {
            Freshness::of(&response.headers)
        };
        if freshness == Freshness::Fresh {
            Ok(response)
        } else {
            Err(Error::not_confirmed(
                freshness,
                Some(response.status.as_u16()),
            ))
        }
    }

    /// The tokens a request carries, set on `headers` after the SDK's own and before the
    /// caller's, so a caller's `Fresh-After` or `Cache-Control` replaces them; and what its
    /// response must be recorded against. `None` when nothing is: a request handed to the
    /// default executor, whose client records for itself, and a cache-only one, whose
    /// answer comes from a store.
    fn attach(
        &self,
        operation: &Operation,
        caller: &[(HeaderName, HeaderValue)],
        headers: &mut HeaderMap,
    ) -> Option<Track> {
        if operation.as_given || only_if_cached(headers) || caller_only_if_cached(caller) {
            return None;
        }
        let jar = &self.shared.fresh_after;
        let read = matches!(operation.method, Method::GET | Method::HEAD);
        let mode = if operation.probe {
            FreshnessMode::Omit
        } else {
            operation.options.freshness()
        };
        let carried = if read && mode != FreshnessMode::Omit {
            jar.attach_to(headers)
        } else {
            Vec::new()
        };
        Some(Track { carried })
    }

    /// What a response leaves on the client, read before it is retried, decoded or mapped,
    /// whatever its method and status: the `Fresh-After` token it earned, the `Freshness:
    /// invalid` that drops the tokens its request carried, and what it says about the
    /// origin's support for `Idempotency-Key`. The probe's answer leaves only the last.
    /// Only from the API origin, judged by the URL the answer came from. `revalidated`
    /// marks an executor's stored 200 for a 304, which can advertise support but never
    /// withdraw it.
    fn record(
        &self,
        operation: &Operation,
        track: &Track,
        url: &Url,
        status: StatusCode,
        headers: &HeaderMap,
        revalidated: bool,
    ) {
        if !is_same_origin(url, &self.shared.base_url) {
            return;
        }
        if !operation.probe {
            self.shared.fresh_after.record(&track.carried, headers);
        }
        self.shared
            .idempotency
            .observe(status, headers, revalidated);
    }

    /// Whether a request may be resent: by its method or model, or as a create while the
    /// client's origin honours keys. Read at each decision, so a create becomes
    /// retry-eligible the moment its origin is known to honour keys.
    fn eligible(&self, operation: &Operation) -> bool {
        operation.idempotent || (operation.is_keyed() && self.shared.idempotency.honoured())
    }

    /// Whether the request is a create carrying a key: one of this client's (every one is
    /// sent through `send_keyed`, which keys it), or one an app's client built and handed
    /// to the default executor with its key on.
    fn carries_key(operation: &Operation) -> bool {
        operation.method == Method::POST
            && (operation.is_keyed()
                || (operation.as_given
                    && operation
                        .headers
                        .iter()
                        .any(|(name, _)| name == IDEMPOTENCY_KEY)))
    }

    /// The one `GetMyIdentity` a create whose response was lost sends while its origin's
    /// support is unknown (README, "Idempotency keys"), at most once per call, and only
    /// while the call could still resend: the block and the client's cap leave an attempt
    /// after this one. Never under an app executor, whose retries are its own. Its body,
    /// status and any failure are discarded; what it says about support is read by the
    /// next retry decision.
    ///
    /// Returned as a boxed `Send` future: the probe runs the loop that awaits it, and the
    /// compiler can only prove the cycle `Send` when one link names its type.
    fn probe_once<'a>(
        &'a self,
        operation: &'a Operation,
        backoff: &'a mut Backoff,
    ) -> std::pin::Pin<Box<dyn Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            if operation.is_keyed()
                && !backoff.probed
                && self.shared.executor.is_none()
                && self.shared.idempotency.unknown()
                && backoff.attempt < self.policy_when(operation, true).attempts
            {
                backoff.probed = true;
                let prober = Client {
                    shared: self.shared.clone(),
                    options: None,
                };
                if let Ok(mut probe) =
                    prober.operation(&crate::generated::routes::GET_MY_IDENTITY, &[])
                {
                    probe.no_retry();
                    probe.probe = true;
                    let _ = prober.execute(probe).await;
                }
            }
        })
    }

    /// Reads the answer the retry loop settled on, and tells the hooks how it turned out
    /// once its body has been dealt with.
    async fn send_once(
        &self,
        operation: &Operation,
        url: Url,
        caller: &[(HeaderName, HeaderValue)],
    ) -> Result<Response, Error> {
        if let Some(executor) = &self.shared.executor {
            // Boxed: the executor branch is not the common path, and inline it would grow
            // every call's future.
            return Box::pin(self.once(executor, operation, url, caller)).await;
        }
        let answered = self.attempt(operation, &url, caller).await?;
        let status = answered.status;
        let finished = self
            .finish(
                operation,
                &url,
                answered.url,
                status,
                answered.headers,
                answered.body,
                answered.cached,
            )
            .await
            .map_err(|error| error.answering_only_if_cached(answered.only_if_cached));
        // A cache-only read the store answered sent nothing, so no request started.
        if answered.sent {
            self.shared.hooks.on_request_end(
                &answered.info,
                &RequestResult {
                    status: Some(status),
                    duration: answered.duration,
                    error: finished.as_ref().err(),
                    from_cache: finished.as_ref().is_ok_and(|response| response.from_cache),
                    retryable: answered.retryable,
                    retry_after: answered.retry_after,
                },
            );
        }
        finished
    }

    /// The app-executor path (basecamp-sdk SPEC §13): one `execute`, the hooks around it
    /// as attempt 1, and the answer mapped as the default stack maps its own. Nothing is
    /// retried, redirected or cached here: that is the executor's to decide.
    // One request's whole lifecycle, read top to bottom; split, its order is the first
    // thing lost.
    #[allow(clippy::too_many_lines)]
    async fn once(
        &self,
        executor: &Arc<dyn RequestExecutor>,
        operation: &Operation,
        url: Url,
        caller: &[(HeaderName, HeaderValue)],
    ) -> Result<Response, Error> {
        if operation.options.has_configure() {
            return Err(Error::usage(
                "request options configure hook is not available on a client with a request executor: the executor builds its own request",
            ));
        }
        let mut headers = HeaderMap::new();
        headers.insert(USER_AGENT, header_value(&self.shared.user_agent)?);
        headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
        for (name, value) in &operation.headers {
            headers.append(name.clone(), value.clone());
        }
        let body = match &operation.upload {
            Some(upload) => Some(upload.clone()),
            None => operation
                .body
                .as_ref()
                .map(|body| RequestBody::bytes(body.content_type.clone(), body.bytes.clone())),
        };
        if let Some(body) = &body {
            headers.insert(CONTENT_TYPE, header_value(body.content_type())?);
        }
        // basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads": the executor sees the
        // policy as the directive too, under the caller's headers so theirs wins: a raw
        // call's own `Cache-Control` (`Operation::header`, on above) as `prepare` keeps it,
        // and a request option's, inserted over it below.
        policy_directive(operation, &mut headers);
        let track = self.attach(operation, caller, &mut headers);
        for (name, value) in caller {
            headers.insert(name.clone(), value.clone());
        }
        let only_if_cached = only_if_cached(&headers);
        let mut request_options = operation.options.get().cloned().unwrap_or_default();
        // The policy has no effect off a GET, so a write's executor is not told cache-only
        // and refuses nothing as a miss.
        if operation.method != Method::GET
            && operation.options.cache_policy() != CachePolicy::Default
        {
            request_options = request_options.value(CachePolicy::Default);
        }
        let request = ExecutorRequest {
            operation: operation.info.clone(),
            method: operation.method.clone(),
            url: url.clone(),
            headers,
            body,
            // A create is idempotent when built while its origin honours keys (README,
            // "Idempotency keys"), and an executor that resends it must resend the same key.
            idempotent: self.eligible(operation),
            request_options,
            skip_auth: operation.skip_auth,
            retry_policy: self.policy_for(operation),
        };
        let hooks = &self.shared.hooks;
        let info = RequestInfo {
            method: operation.method.clone(),
            url: url.clone(),
            attempt: 1,
        };
        // Owed from here: a caller that drops this future mid-execute still gets the end.
        let mut request_end = RequestEnd::start(hooks, &info);
        let sent = executor.execute(request).await.map_err(map_executor_error);
        let duration = request_end.elapsed();
        let response = match sent {
            Err(error) => {
                request_end.end(&RequestResult::failed(
                    None,
                    duration,
                    &error,
                    error.is_retryable(),
                    None,
                ));
                return Err(error);
            }
            Ok(response) => response,
        };
        let status = response.status;
        let retry_after = retry_after_asked(status, &response.headers);
        let revalidated = revalidation(&operation.method, &response);
        if let Some(track) = &track {
            self.record(
                operation,
                track,
                response.url.as_ref().unwrap_or(&url),
                status,
                &response.headers,
                revalidated,
            );
        }
        let limit = self.shared.max_response_body_bytes;
        let finished = match final_status(status) {
            Err(error) => Err(error),
            Ok(()) if status.is_success() && response.body.len() > limit => Err(
                Error::response_too_large(limit, &operation.method, url.path()),
            ),
            Ok(()) => {
                let final_url = response.url.unwrap_or_else(|| url.clone());
                // No cache entry: a 304 the executor hands back is the app's own
                // revalidation, which this client cannot answer from a store it does not
                // have, so it is an `api_error` as an unanswerable 304 always is.
                self.finish(
                    operation,
                    &url,
                    final_url,
                    status,
                    response.headers,
                    response.body,
                    None,
                )
                .await
                .map_err(|error| error.answering_only_if_cached(only_if_cached))
            }
        };
        request_end.end(&RequestResult {
            status: Some(status),
            duration,
            error: finished.as_ref().err(),
            from_cache: revalidated && finished.is_ok(),
            retryable: finished.as_ref().is_err_and(Error::is_retryable),
            retry_after,
        });
        finished
    }

    /// The default executor's `execute`: this client's own loop over a request described
    /// from outside, answering the final response whatever its status. A failure's body
    /// is the diagnostic prefix the stack keeps, at most [`MAX_ERROR_BODY_BYTES`].
    pub(crate) async fn execute_default(
        &self,
        request: ExecutorRequest,
    ) -> Result<ExecutorResponse, Error> {
        let ExecutorRequest {
            operation: info,
            method,
            url,
            headers,
            body,
            idempotent,
            request_options,
            skip_auth,
            retry_policy,
        } = request;
        require_secure_endpoint_allowing(&url, &self.shared.development_http_hosts)?;
        if !url.username().is_empty() || url.password().is_some() {
            return Err(Error::usage(format!(
                "{} names a URL carrying credentials; use an access token or a session token",
                info.operation
            )));
        }
        // The stack authenticates what it sends: a URL an executor moved off the API origin
        // is refused before any credential is read. A localhost target is exempt, as it is
        // in basecamp-sdk, so a loopback test server is reachable. A listed development host
        // gets no such waiver: it is exempt from HTTPS only, so a request to one reaches past
        // here only when it is the base URL's own origin.
        if !is_localhost(&url) && !is_same_origin(&url, &self.shared.base_url) {
            return Err(Error::usage(format!(
                "refusing to attach credentials to a different origin than the base URL: {}",
                url.origin().ascii_serialization()
            )));
        }
        let mut operation = Operation::at(method, url.clone());
        operation.id = info.operation.clone();
        operation.info = info;
        operation.headers = headers
            .iter()
            .map(|(name, value)| (name.clone(), value.clone()))
            .collect();
        if let Some(bytes) = body.as_ref().and_then(RequestBody::as_bytes) {
            operation.body = Some(crate::operation::Body {
                content_type: body
                    .as_ref()
                    .map(|body| body.content_type().to_string())
                    .unwrap_or_default(),
                bytes: bytes.clone(),
            });
        }
        operation.upload = body;
        operation.idempotent = idempotent;
        operation.retry = Some(retry_policy);
        operation.as_given = true;
        operation.skip_auth = skip_auth;
        operation.options =
            Carried((!request_options.is_empty()).then(|| Arc::new(request_options)));

        let answered = self.attempt(&operation, &url, &[]).await?;
        // A cache-only read the store answered went nowhere: its fabricated 304 is answered
        // from the entry like any other, but the origin was never asked, so it is not a
        // revalidation (basecamp-sdk SPEC §13 "Revalidated responses").
        let sent = answered.sent;
        let revalidated = answered.status == StatusCode::NOT_MODIFIED
            && answered.url == url
            && answered
                .cached
                .as_ref()
                .is_some_and(|(_, entry)| !entry.etag.is_empty());
        if answered.status.is_success() || revalidated {
            let response = self
                .finish(
                    &operation,
                    &url,
                    answered.url,
                    answered.status,
                    answered.headers,
                    answered.body,
                    answered.cached,
                )
                .await?;
            let moved = (response.url != url).then_some(response.url);
            Ok(ExecutorResponse {
                status: response.status,
                headers: response.headers,
                body: response.body,
                url: moved,
                // The store answered the origin's 304. A redirected answer never gets here as
                // one: `attempt` drops the entry for it, so its 304 goes back raw below.
                not_modified: revalidated && sent,
            })
        } else {
            let moved = (answered.url != url).then_some(answered.url);
            Ok(ExecutorResponse {
                status: answered.status,
                headers: answered.headers,
                body: answered.body,
                url: moved,
                not_modified: false,
            })
        }
    }

    /// The policy an operation is sent under: its own, or the client's defaults for a raw
    /// call, and in either case no more attempts and no longer a first wait than the
    /// client allows. A call that is not idempotent is sent once whatever else says, save a
    /// create while the client's origin honours keys, which is sent under its retry block.
    pub(crate) fn policy_for(&self, operation: &Operation) -> RetryPolicy {
        self.policy_when(operation, self.eligible(operation))
    }

    /// The policy an operation is sent under when it is, or is not, retry-eligible.
    fn policy_when(&self, operation: &Operation, eligible: bool) -> RetryPolicy {
        let shared = &self.shared;
        if !eligible {
            return RetryPolicy::none();
        }
        let policy = operation.retry.clone().unwrap_or_else(|| RetryPolicy {
            attempts: shared.max_attempts,
            base_delay: shared.base_delay,
            retry_on: Cow::Borrowed(DEFAULT_RETRY_ON),
        });
        RetryPolicy {
            attempts: policy.attempts.min(shared.max_attempts).max(1),
            base_delay: policy.base_delay.min(shared.max_delay),
            retry_on: policy.retry_on,
        }
    }

    /// Sends the operation as many times as its retry budget and Fizzy's answers call for,
    /// and hands back the answer it stopped on with the body still unread.
    async fn attempt(
        &self,
        operation: &Operation,
        url: &Url,
        caller: &[(HeaderName, HeaderValue)],
    ) -> Result<Answered, Error> {
        if self.shared.cache.is_some()
            && CachePolicy::of(&operation.method, &operation.options) == CachePolicy::CacheOnly
        {
            // Boxed: not the common path, and inline it would grow every call's future.
            return Box::pin(self.answer_from_store(operation, url)).await;
        }
        // The waits a create grows into once its origin is known to honour keys are its
        // block's, from the first.
        let mut backoff = Backoff {
            attempt: 1,
            delay: self.policy_when(operation, true).base_delay,
            probed: false,
        };
        // Looked up once and carried across the attempts: a resend would find the same
        // entry, and the cache the SDK ships reads it off disk.
        let mut cached = None;

        loop {
            let once = self.attempt_once(operation, url, caller, &mut backoff, &mut cached);
            if let Some(answered) = once.await? {
                return Ok(answered);
            }
        }
    }

    /// One request, and what came of it: the answer the loop settles on, or `None` once
    /// the wait before the next attempt is over.
    ///
    /// The retry policy is read at each decision, after the answer is recorded: a create
    /// becomes retry-eligible the moment its origin says it honours keys, the attempts it
    /// already made counting.
    // One request's whole lifecycle, read top to bottom; split, its order is the first
    // thing lost.
    #[allow(clippy::too_many_lines)]
    async fn attempt_once(
        &self,
        operation: &Operation,
        url: &Url,
        caller: &[(HeaderName, HeaderValue)],
        backoff: &mut Backoff,
        cached: &mut Option<(String, CachedResponse)>,
    ) -> Result<Option<Answered>, Error> {
        let hooks = &self.shared.hooks;
        let attempt = backoff.attempt;
        let mut built = self.prepare(operation, url, cached).await?;
        // After the cache key is taken, so a token never keys the store; before the hops
        // are built from it, so each redirect hop carries it too.
        let track = self.attach(operation, caller, built.headers_mut());
        // Whether the `If-None-Match` on it is the cache's, which a redirect leaves behind.
        let validated = cached
            .as_ref()
            .is_some_and(|(_, entry)| !entry.etag.is_empty());
        let base = (
            built.method().clone(),
            built.headers().clone(),
            built.body().clone(),
        );
        let request = dressed(operation, caller, built)?;
        let target = moved_to(operation, url, &request)?;
        let info = RequestInfo {
            method: operation.method.clone(),
            url: target.clone(),
            attempt,
        };
        hooks.on_request_start(&info);
        let started = Instant::now();
        // Boxed: the hop state it carries would grow every call's future past what the
        // callers hold comfortably.
        let sent =
            Box::pin(self.transmit(operation, caller, target, (base, validated), request)).await;
        let duration = started.elapsed();

        // Whether the request that drew the answer asked for a cache-only one: the one sent
        // on the final hop, since `configure` runs again on each.
        let (final_url, response, only_if_cached, redirected) = match sent {
            Err(error) => {
                hooks.on_request_end(
                    &info,
                    &RequestResult::failed(None, duration, &error, error.is_retryable(), None),
                );
                // A create that may have reached the server, with no answer, probes while
                // its origin's support is unknown: a lost response, a timed-out attempt
                // (which this client retries like one) alike. A request that never left is
                // not ambiguous, and sends none.
                if !error.is_never_sent() {
                    self.probe_once(operation, backoff).await;
                }
                let again = error.is_retryable() && attempt < self.policy_for(operation).attempts;
                return if again {
                    self.resend(backoff, &info, operation, &error, None, "request failed")
                        .await;
                    Ok(None)
                } else {
                    Err(error)
                };
            }
            Ok(sent) => sent,
        };

        let status = response.status();
        // Before anything can consume the answer: a 503 before its retry and an error's
        // mapping capture alike.
        if let Some(track) = &track {
            self.record(
                operation,
                track,
                &final_url,
                status,
                response.headers(),
                false,
            );
        }
        // Only the count is kept: the policy itself, held across the awaits below, would
        // grow every call's future.
        let attempts = self.policy_for(operation).attempts;
        // A create's 409 `idempotency_in_progress` is its first attempt still running,
        // retried like a 503 while the create may be resent. The code is in the body, so
        // that 409 is read here and rebuilt; any other 409 is final.
        let (response, in_progress) =
            if status == StatusCode::CONFLICT && attempt < attempts && Self::carries_key(operation)
            {
                in_progress(response).await
            } else {
                (response, false)
            };
        // A 504 to a cache-only request is the cache saying it has nothing: a resend asks
        // the same cache the same question.
        let cache_miss = only_if_cached && status == StatusCode::GATEWAY_TIMEOUT;
        let retryable = (self
            .policy_for(operation)
            .retry_on
            .contains(&status.as_u16())
            || in_progress)
            && !cache_miss
            && !is_write_redirect(&operation.method, status);
        let retry_after = if in_progress {
            retry_after_seconds(response.headers())
        } else {
            retry_after_asked(status, response.headers())
        };
        let wait = match retry_after {
            Some(seconds) if seconds > 0 => Some(Duration::from_secs(seconds)),
            _ => None,
        };
        let too_long = wait.is_some_and(|wait| wait > self.shared.max_retry_after);
        // Evicted on the status, on every attempt and before the body is read: a 401 whose
        // body breaks off, or one a retry policy resends, still says the entry is no longer
        // this credential's to read, and a resend carries no validator of it.
        if self.evict_on(operation, status, cached.as_ref()).await {
            *cached = None;
        }
        // basecamp-sdk SPEC §17: a redirected answer is neither stored nor answered from the
        // entry, even one that ends back at the URL it left (its validator was left behind on
        // the first hop), so a 304 to it never replays the entry.
        if redirected {
            *cached = None;
        }
        if retryable && attempt < attempts && !too_long {
            let cause = Error::from_response(status, &operation.method, response.headers(), &[]);
            hooks.on_request_end(
                &info,
                &RequestResult::failed(Some(status), duration, &cause, retryable, retry_after),
            );
            self.resend(backoff, &info, operation, &cause, wait, "retryable status")
                .await;
            return Ok(None);
        }

        let (parts, body) = response.into_parts();
        match self.read_answer(operation, url, status, body).await {
            Ok(body) => Ok(Some(Answered {
                url: final_url,
                status,
                headers: parts.headers,
                body,
                cached: cached.take(),
                info,
                duration,
                retryable,
                retry_after,
                only_if_cached,
                sent: true,
            })),
            Err(error) => {
                let (error, retryable) = unread(operation, status, &parts.headers, error);
                let error = error.answering_only_if_cached(only_if_cached);
                hooks.on_request_end(
                    &info,
                    &RequestResult::failed(Some(status), duration, &error, retryable, retry_after),
                );
                if retryable && attempt < self.policy_for(operation).attempts {
                    self.resend(backoff, &info, operation, &error, None, "body broke off")
                        .await;
                    Ok(None)
                } else {
                    Err(error)
                }
            }
        }
    }

    /// A cache-only read on a client with a response cache (basecamp-sdk SPEC §13 "Cache
    /// Policy and Reactive Reads"): answered from the stored entry, sending nothing, as the
    /// 304 that entry would have drawn, so [`Client::finish`] rebuilds it with the entry's
    /// `Link` and `X-Total-Count`. Nothing stored, or a call the cache steps aside for (a
    /// caller header, a `configure` hook, no credential to key it by), is `cache_miss`:
    /// nothing local can answer it. The entry's URL is the request's: an answer that came
    /// from elsewhere is never stored.
    async fn answer_from_store(&self, operation: &Operation, url: &Url) -> Result<Answered, Error> {
        // A call the store steps aside for is a miss whoever asks: decided before the auth
        // strategy runs, so a failing or fetching one never stands in for it.
        if self.cacheable(operation).is_none() {
            return Err(Error::cache_miss());
        }
        let mut cached = None;
        self.prepare(operation, url, &mut cached).await?;
        match cached {
            Some((key, entry)) if !entry.etag.is_empty() => Ok(Answered {
                url: url.clone(),
                status: StatusCode::NOT_MODIFIED,
                headers: HeaderMap::new(),
                body: Bytes::new(),
                cached: Some((key, entry)),
                info: RequestInfo {
                    method: operation.method.clone(),
                    url: url.clone(),
                    attempt: 1,
                },
                duration: Duration::ZERO,
                retryable: false,
                retry_after: None,
                only_if_cached: true,
                sent: false,
            }),
            _ => Err(Error::cache_miss()),
        }
    }

    /// Tells the hooks a resend is coming, waits it out — `wait` when Fizzy named one,
    /// the backoff otherwise — and moves the loop on to the next attempt.
    async fn resend(
        &self,
        backoff: &mut Backoff,
        info: &RequestInfo,
        operation: &Operation,
        error: &Error,
        wait: Option<Duration>,
        why: &str,
    ) {
        crate::trace::debug(&operation.id, backoff.attempt, &format!("{why}, retrying"));
        self.shared.hooks.on_retry(info, backoff.attempt + 1, error);
        self.wait(wait.unwrap_or(backoff.delay)).await;
        backoff.delay = self.next_delay(backoff.delay);
        backoff.attempt += 1;
    }

    /// Reads the body of the answer an attempt settled on: whole, up to the cap, for a
    /// success; no more than the diagnostic prefix a failure keeps, for anything else.
    async fn read_answer(
        &self,
        operation: &Operation,
        url: &Url,
        status: StatusCode,
        body: Body,
    ) -> Result<Bytes, Error> {
        if status.is_success() {
            let bound = self.shared.max_response_body_bytes;
            read_body(body, bound, &operation.method, url.path()).await
        } else {
            body.prefix(MAX_ERROR_BODY_BYTES).await
        }
    }

    /// Where an operation goes. Whatever the path was — relative, absolute, pasted — the
    /// resolved URL has to sit on the Fizzy origin the client was built for: every request
    /// carries the credentials, and this is the one place all of them pass through.
    pub(crate) fn url_for(&self, operation: &Operation) -> Result<Url, Error> {
        let mut url = match &operation.url {
            Some(url) => url.clone(),
            None => self
                .shared
                .base_url
                .join(operation.path.trim_start_matches('/'))?,
        };
        if !operation.query.is_empty() {
            url.query_pairs_mut().extend_pairs(&operation.query);
        }
        require_secure_endpoint_allowing(&url, &self.shared.development_http_hosts)?;
        if !url.username().is_empty() || url.password().is_some() {
            return Err(Error::usage(format!(
                "{} names a URL carrying credentials; use an access token or a session token",
                operation.id
            )));
        }
        if !is_same_origin(&url, &self.shared.base_url) {
            return Err(Error::usage(format!(
                "{} resolves off the Fizzy origin {}, onto {}",
                operation.id,
                self.shared.base_url.origin().ascii_serialization(),
                url.origin().ascii_serialization()
            )));
        }
        Ok(url)
    }

    /// Builds the request for one attempt, and looks the response cache up the first time
    /// it is asked for a key. `cached` carries the entry — or the empty stand-in that says
    /// "cacheable, nothing stored" — from one attempt to the next.
    async fn prepare(
        &self,
        operation: &Operation,
        url: &Url,
        cached: &mut Option<(String, CachedResponse)>,
    ) -> Result<Request<Bytes>, Error> {
        let mut request = Request::builder()
            .method(operation.method.clone())
            .uri(url.as_str())
            .body(Bytes::new())
            .map_err(Error::from_std)?;
        let headers = request.headers_mut();
        if !operation.as_given {
            headers.insert(USER_AGENT, header_value(&self.shared.user_agent)?);
            headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
        }
        // basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads": the policy's directive,
        // before the caller's headers, so a caller `Cache-Control` (a raw call's own, or one
        // handed to the default executor) replaces it. Each retry and redirect hop is built
        // from this request, so each carries it.
        policy_directive(operation, headers);
        for (name, value) in &operation.headers {
            headers.append(name.clone(), value.clone());
        }
        let given_type = operation.as_given && headers.contains_key(CONTENT_TYPE);
        if let Some(body) = &operation.body {
            if !given_type {
                headers.insert(CONTENT_TYPE, header_value(&body.content_type)?);
            }
            *request.body_mut() = body.bytes.clone();
        } else if let Some(upload) = &operation.upload {
            if !given_type {
                headers.insert(CONTENT_TYPE, header_value(upload.content_type())?);
            }
            if let Some(length) = upload.length() {
                headers.insert(CONTENT_LENGTH, HeaderValue::from(length));
            }
        }
        let cache = self.cacheable(operation);
        // What the auth strategy sets is told from what was there before it ran, so every
        // header it writes keys the cache, whatever its name. A header added below the SDK
        // (a transport, or an executor wrapper adding one the strategy never set) is not a
        // credential the SDK sees, and is outside the key by contract (basecamp-sdk SPEC §17).
        // Boxed, as it is held across the strategy's await: inline it grows every call's future.
        let unauthenticated = cache.map(|_| Box::new(request.headers().clone()));
        // A request sent without the client's auth strategy carries only the credentials in
        // its own headers: the magic-link flow, signing in before there are any.
        if !operation.skip_auth {
            self.shared.auth.authenticate(&mut request).await?;
        }

        let key = match cache.zip(unauthenticated) {
            None => None,
            Some((cache, before)) => match sent_identity(operation, &before, request.headers()) {
                None => None,
                Some(identity) => {
                    let key = cache_key(url.as_str(), &identity);
                    if cached.as_ref().is_none_or(|(held, _)| *held != key) {
                        *cached = self.look_up(cache, &key).await;
                    }
                    Some(key)
                }
            },
        };
        if key.is_none() {
            *cached = None;
        }
        if let Some((_, entry)) = cached.as_ref()
            && !entry.etag.is_empty()
        {
            let validator = header_value(&entry.etag)?;
            request.headers_mut().insert(IF_NONE_MATCH, validator);
        }
        Ok(request)
    }

    /// What the cache holds for a key, as the attempt should carry it: the stored entry, an
    /// empty stand-in when there is nothing stored, and nothing at all when what is stored
    /// is longer than the client would hold — which is thrown away on the way past.
    async fn look_up(
        &self,
        cache: &Arc<dyn ResponseCache>,
        key: &str,
    ) -> Option<(String, CachedResponse)> {
        match cache_get(cache, key).await {
            Some(entry) if entry.body.len() <= self.shared.max_response_body_bytes => {
                Some((key.to_string(), entry))
            }
            Some(_) => {
                cache_invalidate(cache, key).await;
                None
            }
            None => Some((key.to_string(), CachedResponse::default())),
        }
    }

    /// The cache the operation reads and writes, when there is one to use. Cached bodies
    /// are held per identity, so a request that goes out without credentials is not
    /// cached: there would be nothing to tell one caller's copy from another's.
    fn cacheable(&self, operation: &Operation) -> Option<&Arc<dyn ResponseCache>> {
        if operation.no_cache
            || operation.method != Method::GET
            || operation.options.steps_aside_cache()
            // A raw call's own headers (`Operation::header`) are caller headers too: the
            // store steps aside for them as for request-option ones (basecamp-sdk SPEC §17).
            // A default executor's handed headers are the whole request, so only a
            // conditional of their own does.
            || (!operation.as_given && !operation.headers.is_empty())
            || (operation.as_given && conditional(&operation.headers))
        {
            None
        } else {
            self.shared.cache.as_ref()
        }
    }

    /// Sends one request and follows the redirects a GET or HEAD is answered with, up to
    /// [`MAX_REDIRECTS`] hops, as long as they stay on the Fizzy origin. Hands back the
    /// URL the answer came from along with the answer, and whether the request that drew
    /// it carried `Cache-Control: only-if-cached`.
    ///
    /// A hop off the origin is refused rather than followed: Fizzy's API never sends one,
    /// and following it would carry the credentials — the ones the client puts on, and any
    /// the transport adds of its own — somewhere they were never meant to go. A default
    /// executor's request to a localhost URL off the base origin, which
    /// [`Client::execute_default`] lets through for a loopback test server, may also hop
    /// within that URL's own origin, where its credentials have already gone, and only
    /// there: not to another loopback port, and not on to the base origin.
    ///
    /// A write's redirect is never followed, on any origin (basecamp-sdk SPEC §13 "Redirect
    /// Handling"): after the refusals above, the 3xx answering anything but a GET or HEAD is
    /// handed back as the answer, which maps to `api_error` carrying its status and request
    /// id, and nothing is sent to its `Location`. Resending a write there (a 307 or 308)
    /// applies it somewhere the caller never chose; turning it into a GET (a 301, 302 or 303)
    /// reads that place back as the write's success though nothing was written.
    ///
    /// `base` is the request as the SDK built it, before the caller's options, and
    /// whether its `If-None-Match` is the cache's. Each hop is built from it, then gets
    /// the caller's headers and `configure` as the first did, so a caller's own
    /// validator goes along, and the cache's, which belonged to the URL the request left,
    /// does not.
    async fn transmit(
        &self,
        operation: &Operation,
        caller: &[(HeaderName, HeaderValue)],
        mut url: Url,
        (mut base, mut validated): (Outgoing, bool),
        mut request: Request<Bytes>,
    ) -> Result<(Url, HttpResponse<Body>, bool, bool), Error> {
        let mut hops = 0;
        // The one origin every hop must stay on, fixed before the first: the base origin,
        // or, for a default executor's request handed on a loopback URL off it, that URL's
        // own origin. A loopback chain never reaches the base origin either, where it would
        // pick up credentials the loopback server never saw.
        let origin = if operation.as_given
            && is_localhost(&url)
            && !is_same_origin(&url, &self.shared.base_url)
        {
            url.clone()
        } else {
            self.shared.base_url.clone()
        };
        // A default executor's body: a file or stream goes out through `send_stream`, opened
        // afresh for each request that carries it, a redirect that keeps the body included.
        let mut upload = operation.upload.as_ref();
        loop {
            let cache_only = only_if_cached(request.headers());
            // The method on the wire, after the caller's `configure`: what a redirect answers.
            let follows = matches!(*request.method(), Method::GET | Method::HEAD);
            let response = match upload {
                Some(body) if body.as_bytes().is_none() => {
                    Box::pin(self.send_upload(operation, request, body)).await?
                }
                _ => {
                    // Empty options take the entry point the call always took.
                    let response = match operation.options.get() {
                        Some(options) => {
                            self.shared.http.send_with_options(request, options).await?
                        }
                        None => self.shared.http.send(request).await?,
                    };
                    if let Some(body) = upload
                        && let Some(bytes) = body.as_bytes()
                    {
                        body.report_progress(bytes.len() as u64);
                    }
                    response
                }
            };
            let status = response.status();
            match redirect_target(&url, &response) {
                None => return Ok((url, response, cache_only, hops > 0)),
                Some(next) => {
                    // A listed development host passes this, but only the same-origin
                    // check below decides where a hop may go: an https base never follows
                    // a redirect down to one.
                    require_secure_endpoint_allowing(&next, &self.shared.development_http_hosts)?;
                    if !next.username().is_empty() || next.password().is_some() {
                        return Err(Error::usage(format!(
                            "{} redirected to a URL carrying credentials",
                            operation.id
                        )));
                    }
                    if !is_same_origin(&next, &origin) {
                        return Err(Error::usage(format!(
                            "{} redirected off the Fizzy origin to {}",
                            operation.id,
                            next.origin().ascii_serialization()
                        )));
                    }
                    // A write's redirect is the answer: never resent, never turned into a
                    // GET. After the refusals, so a foreign or credentialed Location is
                    // still the usage error for every method.
                    if !follows {
                        return Ok((url, response, cache_only, hops > 0));
                    }
                    // After the origin checks, so a foreign hop at the limit is
                    // still the usage refusal, never the retryable limit error.
                    if hops == MAX_REDIRECTS {
                        return Err(Error::new(
                            ErrorCode::Network,
                            format!(
                                "{} redirected more than {MAX_REDIRECTS} times",
                                operation.id
                            ),
                        )
                        .retryable());
                    }
                    let hop = redirected(base, validated, status, &next)?;
                    validated = false;
                    base = (
                        hop.method().clone(),
                        hop.headers().clone(),
                        hop.body().clone(),
                    );
                    // A 307 or 308 sends the body again; any other hop drops it.
                    if !matches!(status.as_u16(), 307 | 308) {
                        upload = None;
                    }
                    request = dressed(operation, caller, hop)?;
                    url = moved_to(operation, &next, &request)?;
                    hops += 1;
                }
            }
        }
    }

    /// Sends one request whose body is a file or a stream: opened here, read as the
    /// transport writes it, with progress reported per piece.
    async fn send_upload(
        &self,
        operation: &Operation,
        request: Request<Bytes>,
        body: &RequestBody,
    ) -> Result<HttpResponse<Body>, Error> {
        let opened = body.open_with_progress().await.map_err(Error::network)?;
        let stream = opened.map(|chunk| chunk.map_err(Error::network));
        let (parts, _) = request.into_parts();
        let request = Request::from_parts(parts, Body::from_stream(stream, body.length()));
        let empty = RequestOptions::new();
        let options = operation.options.get().unwrap_or(&empty);
        self.shared.http.send_stream(request, options).await
    }

    #[allow(clippy::too_many_arguments)]
    async fn finish(
        &self,
        operation: &Operation,
        url: &Url,
        final_url: Url,
        status: StatusCode,
        headers: HeaderMap,
        body: Bytes,
        cached: Option<(String, CachedResponse)>,
    ) -> Result<Response, Error> {
        // An answer that arrived from somewhere other than where the request went is not
        // the document the cache holds under the request's key, and is not stored there.
        let cached = if final_url == *url { cached } else { None };

        // README, "Read-your-writes tokens": a response the server marked stale is never
        // stored, nor written back over an entry, so a later read never answers from it.
        let stale = Freshness::of(&headers) == Freshness::Stale;
        if status == StatusCode::NOT_MODIFIED {
            return match cached {
                Some((key, entry)) if !entry.etag.is_empty() => {
                    // Answered from the entry the request revalidated, and stored back only
                    // over that entry: a response another request stored meanwhile is newer
                    // than this 304 and keeps its place.
                    let snapshot = entry.clone();
                    let (headers, refreshed) = revalidated(headers, entry);
                    let body = refreshed.body.clone();
                    if let Some(refreshed) = refreshed.changed
                        && !stale
                        && let Some(cache) = self.cacheable(operation)
                    {
                        cache_set_if_unchanged(cache, &key, snapshot, refreshed).await;
                    }
                    Ok(Response {
                        status: StatusCode::OK,
                        headers,
                        body,
                        url: final_url,
                        from_cache: true,
                    })
                }
                _ => Err(Error::api(
                    304,
                    "304 received but no cached response available",
                )),
            };
        }

        if status.is_success() {
            if let (Some((key, _)), Some(cache)) = (cached, self.cacheable(operation))
                && !stale
                && let Some(etag) = headers.get(ETAG).and_then(|value| value.to_str().ok())
            {
                cache_set(
                    cache,
                    &key,
                    CachedResponse {
                        etag: etag.to_string(),
                        body: body.clone(),
                        link: joined(&headers, &LINK),
                        total_count: joined(&headers, &X_TOTAL_COUNT),
                    },
                )
                .await;
            }
            Ok(Response {
                status,
                headers,
                body,
                url: final_url,
                from_cache: false,
            })
        } else {
            Err(Error::from_response(
                status,
                &operation.method,
                &headers,
                &body,
            ))
        }
    }

    /// Removes the entry a request was keyed to when its answer says the credential no
    /// longer reads it or the resource is gone: 401, 403, 404 or 410 (basecamp-sdk SPEC §17
    /// "Cache Algorithm"), wherever the answer came from.
    async fn evict_on(
        &self,
        operation: &Operation,
        status: StatusCode,
        cached: Option<&(String, CachedResponse)>,
    ) -> bool {
        let evicting = matches!(status.as_u16(), 401 | 403 | 404 | 410);
        if evicting
            && let Some((key, _)) = cached
            && let Some(cache) = self.cacheable(operation)
        {
            cache_invalidate(cache, key).await;
        }
        evicting
    }

    pub(crate) async fn wait(&self, delay: Duration) {
        let jitter = match u64::try_from(self.shared.max_jitter.as_millis()).unwrap_or(u64::MAX) {
            0 => Duration::ZERO,
            millis => Duration::from_millis(rand::random_range(0..millis)),
        };
        tokio::time::sleep(delay + jitter).await;
    }

    pub(crate) fn next_delay(&self, delay: Duration) -> Duration {
        (delay * 2).min(self.shared.max_delay)
    }
}

/// An operation the hooks have been told the start of and are still owed the end of. It
/// reports the end whichever way the operation leaves: [`Running::finished`] with the
/// outcome, or the drop that comes instead when the caller abandons the future.
struct Running<'a> {
    hooks: &'a Arc<dyn Hooks>,
    info: &'a OperationInfo,
    state: Option<OperationState>,
    started: Instant,
}

impl Running<'_> {
    fn finished(&mut self, outcome: Result<(), &Error>) {
        if let Some(state) = self.state.take() {
            self.hooks
                .on_operation_end(self.info, state, outcome, self.started.elapsed());
        }
    }
}

impl Drop for Running<'_> {
    fn drop(&mut self) {
        if self.state.is_some() {
            self.finished(Err(&Error::cancelled()));
        }
    }
}

/// A request whose `on_request_start` has fired and whose `on_request_end` is owed.
/// [`RequestEnd::end`] pays it with the request's result; a future dropped before then
/// (Rust's cancellation: a caller's `tokio::time::timeout` or `select!`) pays it on drop
/// with [`Error::cancelled`], so the request hooks pair up however the call ends, as the
/// operation hooks do ([`Running`]).
struct RequestEnd<'a> {
    hooks: &'a Arc<dyn Hooks>,
    info: &'a RequestInfo,
    started: Instant,
    owed: bool,
}

impl<'a> RequestEnd<'a> {
    /// Fires `on_request_start` and owes its end.
    fn start(hooks: &'a Arc<dyn Hooks>, info: &'a RequestInfo) -> RequestEnd<'a> {
        hooks.on_request_start(info);
        RequestEnd {
            hooks,
            info,
            started: Instant::now(),
            owed: true,
        }
    }

    /// How long the request has run since its start was reported.
    fn elapsed(&self) -> Duration {
        self.started.elapsed()
    }

    /// Fires `on_request_end` with `result`, once.
    fn end(&mut self, result: &RequestResult<'_>) {
        if self.owed {
            self.owed = false;
            self.hooks.on_request_end(self.info, result);
        }
    }
}

impl Drop for RequestEnd<'_> {
    fn drop(&mut self) {
        if self.owed {
            let error = Error::cancelled();
            self.end(&RequestResult::failed(
                None,
                self.elapsed(),
                &error,
                false,
                None,
            ));
        }
    }
}

/// One answer from Fizzy, body read: what the retry loop settled on, the URL it came from
/// once any redirects were followed, and what the hooks still have to be told about it
/// once the body has been dealt with.
struct Answered {
    url: Url,
    status: StatusCode,
    headers: HeaderMap,
    body: Bytes,
    cached: Option<(String, CachedResponse)>,
    info: RequestInfo,
    duration: Duration,
    retryable: bool,
    retry_after: Option<u64>,
    /// The request as sent asked for a cache-only answer (`Cache-Control: only-if-cached`).
    only_if_cached: bool,
    /// Whether a request went out for it: not for a cache-only read the store answered.
    sent: bool,
}

/// Whether an app executor's answer is its cache's revalidation (basecamp-sdk SPEC §13
/// "Revalidated responses"): its flag, read only on a GET answered 2xx. A 304 handed back is
/// `api_error` whatever the flag says.
fn revalidation(method: &Method, response: &ExecutorResponse) -> bool {
    response.not_modified && *method == Method::GET && response.status.is_success()
}

/// The policy's directive (basecamp-sdk SPEC §13 "Cache Policy and Reactive Reads"), unless
/// the operation carries a `Cache-Control` of its own (a raw call's `Operation::header`, or
/// one handed to the default executor), which wins.
fn policy_directive(operation: &Operation, headers: &mut HeaderMap) {
    if !operation
        .headers
        .iter()
        .any(|(name, _)| *name == CACHE_CONTROL)
    {
        CachePolicy::of(&operation.method, &operation.options).set_directive(headers);
    }
}

/// The identity of the request as it goes out. The default executor's handed headers go on
/// over the auth strategy's (`given_over_credentials`, in `dressed`), so a wrapper that hands
/// its own value for a header the strategy set is keyed by that value, never the strategy's:
/// the answer is the handed identity's.
///
/// Every header on the request before the strategy ran is keyed by name too, beside the ones
/// the value diff finds: a strategy that writes a value already there (the `User-Agent` the
/// client set, a header a wrapper handed) is invisible to the diff, and only a header already
/// there can be masked so. The request conditionals are left out (`If-None-Match`,
/// `If-Modified-Since`, `Cache-Control`, `Content-Length`), so a default, network-only and
/// cache-only read, and the 304 that revalidates one, compute one key. This fails safe: a
/// wrapper that hands a per-call header (a trace id, say) never hits the store, since every
/// call is keyed apart.
fn sent_identity(operation: &Operation, before: &HeaderMap, after: &HeaderMap) -> Option<String> {
    let present = before.keys().filter(|name| {
        ![
            IF_NONE_MATCH,
            IF_MODIFIED_SINCE,
            CACHE_CONTROL,
            CONTENT_LENGTH,
        ]
        .contains(name)
            // A read's tokens say how fresh an answer must be, not whose it is: a request
            // handed to the default executor carries its client's, and keys the entry
            // without them.
            && *name != FRESH_AFTER
    });
    if operation.as_given {
        let mut sent = after.clone();
        given_over_credentials(&operation.headers, &mut sent);
        identity(before, after, &sent, present)
    } else {
        identity(before, after, after, present)
    }
}

/// Every credential the SDK sees on the request when it builds it, for keying the cache
/// (basecamp-sdk SPEC §17 "Cache Key"): `Authorization`, `Cookie` and any other header the
/// client's auth strategy set (one that
/// differs between `before` and `after` it ran), each by name and its value as `sent`, one
/// `name:value` line per name in sorted order, repeated fields joined by NUL. So a bearer
/// identity and a cookie session, or two sessions in a second `Cookie` field, never share
/// an entry. `None`, so the read is not cached, when it carries none or one is not text.
fn identity<'a>(
    before: &'a HeaderMap,
    after: &'a HeaderMap,
    sent: &'a HeaderMap,
    handed: impl Iterator<Item = &'a HeaderName>,
) -> Option<String> {
    use std::fmt::Write;
    let mut names: Vec<&HeaderName> = vec![&AUTHORIZATION, &COOKIE];
    for name in handed {
        if !names.contains(&name) {
            names.push(name);
        }
    }
    for name in after.keys() {
        if !names.contains(&name) && !after.get_all(name).iter().eq(before.get_all(name).iter()) {
            names.push(name);
        }
    }
    let after = sent;
    names.sort_by(|a, b| a.as_str().cmp(b.as_str()));
    let mut lines = String::new();
    for name in names {
        let values = after
            .get_all(name)
            .iter()
            .map(|value| value.to_str().ok())
            .collect::<Option<Vec<_>>>()?;
        if !values.is_empty() {
            let _ = writeln!(lines, "{name}:{}", values.join("\0"));
        }
    }
    (!lines.is_empty()).then_some(lines)
}

const X_TOTAL_COUNT: HeaderName = HeaderName::from_static("x-total-count");

/// A header's values as one, the way HTTP lets repeated fields be combined; `None` when it
/// is absent or no value is text. A value that is not text is skipped, so one unreadable
/// field cannot hide the others (a `rel="next"` in a later `Link` field, say).
pub(crate) fn joined(headers: &HeaderMap, name: &HeaderName) -> Option<String> {
    let values = headers
        .get_all(name)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .collect::<Vec<_>>();
    (!values.is_empty()).then(|| values.join(", "))
}

/// What a 304 is answered with, and what the cache should hold after it.
struct Revalidated {
    body: Bytes,
    /// The entry to store back, when the 304 moved anything in it.
    changed: Option<CachedResponse>,
}

/// Rebuilds a 304 from the cached entry. The body is the cached one. For `Link` and
/// `X-Total-Count` the 304's own value wins and the cached one fills in where it sent none,
/// so a page read off a bare 304 still has its continuation and its count. The merged
/// headers, and the 304's `ETag` if it sent one, become the entry, so a later 304 restores
/// the newest continuation rather than the one first stored; the caller stores it only over
/// the entry it was made from.
fn revalidated(mut headers: HeaderMap, entry: CachedResponse) -> (HeaderMap, Revalidated) {
    for (name, cached) in [(&LINK, &entry.link), (&X_TOTAL_COUNT, &entry.total_count)] {
        if !headers.contains_key(name)
            && let Some(value) = cached
                .as_deref()
                .and_then(|v| HeaderValue::from_str(v).ok())
        {
            headers.insert(name.clone(), value);
        }
    }
    let refreshed = CachedResponse {
        etag: headers
            .get(ETAG)
            .and_then(|value| value.to_str().ok())
            .filter(|etag| !etag.is_empty())
            .map_or_else(|| entry.etag.clone(), str::to_string),
        body: entry.body.clone(),
        link: joined(&headers, &LINK).or_else(|| entry.link.clone()),
        total_count: joined(&headers, &X_TOTAL_COUNT).or_else(|| entry.total_count.clone()),
    };
    let changed = (refreshed != entry).then_some(refreshed);
    (
        headers,
        Revalidated {
            body: entry.body,
            changed,
        },
    )
}

/// The cache is whatever the caller supplied, and the one the SDK ships keeps its entries in
/// files. So every read and write of it goes to the blocking pool: a file read on the
/// runtime's own thread stalls every other task sharing that thread. A cache that cannot be
/// reached is a miss, which is what any other failure to read it is too.
async fn cache_get(cache: &Arc<dyn ResponseCache>, key: &str) -> Option<CachedResponse> {
    let cache = cache.clone();
    let key = key.to_string();
    tokio::task::spawn_blocking(move || cache.get(&key))
        .await
        .ok()
        .flatten()
}

async fn cache_set(cache: &Arc<dyn ResponseCache>, key: &str, response: CachedResponse) {
    let cache = cache.clone();
    let key = key.to_string();
    let _ = tokio::task::spawn_blocking(move || cache.set(&key, response)).await;
}

async fn cache_set_if_unchanged(
    cache: &Arc<dyn ResponseCache>,
    key: &str,
    expected: CachedResponse,
    response: CachedResponse,
) {
    let cache = cache.clone();
    let key = key.to_string();
    let _ = tokio::task::spawn_blocking(move || cache.set_if_unchanged(&key, &expected, response))
        .await;
}

async fn cache_invalidate(cache: &Arc<dyn ResponseCache>, key: &str) {
    let cache = cache.clone();
    let key = key.to_string();
    let _ = tokio::task::spawn_blocking(move || cache.invalidate(&key)).await;
}

#[cfg(feature = "reqwest")]
fn shipped_http_client(timeout: Duration) -> Result<Arc<dyn HttpClient>, Error> {
    Ok(Arc::new(crate::http::ReqwestClient::with_timeout(timeout)?))
}

#[cfg(not(feature = "reqwest"))]
fn shipped_storage_client() -> Result<Arc<dyn HttpClient>, Error> {
    Err(Error::usage(
        "no HTTP client for an upload's storage request: name one with ClientBuilder::storage_http_client, or enable the reqwest feature",
    ))
}

/// The shipped storage client: not the API's, whose [`ClientBuilder::timeout`] would cap
/// every upload as a whole, but [`crate::http::ReqwestClient::storage`].
#[cfg(feature = "reqwest")]
fn shipped_storage_client() -> Result<Arc<dyn HttpClient>, Error> {
    Ok(Arc::new(crate::http::ReqwestClient::storage()?))
}

fn storage_client(named: Option<Arc<dyn HttpClient>>, stall: Duration) -> StorageClient {
    StorageClient {
        http: match named {
            Some(http) => StorageHttp::Named(http),
            None => StorageHttp::Shipped(std::sync::OnceLock::new()),
        },
        stall,
    }
}

#[cfg(not(feature = "reqwest"))]
fn shipped_http_client(_timeout: Duration) -> Result<Arc<dyn HttpClient>, Error> {
    Err(Error::usage(
        "no HTTP client: supply one with ClientBuilder::http_client, or enable the reqwest feature",
    ))
}

/// A 3xx (not a 304) answering anything but a GET or HEAD: a write's redirect, which is its
/// answer (basecamp-sdk SPEC §13 "Redirect Handling") and so final. Resent to the same URL it
/// would draw the same 3xx, so a retry policy that lists the status never resends it.
fn is_write_redirect(method: &Method, status: StatusCode) -> bool {
    status.is_redirection()
        && status != StatusCode::NOT_MODIFIED
        && !matches!(*method, Method::GET | Method::HEAD)
}

/// Where a redirect points, when the answer is one and says where. A 3xx without a
/// `Location`, or with one that is not a URL, is handed back as the answer it is.
fn redirect_target(url: &Url, response: &HttpResponse<Body>) -> Option<Url> {
    let status = response.status();
    if status.is_redirection() && status != StatusCode::NOT_MODIFIED {
        response
            .headers()
            .get("location")
            .and_then(|value| value.to_str().ok())
            .and_then(|location| url.join(location).ok())
    } else {
        None
    }
}

/// Whether headers handed to the default executor carry a conditional of their own: the
/// caller's revalidation, which the cache steps aside for as it does for a caller's
/// request-option headers, rather than replace its validator with the cache's and answer
/// its 304 from an entry it never named.
fn conditional(headers: &[(HeaderName, HeaderValue)]) -> bool {
    headers
        .iter()
        .any(|(name, _)| *name == IF_NONE_MATCH || *name == IF_MODIFIED_SINCE)
}

/// A request as the SDK built it, before the caller's options: method, headers and body.
type Outgoing = (Method, HeaderMap, Bytes);

/// The request with the caller's headers, then its `configure` hook, after the SDK's last
/// word on it — SPEC §13's order, on every request the call sends.
fn dressed(
    operation: &Operation,
    caller: &[(HeaderName, HeaderValue)],
    mut request: Request<Bytes>,
) -> Result<Request<Bytes>, Error> {
    if operation.as_given {
        given_over_credentials(&operation.headers, request.headers_mut());
    }
    if let Some(options) = operation.options.get() {
        options.apply(caller, &mut request)?;
    }
    Ok(request)
}

/// The default executor's half of SPEC §13's order: the request it was handed already
/// carries the caller's headers, so they go on after the credentials, as the ordinary stack
/// puts them on after its auth, and a same-named header the auth strategy set gives way.
/// Every value of a given name is kept, so a repeated field goes out as it was handed. The
/// credentials and the transport's headers stay as the stack built them: the stack
/// authenticates what it sends. `Accept`, `User-Agent` and `Content-Type` are the given
/// request's, save that a hop that drops its body drops its `Content-Type` with it, so that
/// one goes back on only while the request still carries one.
fn given_over_credentials(given: &[(HeaderName, HeaderValue)], headers: &mut HeaderMap) {
    let framed = headers.contains_key(CONTENT_TYPE);
    let mut replaced: Vec<&HeaderName> = Vec::new();
    for (name, value) in given {
        if crate::request_options::credential_or_transport(name)
            || (*name == CONTENT_TYPE && !framed)
        {
            continue;
        }
        if !replaced.contains(&name) {
            headers.remove(name);
            replaced.push(name);
        }
        headers.append(name.clone(), value.clone());
    }
}

/// Where a request is going: a `configure` hook may have moved it within the origin, and
/// the answer is read, its `Link` and any `Location` resolved, against where it went.
fn moved_to(operation: &Operation, url: &Url, request: &Request<Bytes>) -> Result<Url, Error> {
    if operation.options.has_configure() {
        Ok(Url::parse(&request.uri().to_string())?)
    } else {
        Ok(url.clone())
    }
}

/// The request to send to `next`, from the one the SDK built for the hop before: the same,
/// reduced to a GET when the status asks for it, and without the cache's validator
/// (`validated`), which belonged to the URL the request left. A validator that is not the
/// cache's is the caller's own and goes along.
fn redirected(
    (method, mut headers, body): Outgoing,
    validated: bool,
    status: StatusCode,
    next: &Url,
) -> Result<Request<Bytes>, Error> {
    if validated {
        headers.remove(IF_NONE_MATCH);
    }
    let keeps_method = method == Method::GET
        || method == Method::HEAD
        || status == StatusCode::TEMPORARY_REDIRECT
        || status == StatusCode::PERMANENT_REDIRECT;
    let (method, body) = if keeps_method {
        (method, body)
    } else {
        headers.remove(CONTENT_TYPE);
        headers.remove(CONTENT_LENGTH);
        (Method::GET, Bytes::new())
    };
    let mut request = Request::builder()
        .method(method)
        .uri(next.as_str())
        .body(body)
        .map_err(Error::from_std)?;
    *request.headers_mut() = headers;
    Ok(request)
}

/// The builder's development hosts, each normalized, or the first malformed one's `usage`.
fn development_hosts(entries: &[String]) -> Result<Vec<String>, Error> {
    entries
        .iter()
        .map(|entry| crate::security::development_host(entry))
        .collect()
}

fn parse_base_url(base_url: &str, development_hosts: &[String]) -> Result<Url, Error> {
    let mut url = Url::parse(base_url)
        .map_err(|error| Error::usage(format!("base URL {base_url}: {error}")))?;
    require_secure_endpoint_allowing(&url, development_hosts)?;
    if !url.username().is_empty() || url.password().is_some() {
        return Err(Error::usage(
            "base URL must not carry credentials; use an access token or a session token",
        ));
    }
    if !url.path().ends_with('/') {
        url.set_path(&format!("{}/", url.path()));
    }
    Ok(url)
}

/// The wait Fizzy asked for, on the two statuses that carry one.
fn retry_after_asked(status: StatusCode, headers: &HeaderMap) -> Option<u64> {
    if status == StatusCode::TOO_MANY_REQUESTS || status == StatusCode::SERVICE_UNAVAILABLE {
        retry_after_seconds(headers)
    } else {
        None
    }
}

fn header_value(value: &str) -> Result<HeaderValue, Error> {
    HeaderValue::from_str(value)
        .map_err(|_| Error::usage(format!("{value:?} is not a valid header value")))
}

/// Reads a body up to the bound and refuses it on the first byte past. A body exactly at
/// the bound reads whole; one declared past it never starts.
/// The error for a body that could not be read, and whether the SDK would ask for the
/// answer again given an attempt to spare: a success whose body broke off, it would; a
/// refusal it would not, and that keeps its status over the reason its body was lost.
fn unread(
    operation: &Operation,
    status: StatusCode,
    headers: &HeaderMap,
    error: Error,
) -> (Error, bool) {
    let retryable = status.is_success() && error.is_retryable();
    let error = if status.is_success() {
        error
    } else {
        Error::from_response(status, &operation.method, headers, &[]).refusing(error)
    };
    (error, retryable)
}

/// Whether a request asks for a cache-only answer: a `Cache-Control` field naming the
/// `only-if-cached` directive, in any case, among any others.
pub(crate) fn only_if_cached(headers: &HeaderMap) -> bool {
    headers.get_all(CACHE_CONTROL).iter().any(|value| {
        value.to_str().is_ok_and(|value| {
            value
                .split(',')
                .any(|directive| directive.trim().eq_ignore_ascii_case("only-if-cached"))
        })
    })
}

/// Where the retry loop stands: which attempt is next, and how long the wait before it is.
struct Backoff {
    attempt: u32,
    delay: Duration,
    /// A create's probe has gone out this call (README, "Idempotency keys"): at most one.
    probed: bool,
}

/// One request's part in the client's read-your-writes state (README, "Read-your-writes
/// tokens").
struct Track {
    /// The jar entries the request's `Fresh-After` carried.
    carried: Vec<u64>,
}

/// Reads a keyed create's 409 to tell `idempotency_in_progress` from any other conflict
/// (README, "Idempotency keys"), and rebuilds the response around what it read. Boxed: a
/// rare path, and inline its read would grow every call's future.
fn in_progress(
    response: HttpResponse<Body>,
) -> std::pin::Pin<Box<dyn Future<Output = (HttpResponse<Body>, bool)> + Send>> {
    Box::pin(async move {
        let (parts, body) = response.into_parts();
        let bytes = body.prefix(MAX_ERROR_BODY_BYTES).await.unwrap_or_default();
        let in_progress = error_body_code(&bytes).as_deref() == Some(REFUSAL_IN_PROGRESS);
        (
            HttpResponse::from_parts(parts, Body::from(bytes)),
            in_progress,
        )
    })
}

/// Whether the caller's headers ask for a cache-only answer.
fn caller_only_if_cached(caller: &[(HeaderName, HeaderValue)]) -> bool {
    caller.iter().any(|(name, value)| {
        *name == CACHE_CONTROL
            && value.to_str().is_ok_and(|value| {
                value
                    .split(',')
                    .any(|directive| directive.trim().eq_ignore_ascii_case("only-if-cached"))
            })
    })
}

/// Whether a create's error is the 400 a server answers a key with on an operation that
/// does not take one (README, "Idempotency keys").
fn refuses_unsupported(error: &Error) -> bool {
    error.http_status() == Some(400)
        && error.body().and_then(error_body_code).as_deref() == Some(REFUSAL_UNSUPPORTED)
}

/// The error a create failed with, as the caller sees it (README, "Idempotency keys"): a
/// refusal that leaves the outcome unknown is `outcome_unknown`; every other error keeps
/// its code and gains the key it sent. A transport failure is not retryable: resent blind,
/// to a server that does not honour keys, a create whose answer was lost happens twice.
fn keyed_error(error: Error, key: &HeaderValue) -> Error {
    let key = key.to_str().unwrap_or_default();
    let code = error.body().and_then(error_body_code);
    match error.http_status() {
        Some(status) if refuses_outcome_unknown(status, code.as_deref()) => {
            Error::outcome_unknown(&error, key)
        }
        _ if error.code() == ErrorCode::Network => error.not_retryable().with_idempotency_key(key),
        _ => error.with_idempotency_key(key),
    }
}

pub(crate) async fn read_body(
    body: Body,
    limit: usize,
    method: &Method,
    path: &str,
) -> Result<Bytes, Error> {
    body.collect(limit, || Error::response_too_large(limit, method, path))
        .await
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use std::sync::Mutex;

    use async_trait::async_trait;
    use serde_json::Value;

    use super::*;
    use crate::auth::StaticTokenProvider;

    /// An [`HttpClient`] with no network behind it: it answers each request from a closure
    /// and keeps what it was sent. This is the second implementation the trait exists for,
    /// so the client is exercised here with no `reqwest` in the picture.
    struct Canned {
        answer: Box<Answer>,
        sent: Mutex<Vec<(Method, String, HeaderMap)>>,
    }

    type Answer = dyn Fn(&Request<Bytes>) -> HttpResponse<Body> + Send + Sync;

    impl Canned {
        fn new(
            answer: impl Fn(&Request<Bytes>) -> HttpResponse<Body> + Send + Sync + 'static,
        ) -> Arc<Canned> {
            Arc::new(Canned {
                answer: Box::new(answer),
                sent: Mutex::new(Vec::new()),
            })
        }

        fn sent(&self) -> Vec<(Method, String, HeaderMap)> {
            self.sent.lock().unwrap().clone()
        }
    }

    #[async_trait]
    impl HttpClient for Arc<Canned> {
        async fn send(&self, request: Request<Bytes>) -> Result<HttpResponse<Body>, Error> {
            self.sent.lock().unwrap().push((
                request.method().clone(),
                request.uri().to_string(),
                request.headers().clone(),
            ));
            Ok((self.answer)(&request))
        }
    }

    fn answer(status: u16, body: &'static str) -> HttpResponse<Body> {
        let mut response = HttpResponse::new(Body::from(body));
        *response.status_mut() = StatusCode::from_u16(status).unwrap();
        response
    }

    fn redirect(location: &str) -> HttpResponse<Body> {
        let mut response = answer(302, "");
        response
            .headers_mut()
            .insert("location", HeaderValue::from_str(location).unwrap());
        response
    }

    fn client_over(http: Arc<Canned>) -> Client {
        Client::builder(Config::default().with_base_url("https://fizzy.test"))
            .token_provider(StaticTokenProvider::new("secret"))
            .http_client(http)
            .max_attempts(1)
            .build()
            .unwrap()
    }

    #[tokio::test]
    async fn a_request_goes_out_on_the_supplied_http_client_with_credentials() {
        let http = Canned::new(|_| answer(200, r#"{"ok":true}"#));
        let client = client_over(http.clone());

        let body: Value = client
            .send(client.request(Method::GET, "/my/identity.json"))
            .await
            .unwrap();

        assert_eq!(body, serde_json::json!({ "ok": true }));
        let sent = http.sent();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0].0, Method::GET);
        assert_eq!(sent[0].1, "https://fizzy.test/my/identity.json");
        assert_eq!(sent[0].2[AUTHORIZATION], "Bearer secret");
    }

    #[test]
    fn a_redirect_leaves_the_caches_validator_behind_and_keeps_anyone_elses() {
        let next = Url::parse("https://fizzy.test/999/boards/2").unwrap();
        let outgoing = || {
            let mut headers = HeaderMap::new();
            headers.insert(IF_NONE_MATCH, HeaderValue::from_static("\"v1\""));
            (Method::GET, headers, Bytes::new())
        };
        // Not the cache's (a caller's, or one a default executor was handed): it goes along.
        let kept = redirected(outgoing(), false, StatusCode::FOUND, &next).unwrap();
        assert_eq!(kept.headers().get(IF_NONE_MATCH).unwrap(), "\"v1\"");
        // The cache's belonged to the URL the request left.
        let dropped = redirected(outgoing(), true, StatusCode::FOUND, &next).unwrap();
        assert!(dropped.headers().get(IF_NONE_MATCH).is_none());
    }

    #[tokio::test]
    async fn a_redirect_on_the_same_origin_is_followed_with_credentials() {
        let http = Canned::new(|request| {
            if request.uri().path() == "/old.json" {
                redirect("/new.json")
            } else {
                answer(200, r#"{"moved":true}"#)
            }
        });
        let client = client_over(http.clone());

        let response = client
            .execute(client.request(Method::GET, "/old.json"))
            .await
            .unwrap();

        assert_eq!(response.url.as_str(), "https://fizzy.test/new.json");
        assert_eq!(response.body, r#"{"moved":true}"#);
        let sent = http.sent();
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[1].2[AUTHORIZATION], "Bearer secret");
    }

    #[tokio::test]
    async fn a_redirect_off_the_origin_is_refused_with_nothing_sent_there() {
        let http = Canned::new(|_| redirect("https://storage.test/blobs/1"));
        let client = client_over(http.clone());

        let error = client.get("/blobs/1").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Usage);
        assert_eq!(http.sent().len(), 1);
    }

    fn broken_body(status: u16) -> HttpResponse<Body> {
        let chunks = futures_util::stream::iter([
            Ok(Bytes::from_static(b"{\"ok\":")),
            Err(Error::new(ErrorCode::Network, "cut off").retryable()),
        ]);
        let mut response = HttpResponse::new(Body::from_stream(chunks, None));
        *response.status_mut() = StatusCode::from_u16(status).unwrap();
        response
    }

    #[tokio::test]
    async fn a_body_that_breaks_off_is_asked_for_again() {
        let calls = Arc::new(Mutex::new(0));
        let seen = calls.clone();
        let http = Canned::new(move |_| {
            let mut calls = seen.lock().unwrap();
            *calls += 1;
            if *calls == 1 {
                broken_body(200)
            } else {
                answer(200, r#"{"ok":true}"#)
            }
        });
        let client = Client::builder(Config::default().with_base_url("https://fizzy.test"))
            .token_provider(StaticTokenProvider::new("secret"))
            .http_client(http.clone())
            .max_attempts(2)
            .max_jitter(Duration::ZERO)
            .base_delay(Duration::from_millis(1))
            .build()
            .unwrap();

        let response = client.get("/x.json").await.unwrap();

        assert_eq!(response.body, r#"{"ok":true}"#);
        assert_eq!(http.sent().len(), 2);
    }

    #[tokio::test]
    async fn a_failure_whose_body_breaks_off_keeps_its_status_and_is_not_resent() {
        let http = Canned::new(|_| broken_body(422));
        let client = Client::builder(Config::default().with_base_url("https://fizzy.test"))
            .token_provider(StaticTokenProvider::new("secret"))
            .http_client(http.clone())
            .max_attempts(2)
            .max_jitter(Duration::ZERO)
            .base_delay(Duration::from_millis(1))
            .build()
            .unwrap();

        let error = client.get("/x.json").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Validation);
        assert_eq!(error.http_status(), Some(422));
        assert_eq!(http.sent().len(), 1);
    }

    /// Keeps what each request was reported as, resendable or not.
    #[derive(Default)]
    struct Retryability(Mutex<Vec<bool>>);

    impl Hooks for Retryability {
        fn on_request_end(&self, _info: &RequestInfo, result: &RequestResult<'_>) {
            self.0.lock().unwrap().push(result.retryable);
        }
    }

    #[tokio::test]
    async fn a_body_that_breaks_off_on_the_last_attempt_is_still_reported_resendable() {
        let http = Canned::new(|_| broken_body(200));
        let seen = Arc::new(Retryability::default());
        let client = Client::builder(Config::default().with_base_url("https://fizzy.test"))
            .token_provider(StaticTokenProvider::new("secret"))
            .http_client(http.clone())
            .hooks(seen.clone())
            .max_attempts(2)
            .max_jitter(Duration::ZERO)
            .base_delay(Duration::from_millis(1))
            .build()
            .unwrap();

        let error = client.get("/x.json").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Network);
        assert_eq!(http.sent().len(), 2);
        assert_eq!(*seen.0.lock().unwrap(), [true, true]);
    }

    #[tokio::test]
    async fn a_redirect_carrying_credentials_is_refused_without_echoing_them() {
        let http = Canned::new(|_| redirect("https://user:s3cret@fizzy.test/new.json"));
        let client = client_over(http.clone());

        let error = client.get("/old.json").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Usage);
        assert!(!error.to_string().contains("s3cret"));
        assert_eq!(http.sent().len(), 1);
    }

    #[tokio::test]
    async fn a_path_that_resolves_off_the_origin_is_refused_before_anything_is_sent() {
        let http = Canned::new(|_| answer(200, "{}"));
        let client = client_over(http.clone());

        for path in [
            "http://evil.test/x",
            "HTTP://evil.test/x",
            "https://evil.test/x",
        ] {
            let error = client.get(path).await.unwrap_err();
            assert_eq!(error.code(), ErrorCode::Usage, "{path}");
            let error = client
                .execute(client.request(Method::GET, path))
                .await
                .unwrap_err();
            assert_eq!(error.code(), ErrorCode::Usage, "{path}");
        }
        assert!(http.sent().is_empty());
    }

    #[tokio::test]
    async fn a_url_carrying_userinfo_is_refused_without_echoing_it() {
        let http = Canned::new(|_| answer(200, "{}"));
        let client = client_over(http.clone());

        let error = client
            .get("https://user:s3cret@fizzy.test/x")
            .await
            .unwrap_err();

        assert_eq!(error.code(), ErrorCode::Usage);
        assert!(!error.to_string().contains("s3cret"));
        assert!(http.sent().is_empty());
    }

    #[tokio::test]
    async fn a_refused_redirect_is_not_retried() {
        let http = Canned::new(|_| redirect("http://evil.test/"));
        let client = Client::builder(Config::default().with_base_url("https://fizzy.test"))
            .token_provider(StaticTokenProvider::new("secret"))
            .http_client(http.clone())
            .max_jitter(Duration::ZERO)
            .base_delay(Duration::from_millis(1))
            .build()
            .unwrap();

        let error = client.get("/anything").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Usage);
        assert_eq!(http.sent().len(), 1);
    }

    #[test]
    fn a_response_and_an_operation_print_without_their_secrets() {
        let mut headers = HeaderMap::new();
        headers.insert(
            "set-cookie",
            HeaderValue::from_static("session_token=s3cret; HttpOnly"),
        );
        let response = Response {
            status: StatusCode::OK,
            headers,
            body: Bytes::from_static(br#"{"email_address":"jane@example.com"}"#),
            url: Url::parse("https://fizzy.test/x").unwrap(),
            from_cache: false,
        };
        let printed = format!("{response:?}");
        assert!(!printed.contains("s3cret"));
        assert!(!printed.contains("jane@example.com"));
        assert!(printed.contains("[REDACTED]"));

        let mut operation = Operation::raw(Method::POST, "/session.json".into());
        operation
            .json(&serde_json::json!({"email_address": "jane@example.com"}))
            .unwrap();
        let printed = format!("{operation:?}");
        assert!(!printed.contains("jane@example.com"));
        assert!(printed.contains("len"));
    }

    #[tokio::test]
    async fn a_redirect_to_plain_http_elsewhere_is_refused() {
        let http = Canned::new(|_| redirect("http://evil.test/"));
        let client = client_over(http.clone());

        let error = client.get("/anything").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Usage);
        assert_eq!(http.sent().len(), 1);
    }

    #[tokio::test]
    async fn a_redirect_loop_is_given_up_on() {
        let http = Canned::new(|_| redirect("/again"));
        let client = client_over(http.clone());

        let error = client.get("/again").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Network);
        assert_eq!(http.sent().len(), MAX_REDIRECTS + 1);
    }

    #[tokio::test]
    async fn a_redirect_off_the_origin_at_the_hop_limit_is_refused() {
        let calls = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let counter = calls.clone();
        let http = Canned::new(move |_| {
            if counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst) < MAX_REDIRECTS {
                redirect("/again")
            } else {
                redirect("https://evil.test/")
            }
        });
        let client = client_over(http.clone());

        let error = client.get("/again").await.unwrap_err();

        assert_eq!(error.code(), ErrorCode::Usage);
        assert_eq!(http.sent().len(), MAX_REDIRECTS + 1);
    }

    fn redirect_with(status: u16, location: &str, request_id: &str) -> HttpResponse<Body> {
        let mut response = answer(status, "");
        let headers = response.headers_mut();
        headers.insert("location", HeaderValue::from_str(location).unwrap());
        headers.insert("x-request-id", HeaderValue::from_str(request_id).unwrap());
        response
    }

    /// A client that would resend a 302, 307 or 503: none of which a write's 3xx gets.
    fn retrying_client_over(http: Arc<Canned>) -> Client {
        Client::builder(Config::default().with_base_url("https://fizzy.test"))
            .token_provider(StaticTokenProvider::new("secret"))
            .http_client(http)
            .max_jitter(Duration::ZERO)
            .base_delay(Duration::from_millis(1))
            .build()
            .unwrap()
    }

    #[tokio::test]
    async fn a_same_origin_redirect_of_a_write_is_the_answer_and_nothing_goes_to_its_location() {
        // 307 and 308 would resend the body; 301, 302 and 303 would turn the write into a
        // GET whose 200 reads as success. Every other path answers 200, so a follower passes
        // the call and sends a second request.
        for (method, status) in [
            (Method::PATCH, 302),
            (Method::POST, 307),
            (Method::PUT, 308),
            (Method::POST, 303),
            (Method::DELETE, 301),
        ] {
            let request_id = format!("req-{status}");
            let id = request_id.clone();
            let http = Canned::new(move |request| {
                if request.uri().path() == "/999/boards/1.json" {
                    redirect_with(status, "/999/boards/2.json", &id)
                } else {
                    answer(200, r#"{"followed":true}"#)
                }
            });
            let client = retrying_client_over(http.clone());
            let mut operation = client.request(method.clone(), "/999/boards/1.json");
            operation
                .json(&serde_json::json!({ "name": "Redirected" }))
                .unwrap();

            let error = client.send::<Value>(operation).await.unwrap_err();

            assert_eq!(error.code(), ErrorCode::ApiError, "{method} {status}");
            assert_eq!(error.http_status(), Some(status), "{method} {status}");
            assert_eq!(
                error.request_id(),
                Some(request_id.as_str()),
                "{method} {status}"
            );
            assert!(!error.is_retryable(), "{method} {status}");
            let sent = http.sent();
            assert_eq!(sent.len(), 1, "{method} {status}: {sent:?}");
            assert_eq!(sent[0].0, method);
        }
    }

    #[tokio::test]
    async fn a_writes_redirect_off_the_origin_or_carrying_credentials_is_still_the_usage_refusal() {
        for location in [
            "https://evil.test/999/boards/2.json",
            "https://user:s3cret@fizzy.test/999/boards/2.json",
        ] {
            let target = location.to_string();
            let http = Canned::new(move |_| redirect_with(307, &target, "req-307"));
            let client = retrying_client_over(http.clone());
            let mut operation = client.request(Method::POST, "/999/boards.json");
            operation.json(&serde_json::json!({ "name": "B" })).unwrap();

            let error = client.send::<Value>(operation).await.unwrap_err();

            assert_eq!(error.code(), ErrorCode::Usage, "{location}");
            assert!(!error.to_string().contains("s3cret"));
            assert_eq!(http.sent().len(), 1, "{location}");
        }
    }

    #[tokio::test]
    async fn a_head_follows_a_same_origin_redirect_as_a_get_does() {
        let http = Canned::new(|request| {
            if request.uri().path() == "/old.json" {
                redirect_with(307, "/new.json", "req-307")
            } else {
                answer(200, "")
            }
        });
        let client = client_over(http.clone());

        let response = client
            .execute(client.request(Method::HEAD, "/old.json"))
            .await
            .unwrap();

        assert_eq!(response.url.as_str(), "https://fizzy.test/new.json");
        let sent = http.sent();
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[1].0, Method::HEAD);
    }

    #[tokio::test]
    async fn a_default_executors_hop_from_the_base_origin_to_loopback_is_refused() {
        // The loopback latitude is for a request the executor was handed on a loopback URL,
        // hopping within that URL's origin; a hop from the base origin down to loopback is
        // off the Fizzy origin like any other.
        let http = Canned::new(|_| redirect_with(302, "http://127.0.0.1:4000/x.json", "req-302"));
        let executor = client_over(http.clone()).default_executor().unwrap();
        let request = ExecutorRequest::new(
            OperationInfo {
                service: "Boards".into(),
                operation: "GetBoard".into(),
                resource_type: "board".into(),
                is_mutation: false,
                resource_id: None,
            },
            Method::GET,
            Url::parse("https://fizzy.test/999/boards/1").unwrap(),
        );

        let crate::ExecutorError::Other(cause) = executor.execute(request).await.unwrap_err()
        else {
            panic!("expected the SDK's own error");
        };

        assert_eq!(
            cause.downcast_ref::<Error>().unwrap().code(),
            ErrorCode::Usage
        );
        assert_eq!(http.sent().len(), 1);
    }

    #[tokio::test]
    async fn a_default_executors_loopback_chain_cannot_leave_its_starting_origin() {
        // Handed a loopback URL, the executor may hop within that origin, and only there:
        // its first hop stays on loopback, and its second, to the base origin, is refused
        // although the base origin is where the client's own requests go.
        let http = Canned::new(|request| match request.uri().path() {
            "/999/boards/1" => redirect_with(302, "/999/boards/2", "req-1"),
            "/999/boards/2" => redirect_with(302, "https://fizzy.test/999/boards/3", "req-2"),
            _ => answer(200, "{}"),
        });
        let executor = client_over(http.clone()).default_executor().unwrap();
        let request = ExecutorRequest::new(
            OperationInfo {
                service: "Boards".into(),
                operation: "GetBoard".into(),
                resource_type: "board".into(),
                is_mutation: false,
                resource_id: None,
            },
            Method::GET,
            Url::parse("http://127.0.0.1:4000/999/boards/1").unwrap(),
        );

        let crate::ExecutorError::Other(cause) = executor.execute(request).await.unwrap_err()
        else {
            panic!("expected the SDK's own error");
        };

        assert_eq!(
            cause.downcast_ref::<Error>().unwrap().code(),
            ErrorCode::Usage
        );
        let sent: Vec<String> = http.sent().into_iter().map(|(_, uri, _)| uri).collect();
        assert_eq!(
            sent,
            [
                "http://127.0.0.1:4000/999/boards/1",
                "http://127.0.0.1:4000/999/boards/2"
            ]
        );
    }

    #[test]
    fn base_url_must_be_https_or_local() {
        assert!(parse_base_url("https://fizzy.do", &[]).is_ok());
        assert!(parse_base_url("http://127.0.0.1:3000", &[]).is_ok());
        assert_eq!(
            parse_base_url("http://evil.example.com", &[])
                .unwrap_err()
                .code(),
            ErrorCode::Usage
        );
        let listed = ["fizzy.10.0.1.1.nip.io".to_string()];
        assert!(parse_base_url("http://fizzy.10.0.1.1.nip.io:3006", &listed).is_ok());
        assert!(parse_base_url("http://evil.example.com", &listed).is_err());
        assert_eq!(
            parse_base_url("https://user:secret@fizzy.do", &[])
                .unwrap_err()
                .code(),
            ErrorCode::Usage
        );
    }

    #[test]
    fn an_account_id_has_to_fit_in_a_path() {
        let http = Canned::new(|_| answer(200, "[]"));
        let client = client_over(http);
        assert!(client.for_account("999").is_ok());
        assert!(client.for_account("").is_err());
        assert!(client.for_account(".").is_err());
        assert!(client.for_account("..").is_err());
        // Anything else is escaped into its segment rather than refused.
        assert!(client.for_account("a/b").is_ok());
    }
}
