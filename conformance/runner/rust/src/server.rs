use std::io;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::Router;
use axum::body::{Body, Bytes};
use axum::extract::{Request, State};
use axum::http::header::CONTENT_TYPE;
use axum::http::{HeaderMap, Response, StatusCode};
use axum::response::IntoResponse;
use serde_json::Value;
use tokio::net::TcpListener;
use tokio::task::JoinHandle;
use url::Url;

use crate::assertions::next_link;
use crate::fixtures::MockResponse;

/// One request the mock server saw.
#[derive(Debug, Clone)]
pub struct RequestRecord {
    /// When the request arrived.
    pub time: Instant,
    /// When its answer was sent, after any delay the mock added; the next request's
    /// backoff is measured from here.
    pub served_at: Instant,
    pub method: String,
    pub path: String,
    pub query: Vec<(String, String)>,
    pub body: Bytes,
    pub headers: HeaderMap,
}

/// What the server saw once the case ran.
pub struct Recorded {
    /// The API origin's requests.
    pub requests: Vec<RequestRecord>,
    /// The foreign origin's requests, kept apart for `foreignRequestCount`.
    pub foreign: Vec<RequestRecord>,
    /// Follow-on requests that asked for a page other than the one the previous `Link`
    /// named. Always a failure, whatever the SDK made of the 500 they were answered with.
    pub wrong_pages: usize,
}

/// A loopback server that answers each request with the case's next mock response, in
/// order, and records what it was asked. A request that follows a `Link` must ask for
/// exactly the page the link named; past the last response it answers as the Go runner
/// does: an empty page when the case was paginating, a 500 otherwise.
///
/// A `Link` on any origin other than the configured one is served exactly as the fixture
/// wrote it; the runner's transport refuses to send there, so the SDK is judged on the URL
/// the fixture meant and nothing leaves the machine.
///
/// A second listener on its own port is the foreign origin a fixture names with
/// `{{foreignOrigin}}`: a real place the SDK can reach if it wrongly follows a redirect
/// there. It answers from the same queue and records its requests apart.
pub struct MockServer {
    base_url: String,
    foreign_url: String,
    records: Arc<Mutex<Vec<RequestRecord>>>,
    foreign_records: Arc<Mutex<Vec<RequestRecord>>>,
    wrong_pages: Arc<Mutex<usize>>,
    servers: [JoinHandle<()>; 2],
}

/// The responses both origins answer from, in order, whichever origin is asked.
struct Queue {
    responses: Vec<MockResponse>,
    paginated: bool,
    served: Mutex<usize>,
    wrong_pages: Arc<Mutex<usize>>,
}

/// One origin: its own address and its own record of requests, over the shared queue.
struct Mocks {
    /// The origin a previous response's `Link` is resolved against to name the page the
    /// next request must ask for: this listener's own address, or a routed case's
    /// configured base URL.
    base_url: String,
    queue: Arc<Queue>,
    records: Arc<Mutex<Vec<RequestRecord>>>,
}

/// The one token a header value may carry, anywhere in it.
const FOREIGN_ORIGIN: &str = "{{foreignOrigin}}";

impl MockServer {
    /// Starts the server. `link_origin` is the origin the fixture's `Link` headers are
    /// written against: an absolute link on exactly that origin is rewritten to the server
    /// so a same-origin next page resolves here; every other link — relative, foreign,
    /// another scheme, or merely sharing a prefix — is served as written.
    ///
    /// The error is the case's failure message: a listener that would not bind, or a fixture
    /// header carrying a token the runner does not define.
    ///
    /// `routed` is for a development-host case, whose client is on `link_origin` itself and
    /// whose transport routes that origin here: its links are served as written, and a
    /// follow-on page is checked against the link resolved on `link_origin`.
    pub async fn start(
        responses: &[MockResponse],
        link_origin: &str,
        routed: bool,
    ) -> Result<MockServer, String> {
        let unbound = |error: io::Error| format!("Failed to start the mock server: {error}");
        let listener = TcpListener::bind("127.0.0.1:0").await.map_err(unbound)?;
        let foreign_listener = TcpListener::bind("127.0.0.1:0").await.map_err(unbound)?;
        let base_url = format!("http://{}", listener.local_addr().map_err(unbound)?);
        let foreign_url = format!("http://{}", foreign_listener.local_addr().map_err(unbound)?);
        let paginated = responses.iter().any(|mock| header(mock, "link").is_some());
        let responses = responses
            .iter()
            .map(|mock| {
                resolve_tokens(mock, &base_url, &foreign_url).map(|mock| {
                    if routed {
                        mock
                    } else {
                        rewrite_link(&mock, link_origin, &base_url)
                    }
                })
            })
            .collect::<Result<Vec<_>, _>>()?;
        let wrong_pages = Arc::new(Mutex::new(0));
        let queue = Arc::new(Queue {
            responses,
            paginated,
            served: Mutex::new(0),
            wrong_pages: wrong_pages.clone(),
        });
        let records = Arc::new(Mutex::new(Vec::new()));
        let foreign_records = Arc::new(Mutex::new(Vec::new()));
        let page_origin = if routed { link_origin } else { &base_url };
        let servers = [
            serve_origin(listener, page_origin, &queue, &records),
            serve_origin(foreign_listener, &foreign_url, &queue, &foreign_records),
        ];
        Ok(MockServer {
            base_url,
            foreign_url,
            records,
            foreign_records,
            wrong_pages,
            servers,
        })
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    /// The second origin, `scheme://host:port` with no trailing slash, as
    /// `{{foreignOrigin}}` resolves.
    pub fn foreign_url(&self) -> &str {
        &self.foreign_url
    }

    pub fn shutdown(self) -> Recorded {
        for server in &self.servers {
            server.abort();
        }
        let taken = |records: &Arc<Mutex<Vec<RequestRecord>>>| {
            records
                .lock()
                .map(|records| records.clone())
                .unwrap_or_default()
        };
        Recorded {
            requests: taken(&self.records),
            foreign: taken(&self.foreign_records),
            wrong_pages: self
                .wrong_pages
                .lock()
                .map(|count| *count)
                .unwrap_or_default(),
        }
    }
}

fn serve_origin(
    listener: TcpListener,
    base_url: &str,
    queue: &Arc<Queue>,
    records: &Arc<Mutex<Vec<RequestRecord>>>,
) -> JoinHandle<()> {
    let mocks = Arc::new(Mocks {
        base_url: base_url.to_string(),
        queue: queue.clone(),
        records: records.clone(),
    });
    let router = Router::new().fallback(answer).with_state(mocks);
    tokio::spawn(async move {
        let _ = axum::serve(listener, router).await;
    })
}

/// Replaces `{{foreignOrigin}}` anywhere in a header value with the second origin. Any
/// other `{{` left in a value is a fixture error, not a literal: a typo'd token served as
/// written would resolve as a same-origin path, and a case counting foreign requests would
/// pass having never named the foreign origin.
///
/// In the body, every string value has `{{origin}}` replaced by the server's own origin and
/// `{{foreignOrigin}}` by the second (conformance/schema.json): an upload's create answers
/// the URL its PUT goes to, and a test names the server it runs against that way.
fn resolve_tokens(
    mock: &MockResponse,
    origin: &str,
    foreign_origin: &str,
) -> Result<MockResponse, String> {
    let mut resolved = mock.clone();
    if let Some(body) = &mut resolved.body {
        resolve_body(body, origin, foreign_origin);
    }
    for (name, value) in &mut resolved.headers {
        *value = value.replace(FOREIGN_ORIGIN, foreign_origin);
        if value.contains("{{") {
            return Err(format!(
                "fixture error: header {name} carries an unrecognised token in {value:?}; only {FOREIGN_ORIGIN} is defined (conformance/schema.json)"
            ));
        }
    }
    Ok(resolved)
}

const ORIGIN: &str = "{{origin}}";

fn resolve_body(value: &mut Value, origin: &str, foreign_origin: &str) {
    match value {
        Value::String(text) if text.contains("{{") => {
            *text = text
                .replace(ORIGIN, origin)
                .replace(FOREIGN_ORIGIN, foreign_origin);
        }
        Value::Array(items) => {
            for item in items {
                resolve_body(item, origin, foreign_origin);
            }
        }
        Value::Object(fields) => {
            for field in fields.values_mut() {
                resolve_body(field, origin, foreign_origin);
            }
        }
        _ => {}
    }
}

/// Rewrites a `Link` header's targets whose origin is exactly the fixture origin to the
/// server's, and leaves every other target as written.
fn rewrite_link(mock: &MockResponse, link_origin: &str, server_url: &str) -> MockResponse {
    let Some((name, value)) = mock
        .headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("link"))
        .map(|(name, value)| (name.clone(), value.clone()))
    else {
        return mock.clone();
    };
    let (Ok(from), Ok(to)) = (Url::parse(link_origin), Url::parse(server_url)) else {
        return mock.clone();
    };
    let rewritten_value = rewrite_targets(&value, &from, &to);
    let mut rewritten = mock.clone();
    rewritten.headers.insert(name, rewritten_value);
    rewritten
}

/// Walks the header for `<target>` segments and rewrites each target by its own origin. A
/// URI-reference cannot contain `>`, so the brackets are the only delimiter that matters;
/// commas inside a target or a quoted parameter are left alone.
fn rewrite_targets(header: &str, from: &Url, to: &Url) -> String {
    let mut out = String::with_capacity(header.len());
    let mut rest = header;
    while let Some((before, after)) = rest.split_once('<') {
        out.push_str(before);
        out.push('<');
        let Some((target, tail)) = after.split_once('>') else {
            out.push_str(after);
            return out;
        };
        out.push_str(&rewrite_target(target, from, to));
        out.push('>');
        rest = tail;
    }
    out.push_str(rest);
    out
}

/// A network-path reference (`//host/path`) names an origin too; it is resolved against
/// the fixture origin's scheme before being classified, so it is rewritten or refused by
/// the origin it actually names rather than passed through unread.
fn rewrite_target(target: &str, from: &Url, to: &Url) -> String {
    let parsed = if target.starts_with("//") {
        from.join(target)
    } else {
        Url::parse(target)
    };
    let Ok(mut url) = parsed else {
        return target.to_string();
    };
    if url.origin() != from.origin() {
        return url.to_string();
    }
    let _ = url.set_scheme(to.scheme());
    let _ = url.set_host(to.host_str());
    let _ = url.set_port(to.port());
    url.to_string()
}

fn header<'a>(mock: &'a MockResponse, name: &str) -> Option<&'a str> {
    mock.headers
        .iter()
        .find(|(header, _)| header.eq_ignore_ascii_case(name))
        .map(|(_, value)| value.as_str())
}

/// The page the previous response's `Link` told the client to ask for next, as a
/// path-and-query on this server, resolved against the URL that response answered — a
/// relative target like `?page=2` names a page under it. `None` when the previous response
/// was not a page at all (a 429 carrying a `Link` is retried, not followed), had no next
/// link, or pointed away from this server, which is the client's problem to refuse, not
/// ours.
fn expected_page(mocks: &Mocks, index: usize, previous_request: &str) -> Option<String> {
    let previous = mocks.queue.responses.get(index.checked_sub(1)?)?;
    if !(200..300).contains(&previous.status) {
        return None;
    }
    let target = next_link(header(previous, "link")?)?;
    let base = Url::parse(&mocks.base_url)
        .ok()?
        .join(previous_request)
        .ok()?;
    let next = base.join(&target).ok()?;
    (next.origin() == base.origin()).then(|| match next.query() {
        Some(query) => format!("{}?{query}", next.path()),
        None => next.path().to_string(),
    })
}

async fn answer(State(mocks): State<Arc<Mocks>>, request: Request) -> Response<Body> {
    let (parts, body) = request.into_parts();
    let bytes = axum::body::to_bytes(body, usize::MAX)
        .await
        .unwrap_or_default();
    let requested = match parts.uri.query() {
        Some(query) => format!("{}?{query}", parts.uri.path()),
        None => parts.uri.path().to_string(),
    };
    // The queue position is taken under the same locks as the record, queue first, so the
    // two origins draw distinct responses in the order their requests arrived.
    let (index, position, previous_request) = {
        let Ok(mut served) = mocks.queue.served.lock() else {
            return (StatusCode::INTERNAL_SERVER_ERROR, "queue lock poisoned").into_response();
        };
        let Ok(mut records) = mocks.records.lock() else {
            return (StatusCode::INTERNAL_SERVER_ERROR, "record lock poisoned").into_response();
        };
        let previous_request = records.last().map(|record| {
            let query = url::form_urlencoded::Serializer::new(String::new())
                .extend_pairs(&record.query)
                .finish();
            if query.is_empty() {
                record.path.clone()
            } else {
                format!("{}?{query}", record.path)
            }
        });
        records.push(RequestRecord {
            time: Instant::now(),
            served_at: Instant::now(),
            method: parts.method.to_string(),
            path: parts.uri.path().to_string(),
            query: url::form_urlencoded::parse(parts.uri.query().unwrap_or_default().as_bytes())
                .map(|(name, value)| (name.into_owned(), value.into_owned()))
                .collect(),
            body: bytes,
            headers: parts.headers.clone(),
        });
        let index = *served;
        *served += 1;
        (
            index,
            records.len() - 1,
            previous_request.unwrap_or_default(),
        )
    };

    if let Some(expected) =
        expected_page(&mocks, index, &previous_request).filter(|expected| *expected != requested)
    {
        if let Ok(mut count) = mocks.queue.wrong_pages.lock() {
            *count += 1;
        }
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("expected the next page {expected}, got a request for {requested}"),
        )
            .into_response();
    }

    match mocks.queue.responses.get(index) {
        Some(mock) => {
            if mock.delay > 0 {
                tokio::time::sleep(Duration::from_millis(mock.delay)).await;
            }
            if let Some(record) = mocks
                .records
                .lock()
                .ok()
                .as_deref_mut()
                .and_then(|records| records.get_mut(position))
            {
                record.served_at = Instant::now();
            }
            if mock.network_error {
                // A lost response: the request has arrived, and the connection closes with
                // no answer. Unwinding ends the connection's task, which drops the socket;
                // `resume_unwind` skips the panic hook, so nothing is printed.
                std::panic::resume_unwind(Box::new(LostResponse));
            }
            serve(mock)
        }
        None if mocks.queue.paginated => {
            (StatusCode::OK, [(CONTENT_TYPE, "application/json")], "[]").into_response()
        }
        None => StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    }
}

/// The unwind payload that closes a `networkError` request's connection unanswered.
struct LostResponse;

fn serve(mock: &MockResponse) -> Response<Body> {
    let mut response = Response::builder().status(mock.status);
    for (name, value) in &mock.headers {
        response = response.header(name, value);
    }
    let body = match &mock.body {
        Some(Value::Null) | None => Body::empty(),
        Some(body) => Body::from(serde_json::to_vec(body).unwrap_or_default()),
    };
    response
        .body(body)
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

#[cfg(test)]
mod tests {
    use super::*;

    const SERVER: &str = "http://127.0.0.1:4321";

    fn linked(link: &str) -> MockResponse {
        let mut mock = MockResponse::default();
        mock.headers.insert("Link".into(), link.into());
        mock
    }

    fn mocks(responses: Vec<MockResponse>) -> Mocks {
        Mocks {
            base_url: SERVER.into(),
            queue: Arc::new(Queue {
                responses,
                paginated: true,
                served: Mutex::new(0),
                wrong_pages: Arc::new(Mutex::new(0)),
            }),
            records: Arc::new(Mutex::new(Vec::new())),
        }
    }

    /// The foreign origin is a real listener the transport lets through: a request the SDK
    /// sent there would land, draw the next response from the shared queue, and be recorded
    /// apart from the API origin's.
    /// A `networkError` mock is a lost response: the request arrives and is recorded, and
    /// the client sees a transport failure, never a status, and not one it may take for a
    /// connection never made.
    #[tokio::test]
    async fn a_network_error_closes_the_connection_unanswered() {
        use fizzy_sdk::http::{HttpClient, ReqwestClient};
        let lost = MockResponse {
            network_error: true,
            ..MockResponse::default()
        };
        let server = MockServer::start(&[lost], SERVER, false).await.unwrap();
        let request = fizzy_sdk::http::Request::builder()
            .method("POST")
            .uri(format!("{}/999/cards.json", server.base_url()))
            .body(bytes::Bytes::from_static(b"{}"))
            .unwrap();
        let client = ReqwestClient::with_timeout(Duration::from_secs(5)).unwrap();
        let error = client.send(request).await.unwrap_err();
        assert_eq!(error.code(), fizzy_sdk::ErrorCode::Network, "{error:?}");
        assert!(!error.is_timeout(), "{error:?}");
        let recorded = server.shutdown();
        assert_eq!(recorded.requests.len(), 1);
        // Through a client: the lost create probes once.
        let lost = MockResponse {
            network_error: true,
            ..MockResponse::default()
        };
        let ok = MockResponse {
            status: 200,
            ..MockResponse::default()
        };
        let server = MockServer::start(&[lost, ok], SERVER, false).await.unwrap();
        let client = fizzy_sdk::ClientBuilder::new(
            fizzy_sdk::Config::default().with_base_url(server.base_url()),
        )
        .access_token("t")
        .build()
        .unwrap();
        let account = client.for_account("999").unwrap();
        let operation = account
            .scope()
            .operation(&fizzy_sdk::routes::CREATE_CARD, &[])
            .unwrap();
        let error = client.execute(operation).await.unwrap_err();
        let recorded = server.shutdown();
        let paths: Vec<_> = recorded.requests.iter().map(|r| r.path.clone()).collect();
        assert_eq!(paths, ["/999/cards.json", "/my/identity.json"], "{error:?}");
    }

    #[tokio::test]
    async fn the_foreign_origin_answers_from_the_same_queue_and_records_apart() {
        use crate::transport::Intercept;
        use fizzy_sdk::http::{HttpClient, Request};

        let redirect = MockResponse {
            status: 302,
            headers: [("Location".into(), "{{foreignOrigin}}/collect".into())].into(),
            ..MockResponse::default()
        };
        let landed = MockResponse {
            status: 200,
            ..MockResponse::default()
        };
        let server = MockServer::start(&[redirect, landed], "https://fizzy.do", false)
            .await
            .unwrap();
        let (transport, refused) =
            Intercept::new(&[server.base_url(), server.foreign_url()]).unwrap();
        let get = |url: String| Request::builder().uri(url).body(Bytes::new()).unwrap();

        let first = transport
            .send(get(format!("{}/999/boards/1", server.base_url())))
            .await
            .unwrap();
        assert_eq!(first.status(), 302);
        let location = first.headers()["location"].to_str().unwrap().to_string();
        assert_eq!(location, format!("{}/collect", server.foreign_url()));
        let second = transport.send(get(location)).await.unwrap();
        assert_eq!(second.status(), 200);

        let recorded = server.shutdown();
        assert_eq!(recorded.requests.len(), 1);
        assert_eq!(recorded.foreign.len(), 1);
        assert_eq!(recorded.foreign[0].path, "/collect");
        assert_eq!(*refused.lock().unwrap(), 0);
    }

    #[test]
    fn resolves_the_foreign_origin_anywhere_and_refuses_any_other_token() {
        let mut mock = MockResponse::default();
        mock.headers
            .insert("Location".into(), "{{foreignOrigin}}/collect?sig=1".into());
        let resolved =
            resolve_tokens(&mock, "http://127.0.0.1:4444", "http://127.0.0.1:5555").unwrap();
        assert_eq!(
            resolved.headers["Location"],
            "http://127.0.0.1:5555/collect?sig=1"
        );
        for stray in [
            "{{foreignOrign}}/collect",
            "<{{foreignOrigin}}/a>; rel=\"next\", <{{httpdate+5s}}>",
            "{{foreignOrigin",
        ] {
            let mut mock = MockResponse::default();
            mock.headers.insert("Link".into(), stray.into());
            assert!(
                resolve_tokens(&mock, "http://127.0.0.1:4444", "http://127.0.0.1:5555").is_err()
            );
        }
    }

    #[test]
    fn resolves_both_origins_in_body_strings_at_any_depth() {
        let mock = MockResponse {
            body: Some(serde_json::json!({
                "direct_upload": {"url": "{{origin}}/disk/t?x=1", "headers": {"A": "b"}},
                "list": ["{{foreignOrigin}}/a", 3, null],
                "plain": "{{other}}",
            })),
            ..MockResponse::default()
        };
        let resolved =
            resolve_tokens(&mock, "http://127.0.0.1:4444", "http://127.0.0.1:5555").unwrap();
        let body = resolved.body.unwrap();
        assert_eq!(
            body["direct_upload"]["url"],
            "http://127.0.0.1:4444/disk/t?x=1"
        );
        assert_eq!(body["list"][0], "http://127.0.0.1:5555/a");
        assert_eq!(body["plain"], "{{other}}");
    }

    fn page(link: &str) -> MockResponse {
        let mut mock = linked(link);
        mock.status = 200;
        mock
    }

    #[test]
    fn rewrites_the_fixture_origin_to_the_server() {
        let mock = linked("<http://localhost:3000/999/boards.json?page=2>; rel=\"next\"");
        let rewritten = rewrite_link(&mock, "http://localhost:3000", SERVER);
        assert_eq!(
            rewritten.headers["Link"],
            "<http://127.0.0.1:4321/999/boards.json?page=2>; rel=\"next\""
        );
    }

    #[test]
    fn leaves_foreign_prefix_sharing_and_downgraded_links_as_written() {
        for link in [
            "<https://evil.example.com/999/boards.json?page=2>; rel=\"next\"",
            "<http://fizzy.do/999/boards.json?page=2>; rel=\"next\"",
            "<https://fizzy.do:444/999/boards.json?page=2>; rel=\"next\"",
            "<https://fizzy.do.evil.example/x?next=https://fizzy.do/x>; rel=\"next\"",
        ] {
            let mock = linked(link);
            let rewritten = rewrite_link(&mock, "https://fizzy.do", SERVER);
            assert_eq!(rewritten.headers["Link"], link);
        }
    }

    #[test]
    fn keeps_commas_inside_targets_and_quoted_parameters() {
        let mock = linked(
            "<https://fizzy.do/a,b?x=1,2>; rel=\"next\"; title=\"one, two\", <https://fizzy.do/c>; rel=\"prev\"",
        );
        let rewritten = rewrite_link(&mock, "https://fizzy.do", SERVER);
        assert_eq!(
            rewritten.headers["Link"],
            "<http://127.0.0.1:4321/a,b?x=1,2>; rel=\"next\"; title=\"one, two\", <http://127.0.0.1:4321/c>; rel=\"prev\""
        );
    }

    #[test]
    fn resolves_network_path_references_by_their_own_origin() {
        let same = linked("<//fizzy.do/999/boards.json?page=2>; rel=\"next\"");
        let rewritten = rewrite_link(&same, "https://fizzy.do", SERVER);
        assert_eq!(
            rewritten.headers["Link"],
            "<http://127.0.0.1:4321/999/boards.json?page=2>; rel=\"next\""
        );
        let foreign = linked("<//evil.example/next>; rel=\"next\"");
        let rewritten = rewrite_link(&foreign, "https://fizzy.do", SERVER);
        assert_eq!(
            rewritten.headers["Link"],
            "<https://evil.example/next>; rel=\"next\""
        );
    }

    #[test]
    fn leaves_relative_links_alone() {
        let link = "</999/boards.json?page=2>; rel=\"next\"";
        let mock = linked(link);
        let rewritten = rewrite_link(&mock, "https://fizzy.do", SERVER);
        assert_eq!(rewritten.headers["Link"], link);
    }

    #[test]
    fn rewrites_only_the_matching_target_of_a_multi_link_header() {
        let mock = linked(
            "<https://fizzy.do/999/boards.json?page=2>; rel=\"next\", <https://other.example/x>; rel=\"prev\"",
        );
        let rewritten = rewrite_link(&mock, "https://fizzy.do", SERVER);
        assert_eq!(
            rewritten.headers["Link"],
            "<http://127.0.0.1:4321/999/boards.json?page=2>; rel=\"next\", <https://other.example/x>; rel=\"prev\""
        );
    }

    #[test]
    fn expects_the_page_the_previous_link_named() {
        let mocks = mocks(vec![
            page("</999/boards.json?page=2>; rel=\"next\""),
            MockResponse::default(),
            page("<https://evil.example.com/x>; rel=\"next\""),
            page("</999/boards.json?page=9>; rel=\"next\""),
            {
                let mut retry = linked("</999/boards.json?page=9>; rel=\"next\"");
                retry.status = 429;
                retry
            },
        ]);
        assert_eq!(expected_page(&mocks, 0, ""), None);
        assert_eq!(
            expected_page(&mocks, 1, "/999/boards.json").as_deref(),
            Some("/999/boards.json?page=2")
        );
        assert_eq!(expected_page(&mocks, 2, "/999/boards.json?page=2"), None);
        assert_eq!(expected_page(&mocks, 3, "/x"), None);
        assert_eq!(
            expected_page(&mocks, 4, "/999/boards.json?page=2").as_deref(),
            Some("/999/boards.json?page=9")
        );
        assert_eq!(expected_page(&mocks, 5, "/999/boards.json?page=9"), None);
    }

    #[test]
    fn resolves_a_relative_next_page_against_the_previous_request() {
        let mocks = mocks(vec![
            page("<?page=2>; rel=\"next\""),
            page("<next?page=3>; rel=\"next\""),
            MockResponse::default(),
        ]);
        assert_eq!(
            expected_page(&mocks, 1, "/999/boards.json").as_deref(),
            Some("/999/boards.json?page=2")
        );
        assert_eq!(
            expected_page(&mocks, 2, "/999/boards.json?page=2").as_deref(),
            Some("/999/next?page=3")
        );
    }
}
