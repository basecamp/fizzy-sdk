//! Everything that touches the SDK: building the client, dispatching a case through the
//! raw verbs, and reading errors back. The rest of the runner sees `Outcome` and the
//! accessor functions here, so an SDK API change lands in one file.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fizzy_sdk::http::Method;
use fizzy_sdk::models::{
    CreateBoardRequestContent, CreateDirectUploadRequestContent, UpdateBoardRequestContent,
    UpdateUserRequestContent,
};
use fizzy_sdk::routes::{Pagination, Route};
use fizzy_sdk::uploads::{UploadOptions, UploadSource};
use fizzy_sdk::{
    AccountClient, CachePolicy, Client, ClientBuilder, Config, Error, FreshnessMode, Page,
    RequestOptions, Response, RetryOptions, StaticTokenProvider, routes,
};
use serde_json::Value;

use crate::fixtures::{CachePolicyCase, FreshnessCase, TestCase};
use crate::transport::{Intercept, Probe, Routing};

pub type SdkError = Error;

const TOKEN: &str = "test-token";

/// What the SDK answered, in a shape the assertions can read.
pub enum Outcome {
    /// One response, from a raw verb.
    Response {
        status: u16,
        headers: axum::http::HeaderMap,
        body: Value,
    },
    /// Every item across every page, from `get_all`, as one JSON array.
    Items(Value),
    /// The last page a page sibling read: what it reports (`itemCount`, `hasNext`,
    /// `next`, `totalCount`) and its items.
    Page {
        meta: BTreeMap<String, Value>,
        items: Value,
    },
    /// The result a generated service method decoded, re-serialized to JSON: what a
    /// `responseBody` assertion reads, so a decoder that drops or rewrites a value fails.
    Decoded(Value),
    /// A generated service method whose result is optional returned none (`Option::None`):
    /// distinct from a decoded `null`, so only an SDK that really returned no value passes a
    /// `responseBody` asking for none.
    Absent,
    /// A client built without a request, for the construction-failure cases.
    Client,
}

impl Outcome {
    pub fn body(&self) -> Option<&Value> {
        match self {
            Outcome::Response { body, .. }
            | Outcome::Items(body)
            | Outcome::Page { items: body, .. }
            | Outcome::Decoded(body) => Some(body),
            Outcome::Absent | Outcome::Client => None,
        }
    }
}

pub fn code_of(error: &Error) -> String {
    error.code().as_str().to_string()
}

pub fn status_of(error: &Error) -> Option<u16> {
    error.http_status()
}

pub fn request_id_of(error: &Error) -> Option<String> {
    error.request_id().map(str::to_string)
}

/// The route the case names. An operation the SDK does not know is a failure: a fixture
/// can only test what the model describes.
fn route(case: &TestCase) -> Result<&'static Route, String> {
    let find = |id: &str| routes::ROUTES.iter().find(|route| route.id == id).copied();
    find(&case.operation)
        .or_else(|| page_read_route(case))
        .or_else(|| {
            (case.operation == UPLOAD)
                .then(|| find("CreateDirectUpload"))
                .flatten()
        })
        .ok_or_else(|| format!("unknown operation {:?}", case.operation))
}

/// The one-call upload, a composite over `CreateDirectUpload` (its first request, and the
/// route a case is validated against) and the storage PUT that follows it.
const UPLOAD: &str = "UploadsUpload";

/// The page siblings [`page_read`] dispatches. Every `Link`-paginated route has one in the
/// SDK, but a case naming any other is an unknown operation here, so it fails validation
/// by name rather than passing it and then failing at dispatch.
const DISPATCHED_PAGE_READS: [&str; 3] =
    ["ListBoardsPage", "ListColumnCardsPage", "SearchCardsPage"];

/// The walking route of a page-read case: `ListBoardsPage` names the page sibling of
/// `ListBoards`, which only a `Link`-paginated route has.
fn page_read_route(case: &TestCase) -> Option<&'static Route> {
    if !DISPATCHED_PAGE_READS.contains(&case.operation.as_str()) {
        return None;
    }
    let walking = case.operation.strip_suffix("Page")?;
    routes::ROUTES
        .iter()
        .find(|route| route.id == walking && matches!(route.pagination, Pagination::Link { .. }))
        .copied()
}

/// The operations a `responseBody` case is dispatched through, by their generated service
/// method in [`typed_read`]. A `responseBody` case naming any other is refused at
/// validation, by name: the raw verbs answer the wire body, which would pass a case the
/// SDK's decoder fails.
const TYPED_READS: [&str; 9] = [
    "CreateDirectUpload",
    "GetAccountExport",
    "GetCard",
    "GetJoinCode",
    "GetNotificationSettings",
    "GetUser",
    "PublishBoard",
    "UpdateBoard",
    "UpdateUser",
];

/// A case must agree with the generated route it names: same method, same path template
/// (Fizzy serves each route with or without `.json`, so that suffix is the one allowance).
/// The request still goes out as the fixture spells it, through the raw verbs; this is
/// what stops a fixture from testing a request the model does not describe.
pub fn validate(case: &TestCase) -> Result<(), String> {
    for (index, prior) in case.prior_calls.iter().enumerate() {
        validate(&prior.as_case(case))
            .map_err(|error| format!("priorCalls[{index}] ({}): {error}", prior.operation))?;
    }
    let route = route(case)?;
    if case.has_assertion("responseBody")
        && !TYPED_READS.contains(&case.operation.as_str())
        && case.operation != UPLOAD
    {
        return Err(format!(
            "responseBody reads the SDK's decoded result, and {} has no typed dispatch in this runner",
            case.operation
        ));
    }
    if case.request_options.is_some()
        && !OPTIONS_DISPATCH.contains(&case.operation.as_str())
        && !sent_keyed(case)
    {
        return Err(format!(
            "requestOptions are dispatched through generated methods, and {} has none in this runner",
            case.operation
        ));
    }
    if case.config_overrides.max_pages.is_some() || case.config_overrides.max_items.is_some() {
        return Err("configOverrides.maxPages/maxItems are not supported by this runner".into());
    }
    match case.config_overrides.auth.as_deref() {
        None | Some("bearer" | "cookie") => {}
        Some(other) => {
            return Err(format!(
                "configOverrides.auth {other:?} is not an auth strategy (bearer or cookie)"
            ));
        }
    }
    let method = method(case)?;
    if method != route.method {
        return Err(format!(
            "fixture sends {method} but the generated route {} is {}",
            route.id, route.method
        ));
    }
    if !case.path.is_empty() && without_json(&case.path) != without_json(route.path) {
        return Err(format!(
            "fixture path {} does not match the generated route {} path {}",
            case.path, route.id, route.path
        ));
    }
    Ok(())
}

fn without_json(path: &str) -> &str {
    path.strip_suffix(".json").unwrap_or(path)
}

fn method(case: &TestCase) -> Result<Method, String> {
    match case.method.as_str() {
        "" | "GET" => Ok(Method::GET),
        "POST" => Ok(Method::POST),
        "PUT" => Ok(Method::PUT),
        "PATCH" => Ok(Method::PATCH),
        "DELETE" => Ok(Method::DELETE),
        other => Err(format!("unsupported method {other:?}")),
    }
}

/// The client and the count of requests its transport refused to send off the mock server.
/// `configOverrides.auth` picks the strategy over the one test token: the SDK's
/// `CookieAuth` (`Cookie: session_token=test-token`) for `cookie`, bearer otherwise.
/// A development-host case's transport also routes its configured origin and its other listed
/// hosts to `routed_to`, the mock's API origin.
fn build_client(
    case: &TestCase,
    base_url: &str,
    reachable: &[&str],
    routed_to: Option<&str>,
) -> Result<(Client, Arc<Mutex<usize>>), Error> {
    let hosts = &case.config_overrides.development_http_hosts;
    let (transport, foreign) = match routed_to {
        Some(mock) => {
            let parse = |url: &str| {
                url::Url::parse(url).map_err(|error| Error::usage(format!("{url}: {error}")))
            };
            Intercept::routed(
                reachable,
                Routing::new(parse(base_url)?, hosts, parse(mock)?),
            )?
        }
        None => Intercept::new(reachable)?,
    };
    let builder = ClientBuilder::new(Config::default().with_base_url(base_url))
        .development_http_hosts(hosts.iter().cloned());
    let mut builder = match case.config_overrides.auth.as_deref() {
        Some("cookie") => builder.session_token(TOKEN),
        _ => builder.token_provider(StaticTokenProvider::new(TOKEN)),
    }
    .storage_http_client(transport.clone())
    .http_client(transport);
    if let Some(max_retries) = case.config_overrides.max_retries {
        builder = builder.max_attempts(max_retries);
    }
    // configOverrides.cacheEnabled: the SDK's ETag store, one per client, so the case and
    // its prior calls share it and no other case sees it.
    if case.config_overrides.cache_enabled {
        builder = builder.cache(fizzy_sdk::cache::InMemoryCache::new());
    }
    // configOverrides.storageStallTimeoutMs: the SDK's seam is
    // `ClientBuilder::storage_stall_timeout_for_conformance`, compiled only under its private
    // `__conformance` feature, which this runner's Cargo.toml turns on. The stall bound is a
    // constant (two minutes) in every other build; this shortens it so a case can hold a
    // storage PUT open past it. The SDK's watchdog sits in the upload itself, so it bounds
    // the PUT on this runner's named storage client (`Intercept`) as it does on the
    // shipped one.
    if let Some(stall) = case.config_overrides.storage_stall_timeout_ms {
        builder = builder.storage_stall_timeout_for_conformance(Duration::from_millis(stall));
    }
    // Fast retries unless the case measures the delay itself.
    if !case.has_assertion("delayBetweenRequests") {
        builder = builder
            .base_delay(Duration::from_millis(1))
            .max_jitter(Duration::from_millis(1));
    }
    builder.build().map(|client| (client, foreign))
}

/// Builds the client the case configures and reports whether that succeeded, for the
/// cases that never reach a server.
pub fn construct_client(case: &TestCase) -> Result<Outcome, Error> {
    build_client(case, case.link_origin(), &[], None).map(|_| Outcome::Client)
}

/// Runs the case against the mock server through the raw verbs, the way the Go,
/// TypeScript and Ruby runners do: the account-scoped client for a path under an
/// account, the bare client otherwise.
/// The outcome, and how many requests the transport refused to send off the mock server's
/// two origins — counted whether the operation then succeeded or failed, since a refused
/// request is usually why it failed. The foreign origin is reachable, so a request the SDK
/// sends there lands on a real listener and is counted by what that listener saw.
pub async fn execute(
    case: &TestCase,
    base_url: &str,
    foreign_url: &str,
) -> (Result<Outcome, Error>, usize) {
    // A development-host case runs on its configured base URL, routed to the mock; every
    // other case on the mock's own loopback URL.
    let built = if case.routes_development_hosts() {
        build_client(
            case,
            case.link_origin(),
            &[base_url, foreign_url],
            Some(base_url),
        )
    } else {
        build_client(case, base_url, &[base_url, foreign_url], None)
    };
    let (client, foreign) = match built {
        Ok(built) => built,
        Err(error) => return (Err(error), 0),
    };
    // priorCalls run first on the same client, so what they leave on it (the tokens a
    // write earned, what the origin said about keys) reaches the case's own call.
    for (index, prior) in case.prior_calls.iter().enumerate() {
        if let Err(error) = dispatch(&client, &prior.as_case(case)).await {
            let refused = foreign.lock().map(|count| *count).unwrap_or_default();
            return (
                Err(Error::usage(format!(
                    "fixture error: priorCalls[{index}] ({}) failed: {error}",
                    prior.operation
                ))),
                refused,
            );
        }
    }
    let outcome = dispatch(&client, case).await;
    let refused = foreign.lock().map(|count| *count).unwrap_or_default();
    (outcome, refused)
}

async fn dispatch(client: &Client, case: &TestCase) -> Result<Outcome, Error> {
    if case.operation == UPLOAD {
        return upload(client, case).await;
    }
    if page_read_route(case).is_some() {
        return page_read(client, case).await;
    }
    if sent_keyed(case) {
        let route = route(case).map_err(Error::usage)?;
        return keyed(client, case, route).await;
    }
    if let Some(options) = request_options(case) {
        return with_options(client, case, options).await;
    }
    if case.has_assertion("responseBody") {
        return typed_read(client, case).await;
    }
    // An operation with a generated dispatch goes through its generated method even
    // without options, so a path case proves the SDK builds and escapes its own path
    // (and refuses one it cannot build) rather than the runner's expansion of it.
    // Two kinds of case stay on the raw verbs, which the generated methods cannot
    // answer: a status assertion (a typed read answers only its decoded result) and
    // a paginated read that must not follow its Link (the generated walk follows it).
    let walk_without_following = route(case)
        .is_ok_and(|route| !matches!(route.pagination, Pagination::None) && !case.follows_links());
    if OPTIONS_DISPATCH.contains(&case.operation.as_str())
        && !case.has_assertion("statusCode")
        && !walk_without_following
    {
        return with_options(client, case, RequestOptions::new()).await;
    }
    let route = route(case).map_err(Error::usage)?;
    let method = method(case).map_err(Error::usage)?;
    let full_path = case.request_path().map_err(Error::usage)?;

    // The behavior model's contract exceptions, as the Go runner applies them: a
    // non-POST with no retry policy opts out, an idempotent POST opts in.
    let mut options = RetryOptions::new();
    if route.retry.is_none() && method != Method::POST {
        options = options.no_retry();
    }
    if route.idempotent && method == Method::POST {
        options = options.idempotent();
    }

    // Paginated by the route table's say-so, not by the operation's name: SearchCards
    // walks Link headers too.
    let paginate = !matches!(route.pagination, Pagination::None) && case.follows_links();
    let body = case.request_body.as_ref();
    let Some(account) = case.account_id() else {
        if paginate {
            return client
                .get_all(&full_path)
                .await
                .map(|items| Outcome::Items(Value::Array(items)));
        }
        let response = match (method, body) {
            (Method::GET, _) => client.get_with(&full_path, &options).await?,
            (Method::DELETE, _) => client.delete_with(&full_path, &options).await?,
            (Method::POST, Some(body)) => client.post_with(&full_path, body, &options).await?,
            (Method::PUT, Some(body)) => client.put_with(&full_path, body, &options).await?,
            (Method::PATCH, Some(body)) => client.patch_with(&full_path, body, &options).await?,
            (method, None) => bodiless(client, method, &full_path, &options).await?,
            (method, _) => return Err(Error::usage(format!("unsupported method {method}"))),
        };
        return Ok(outcome(&response));
    };

    let path = full_path
        .strip_prefix(&format!("/{}", crate::fixtures::encode_segment(&account)))
        .map_or(full_path.clone(), str::to_string);
    let scoped = client.for_account(account)?;
    if paginate {
        return scoped
            .get_all(&path)
            .await
            .map(|items| Outcome::Items(Value::Array(items)));
    }
    let response = match (method, body) {
        (Method::GET, _) => scoped.get_with(&path, &options).await?,
        (Method::DELETE, _) => scoped.delete_with(&path, &options).await?,
        (Method::POST, Some(body)) => scoped.post_with(&path, body, &options).await?,
        (Method::PUT, Some(body)) => scoped.put_with(&path, body, &options).await?,
        (Method::PATCH, Some(body)) => scoped.patch_with(&path, body, &options).await?,
        (method, None) => bodiless(scoped.client(), method, &full_path, &options).await?,
        (method, _) => return Err(Error::usage(format!("unsupported method {method}"))),
    };
    Ok(outcome(&response))
}

/// Whether the case is a create that [`keyed`] sends: a POST route that is not idempotent,
/// unless a generated method of its own dispatches it (the options dispatch, a typed read
/// or the upload composite, each of which keys it already).
fn sent_keyed(case: &TestCase) -> bool {
    let operation = case.operation.as_str();
    route(case).is_ok_and(|route| route.method == Method::POST && !route.idempotent)
        && method(case).is_ok_and(|method| method == Method::POST)
        && operation != UPLOAD
        && page_read_route(case).is_none()
        && (!OPTIONS_DISPATCH.contains(&operation) || case.has_assertion("statusCode"))
        && (!case.has_assertion("responseBody") || !TYPED_READS.contains(&operation))
}

/// A create (README, "Idempotency keys"), sent as its generated method sends it: the
/// generated operation, with the path parameters in the route's order and the case's body,
/// so it carries the SDK's minted key and its retry block. The raw verbs send no key.
async fn keyed(client: &Client, case: &TestCase, route: &'static Route) -> Result<Outcome, Error> {
    let names = route
        .path
        .split('/')
        .filter_map(|segment| segment.strip_prefix('{'))
        .filter_map(|segment| segment.split('}').next())
        .filter(|name| *name != "accountId")
        .map(str::to_string)
        .collect::<Vec<_>>();
    let values = names
        .iter()
        .map(|name| {
            case.path_params
                .get(name)
                .map(crate::fixtures::param_string)
                .ok_or_else(|| {
                    Error::usage(format!("{} needs the path parameter {name}", route.id))
                })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let params = values
        .iter()
        .map(|value| value as &dyn std::fmt::Display)
        .collect::<Vec<_>>();
    let scoped = match &case.request_options {
        Some(_) => client.with_request_options(request_options(case).unwrap_or_default()),
        None => client.clone(),
    };
    let account = match case.account_id() {
        Some(account) => Some(scoped.for_account(account)?),
        None => None,
    };
    let mut operation = match &account {
        Some(account) => account.scope().operation(route, &params)?,
        None => scoped.operation(route, &params)?,
    };
    if let Some(body) = &case.request_body {
        operation.json(body)?;
    }
    let response = scoped.execute(operation).await?;
    Ok(outcome(&response))
}

/// The case's `requestOptions` as the SDK's: its headers, the probe as an opaque value
/// under the runner's own key, and the cache policy under the SDK's. `None` when the case
/// carries none.
fn request_options(case: &TestCase) -> Option<RequestOptions> {
    let given = case.request_options.as_ref()?;
    let mut options = RequestOptions::new();
    for (name, value) in &given.headers {
        options = options.header(name, value);
    }
    if let Some(probe) = &given.probe {
        options = options.value(Probe(probe.clone()));
    }
    if let Some(freshness) = given.freshness {
        options = options.freshness(match freshness {
            FreshnessCase::Automatic => FreshnessMode::Automatic,
            FreshnessCase::Require => FreshnessMode::Require,
            FreshnessCase::Omit => FreshnessMode::Omit,
        });
    }
    if let Some(policy) = given.cache_policy {
        options = options.value(match policy {
            CachePolicyCase::Default => CachePolicy::Default,
            CachePolicyCase::CacheOnly => CachePolicy::CacheOnly,
            CachePolicyCase::NetworkOnly => CachePolicy::NetworkOnly,
        });
    }
    Some(options)
}

/// The operations a request-options case is dispatched through, each by its generated
/// service method on a scope carrying the options: the proof is that generated operations,
/// not the raw verbs, take them. Validation refuses a request-options case naming any other.
/// Any other case naming one of these goes through the same dispatch with empty options.
const OPTIONS_DISPATCH: [&str; 6] = [
    "GetMyIdentity",
    "ListBoards",
    "ListBoardsPage",
    "GetBoard",
    "CreateBoard",
    "DeleteBoard",
];

async fn with_options(
    client: &Client,
    case: &TestCase,
    options: RequestOptions,
) -> Result<Outcome, Error> {
    let scoped = client.with_request_options(options);
    if case.operation == "GetMyIdentity" {
        return decoded(scoped.identity().get_my_identity().await?);
    }
    let account_id = case
        .account_id()
        .ok_or_else(|| Error::usage("a request-options case needs an accountId"))?;
    let account = scoped.for_account(account_id.clone())?;
    let param = |name: &str| {
        case.path_params
            .get(name)
            .map(crate::fixtures::param_string)
            .ok_or_else(|| Error::usage(format!("a request-options case needs {name}")))
    };
    match case.operation.as_str() {
        // The walk's later pages are read by the client WITHOUT the options: they must come
        // from the first page, or the probe on every page after it is missing.
        "ListBoards" => {
            let unscoped = client.for_account(account_id)?;
            let mut page = account.boards().list().await?;
            let mut items = page.value().clone();
            let mut pages = 1;
            while let Some(next) = unscoped.client().next_page(&page).await? {
                items.extend(next.value().iter().cloned());
                page = next;
                pages += 1;
                if pages > 100 {
                    return Err(Error::usage("walk did not end within 100 pages"));
                }
            }
            decoded(items).map(|outcome| match outcome {
                Outcome::Decoded(items) => Outcome::Items(items),
                other => other,
            })
        }
        "GetBoard" => decoded(account.boards().get(&param("boardId")?).await?),
        "CreateBoard" => {
            let body: CreateBoardRequestContent =
                serde_json::from_value(case.request_body.clone().unwrap_or(Value::Null))
                    .map_err(|error| Error::usage(format!("requestBody: {error}")))?;
            decoded(account.boards().create(&body).await?)
        }
        "DeleteBoard" => {
            account.boards().delete(&param("boardId")?).await?;
            Ok(Outcome::Decoded(Value::Null))
        }
        other => Err(Error::usage(format!(
            "no request-options dispatch for {other}"
        ))),
    }
}

/// `UploadsUpload`: the composite, given the bytes, filename and content type the case's
/// `requestBody` names (`data`, `filename`, `contentType`). Answers the uploaded file.
async fn upload(client: &Client, case: &TestCase) -> Result<Outcome, Error> {
    let account_id = case
        .account_id()
        .ok_or_else(|| Error::usage("UploadsUpload needs an accountId path param"))?;
    let body = case.request_body.as_ref();
    let field = |name: &str| body.and_then(|body| body.get(name)).and_then(Value::as_str);
    let data = field("data")
        .ok_or_else(|| Error::usage("UploadsUpload needs requestBody.data"))?
        .to_string();
    let mut options = UploadOptions::new();
    if let Some(filename) = field("filename") {
        options = options.filename(filename);
    }
    if let Some(content_type) = field("contentType") {
        options = options.content_type(content_type);
    }
    let uploaded = client
        .for_account(account_id)?
        .uploads()
        .upload(UploadSource::bytes(data.into_bytes()), options)
        .await?;
    decoded(uploaded)
}

fn decoded(value: impl serde::Serialize) -> Result<Outcome, Error> {
    serde_json::to_value(value)
        .map(Outcome::Decoded)
        .map_err(|error| Error::usage(format!("could not re-serialize the result: {error}")))
}

/// The case's continuation with `{origin}` written as the client's configured origin, the
/// mock server's: the inverse of what `responseMeta` does to `next`.
fn continuation_with_origin(account: &AccountClient, case: &TestCase) -> Option<String> {
    let origin = account.client().base_url().origin().ascii_serialization();
    case.continuation
        .as_deref()
        .map(|continuation| continuation.replace("{origin}", &origin))
}

/// Reads one page through the operation's generated page sibling, with the case's
/// continuation, then follows `followNext` times with the previous page's `next` passed
/// through its string form, stopping early on the last page. The last page is the outcome.
async fn page_read(client: &Client, case: &TestCase) -> Result<Outcome, Error> {
    // Every call in a followNext chain carries the case's options, through the page
    // sibling's own scope.
    let scoped = request_options(case).map(|options| client.with_request_options(options));
    let client = scoped.as_ref().unwrap_or(client);
    let account = client.for_account(
        case.account_id()
            .ok_or_else(|| Error::usage("a page-read case needs an accountId"))?,
    )?;
    let account: &AccountClient = &account;
    let param = |name: &str| {
        case.path_params
            .get(name)
            .map(crate::fixtures::param_string)
            .ok_or_else(|| Error::usage(format!("a page-read case needs {name}")))
    };
    match case.operation.as_str() {
        "ListBoardsPage" => {
            follow(account, case, |continuation| async move {
                account.boards().list_page(continuation.as_deref()).await
            })
            .await
        }
        "ListColumnCardsPage" => {
            let (board, column) = (param("boardId")?, param("columnId")?);
            let (board, column) = (&board, &column);
            follow(account, case, |continuation| async move {
                account
                    .cards()
                    .list_column_cards_page(board, column, continuation.as_deref())
                    .await
            })
            .await
        }
        // `q` only when the case gives one: the no-`q` cases are the point.
        "SearchCardsPage" => {
            let q = case
                .query_params
                .get("q")
                .map(crate::fixtures::param_string);
            let q = q.as_deref();
            follow(account, case, |continuation| async move {
                account
                    .search()
                    .search_page(q, continuation.as_deref())
                    .await
            })
            .await
        }
        other => Err(Error::usage(format!(
            "no page sibling dispatch for {other}"
        ))),
    }
}

async fn follow<T, F, Fut>(
    account: &AccountClient,
    case: &TestCase,
    read: F,
) -> Result<Outcome, Error>
where
    T: serde::Serialize,
    F: Fn(Option<String>) -> Fut,
    Fut: std::future::Future<Output = Result<Page<Vec<T>>, Error>>,
{
    let mut page = read(continuation_with_origin(account, case)).await?;
    for _ in 0..case.follow_next.unwrap_or(0) {
        let Some(next) = page.next().map(str::to_string) else {
            break;
        };
        page = read(Some(next)).await?;
    }
    let meta = BTreeMap::from([
        ("itemCount".to_string(), Value::from(page.len())),
        ("hasNext".to_string(), Value::from(page.has_next())),
        (
            "next".to_string(),
            page.next().map_or(Value::Null, Value::from),
        ),
        (
            "totalCount".to_string(),
            page.total_count().map_or(Value::Null, Value::from),
        ),
    ]);
    Ok(Outcome::Page {
        meta,
        items: serde_json::to_value(page.value()).unwrap_or(Value::Null),
    })
}

/// Reads through the operation's generated service method, so the outcome is the SDK's
/// decoded result: an open enum's raw string, an instant as the SDK re-encodes it. A body
/// that does not decode fails the case the way it fails a caller.
async fn typed_read(client: &Client, case: &TestCase) -> Result<Outcome, Error> {
    let account = client.for_account(
        case.account_id()
            .ok_or_else(|| Error::usage("a typed read needs an accountId"))?,
    )?;
    let param = |name: &str| {
        case.path_params
            .get(name)
            .map(crate::fixtures::param_string)
            .ok_or_else(|| Error::usage(format!("a typed read needs {name}")))
    };
    let decoded = match case.operation.as_str() {
        "GetCard" => {
            let number = param("cardNumber")?;
            let number = number
                .parse::<i64>()
                .map_err(|_| Error::usage(format!("cardNumber {number:?} is not an i64")))?;
            serde_json::to_value(account.cards().get(number).await?)
        }
        "GetUser" => serde_json::to_value(account.users().get(&param("userId")?).await?),
        "GetAccountExport" => {
            serde_json::to_value(account.account().get_export(&param("exportId")?).await?)
        }
        "GetNotificationSettings" => {
            serde_json::to_value(account.notifications().get_settings().await?)
        }
        "GetJoinCode" => serde_json::to_value(account.account().get_join_code().await?),
        "CreateDirectUpload" => {
            let body: CreateDirectUploadRequestContent =
                serde_json::from_value(case.request_body.clone().unwrap_or(Value::Null))
                    .map_err(|error| Error::usage(format!("requestBody: {error}")))?;
            serde_json::to_value(account.uploads().create_direct_upload(&body).await?)
        }
        "PublishBoard" => serde_json::to_value(account.boards().publish(&param("boardId")?).await?),
        // The optional result: a 204 is `None`, which only `Outcome::Absent` stands for.
        "UpdateBoard" => {
            let body: UpdateBoardRequestContent = typed_body(case)?;
            match account.boards().update(&param("boardId")?, &body).await? {
                Some(board) => serde_json::to_value(board),
                None => return Ok(Outcome::Absent),
            }
        }
        "UpdateUser" => {
            let body: UpdateUserRequestContent = typed_body(case)?;
            serde_json::to_value(account.users().update(&param("userId")?, &body).await?)
        }
        other => return Err(Error::usage(format!("no typed dispatch for {other}"))),
    };
    decoded.map(Outcome::Decoded).map_err(|error| {
        Error::usage(format!(
            "could not re-serialize the decoded result: {error}"
        ))
    })
}

/// The case's `requestBody` as the operation's typed request. It must survive the round
/// trip whole: a key the typed request drops or rewrites (`false` read as unset, an unknown
/// member) is refused here rather than sent as a different request than the fixture wrote.
fn typed_body<T: serde::de::DeserializeOwned + serde::Serialize>(
    case: &TestCase,
) -> Result<T, Error> {
    let given = case
        .request_body
        .clone()
        .ok_or_else(|| Error::usage("a typed write needs a requestBody"))?;
    let body: T = serde_json::from_value(given.clone())
        .map_err(|error| Error::usage(format!("requestBody: {error}")))?;
    let sent = serde_json::to_value(&body)
        .map_err(|error| Error::usage(format!("requestBody: {error}")))?;
    if sent == given {
        Ok(body)
    } else {
        Err(Error::usage(format!(
            "requestBody {given} does not map onto the typed request, which sends {sent}"
        )))
    }
}

/// A write with no body — `CloseCard`, `MarkCardRead` — sent as the raw verbs cannot:
/// they always encode a body. `Client::request` is the same raw entry point without one,
/// so the path carries its account prefix already.
async fn bodiless(
    client: &Client,
    method: Method,
    full_path: &str,
    options: &RetryOptions,
) -> Result<Response, Error> {
    let mut operation = client.request(method, full_path);
    if options.idempotent {
        operation.idempotent(true);
    }
    if options.no_retry {
        operation.no_retry();
    }
    client.execute(operation).await
}

fn outcome(response: &Response) -> Outcome {
    let body = if response.body.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&response.body).unwrap_or(Value::Null)
    };
    Outcome::Response {
        status: response.status.as_u16(),
        headers: response.headers.clone(),
        body,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn case(operation: &str) -> TestCase {
        serde_json::from_value(serde_json::json!({
            "name": "t",
            "operation": operation,
            "path": "",
            "assertions": [],
        }))
        .unwrap()
    }

    #[test]
    fn a_response_body_case_needs_a_typed_read() {
        let mut typed = case("GetCard");
        typed.assertions = vec![
            serde_json::from_value(serde_json::json!({"type": "responseBody", "path": "status"}))
                .unwrap(),
        ];
        assert!(validate(&typed).is_ok());
        typed.operation = "ListBoards".to_string();
        let refused = validate(&typed).unwrap_err();
        assert!(
            refused.contains("ListBoards has no typed dispatch"),
            "{refused}"
        );
        for operation in TYPED_READS {
            let mut typed = case(operation);
            typed.method = route(&typed).unwrap().method.as_str().to_string();
            assert!(validate(&typed).is_ok(), "{operation}");
        }
    }

    #[test]
    fn recognises_only_the_page_reads_it_dispatches() {
        assert!(validate(&case("ListBoardsPage")).is_ok());
        assert!(validate(&case("ListColumnCardsPage")).is_ok());
        assert!(validate(&case("SearchCardsPage")).is_ok());
        // ListCards is Link-paginated, so its sibling exists in the SDK, but nothing here
        // dispatches it: refused at validation, by name.
        let refused = validate(&case("ListCardsPage")).unwrap_err();
        assert!(refused.contains("unknown operation"), "{refused}");
        for operation in DISPATCHED_PAGE_READS {
            assert!(page_read_route(&case(operation)).is_some(), "{operation}");
        }
    }
}
