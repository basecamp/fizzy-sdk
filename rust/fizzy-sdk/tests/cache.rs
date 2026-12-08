//! The ETag cache: a repeated read revalidates and takes a 304 as the body it holds.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use fizzy_sdk::AccountClient;
use std::sync::{Arc, Mutex};

use fizzy_sdk::cache::{CachedResponse, FileCache, InMemoryCache, ResponseCache};
use serde_json::json;
use wiremock::matchers::{header, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::builder;

#[tokio::test]
async fn a_304_answers_the_cached_body() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .and(header("If-None-Match", "\"v1\""))
        .respond_with(ResponseTemplate::new(304))
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("ETag", "\"v1\"")
                .set_body_json(json!([{"id": "b1"}])),
        )
        .mount(&server)
        .await;
    let client = builder(&server)
        .cache(InMemoryCache::new())
        .build()
        .unwrap();
    let account = client.for_account("999").unwrap();

    let first = account.get("/boards.json").await.unwrap();
    let second = account.get("/boards.json").await.unwrap();

    assert!(!first.from_cache);
    assert!(second.from_cache);
    assert_eq!(second.status, 200);
    assert_eq!(second.body, first.body);
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests.len(), 2);
    assert!(requests[0].headers.get("if-none-match").is_none());
    assert_eq!(requests[1].headers.get("if-none-match").unwrap(), "\"v1\"");
}

fn boards() -> serde_json::Value {
    json!([{"id": "1", "name": "Board 1", "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/1"}])
}

fn next(link: &str) -> String {
    format!("<{link}>; rel=\"next\"")
}

/// Mounts the answers to the first-page read, each answering once, in order.
async fn answer_in_turn(server: &MockServer, responses: Vec<ResponseTemplate>) {
    for response in responses {
        Mock::given(method("GET"))
            .and(path("/999/boards.json"))
            .respond_with(response)
            .up_to_n_times(1)
            .mount(server)
            .await;
    }
}

fn cached_account(server: &MockServer, cache: impl ResponseCache + 'static) -> AccountClient {
    builder(server)
        .cache(cache)
        .build()
        .unwrap()
        .for_account("999")
        .unwrap()
}

fn first_answer(link: &str) -> ResponseTemplate {
    ResponseTemplate::new(200)
        .insert_header("ETag", "\"v1\"")
        .insert_header("Link", next(link).as_str())
        .insert_header("X-Total-Count", "42")
        .set_body_json(boards())
}

#[tokio::test]
async fn a_bare_304_keeps_the_cached_next_page_and_total_count() {
    let server = MockServer::start().await;
    answer_in_turn(
        &server,
        vec![
            first_answer("/999/boards.json?page=2"),
            ResponseTemplate::new(304),
        ],
    )
    .await;
    let account = cached_account(&server, InMemoryCache::new());

    account.boards().list_page(None).await.unwrap();
    let page = account.boards().list_page(None).await.unwrap();

    assert_eq!(page[0].name, "Board 1");
    assert_eq!(
        page.next(),
        Some(format!("{}/999/boards.json?page=2", server.uri()).as_str())
    );
    assert_eq!(page.total_count(), Some(42));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests[1].headers.get("if-none-match").unwrap(), "\"v1\"");
}

#[tokio::test]
async fn a_304_with_its_own_link_and_count_wins_over_the_cached_ones() {
    let server = MockServer::start().await;
    answer_in_turn(
        &server,
        vec![
            first_answer("/999/boards.json?page=2"),
            ResponseTemplate::new(304)
                .insert_header("link", next("/999/boards.json?page=3").as_str())
                .insert_header("x-total-count", "43"),
        ],
    )
    .await;
    let account = cached_account(&server, InMemoryCache::new());

    account.boards().list_page(None).await.unwrap();
    let page = account.boards().list_page(None).await.unwrap();

    assert_eq!(
        page.next(),
        Some(format!("{}/999/boards.json?page=3", server.uri()).as_str())
    );
    assert_eq!(page.total_count(), Some(43));
}

/// 200 naming page 2, a 304 naming page 3 under a new validator, then a bare 304: the
/// last read continues at page 3 and revalidates with the newest validator.
async fn a_later_bare_304_restores_the_newest_continuation(cache: impl ResponseCache + 'static) {
    let server = MockServer::start().await;
    answer_in_turn(
        &server,
        vec![
            first_answer("/999/boards.json?page=2"),
            ResponseTemplate::new(304)
                .insert_header("ETag", "\"v2\"")
                .insert_header("Link", next("/999/boards.json?page=3").as_str()),
            ResponseTemplate::new(304),
        ],
    )
    .await;
    let account = cached_account(&server, cache);

    let first = account.boards().list_page(None).await.unwrap();
    let second = account.boards().list_page(None).await.unwrap();
    let third = account.boards().list_page(None).await.unwrap();

    let page = |n: u32| format!("{}/999/boards.json?page={n}", server.uri());
    assert_eq!(first.next(), Some(page(2).as_str()));
    assert_eq!(second.next(), Some(page(3).as_str()));
    assert_eq!(third.next(), Some(page(3).as_str()));
    assert_eq!(third.total_count(), Some(42));
    assert_eq!(third[0].name, "Board 1");
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests[1].headers.get("if-none-match").unwrap(), "\"v1\"");
    assert_eq!(requests[2].headers.get("if-none-match").unwrap(), "\"v2\"");
}

#[tokio::test]
async fn a_later_bare_304_restores_the_newest_continuation_in_memory() {
    a_later_bare_304_restores_the_newest_continuation(InMemoryCache::new()).await;
}

#[tokio::test]
async fn a_later_bare_304_restores_the_newest_continuation_on_disk() {
    let directory = std::env::temp_dir().join(format!(
        "fizzy-sdk-cache-test-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    a_later_bare_304_restores_the_newest_continuation(FileCache::new(&directory)).await;
    let _ = std::fs::remove_dir_all(&directory);
}

/// A cache handed to the client that records the key it was last asked to store, so a
/// responder can store a newer entry under that key while a request is in flight.
#[derive(Clone)]
struct Shared {
    inner: Arc<dyn ResponseCache>,
    last_key: Arc<Mutex<Option<String>>>,
}

impl ResponseCache for Shared {
    fn get(&self, key: &str) -> Option<CachedResponse> {
        self.inner.get(key)
    }
    fn set(&self, key: &str, response: CachedResponse) {
        *self.last_key.lock().unwrap() = Some(key.to_string());
        self.inner.set(key, response);
    }
    fn set_if_unchanged(
        &self,
        key: &str,
        expected: &CachedResponse,
        response: CachedResponse,
    ) -> bool {
        self.inner.set_if_unchanged(key, expected, response)
    }
    fn invalidate(&self, key: &str) {
        self.inner.invalidate(key);
    }
    fn clear(&self) {
        self.inner.clear();
    }
}

/// Stores `entry` as request B would have, then answers with `response`: B's 200 lands
/// while this request's 304 is in flight.
struct StoreThenAnswer {
    cache: Shared,
    entry: CachedResponse,
    response: ResponseTemplate,
}

impl wiremock::Respond for StoreThenAnswer {
    fn respond(&self, _request: &wiremock::Request) -> ResponseTemplate {
        let key = self.cache.last_key.lock().unwrap().clone().unwrap();
        self.cache.inner.set(&key, self.entry.clone());
        self.response.clone()
    }
}

/// Request A revalidates v1; B stores a newer entry while A's 304 is in flight. A answers
/// from the entry it revalidated (v1's body and `Link`, with its own `X-Total-Count`), and
/// its merge must not replace B's: the next read revalidates B's entry and reads its body.
async fn a_delayed_304_keeps_a_newer_entry(
    inner: Arc<dyn ResponseCache>,
    b_etag: &str,
    b_board: &str,
) {
    let server = MockServer::start().await;
    let cache = Shared {
        inner,
        last_key: Arc::new(Mutex::new(None)),
    };
    let b_body = json!([{"id": b_board, "name": format!("Board {b_board}"), "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": "https://fizzy.do/999/boards/2"}]);
    let b_entry = CachedResponse {
        etag: b_etag.to_string(),
        body: serde_json::to_vec(&b_body).unwrap().into(),
        link: Some(next("/999/boards.json?page=5")),
        total_count: Some("9".into()),
    };
    answer_in_turn(&server, vec![first_answer("/999/boards.json?page=2")]).await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .respond_with(StoreThenAnswer {
            cache: cache.clone(),
            entry: b_entry,
            response: ResponseTemplate::new(304).insert_header("X-Total-Count", "8"),
        })
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .respond_with(ResponseTemplate::new(304))
        .up_to_n_times(1)
        .mount(&server)
        .await;
    let account = cached_account(&server, cache);

    account.boards().list_page(None).await.unwrap();
    let a = account.boards().list_page(None).await.unwrap();
    let c = account.boards().list_page(None).await.unwrap();

    let page = |n: u32| format!("{}/999/boards.json?page={n}", server.uri());
    assert_eq!(a[0].name, "Board 1");
    assert_eq!(a.next(), Some(page(2).as_str()));
    assert_eq!(a.total_count(), Some(8));
    let requests = server.received_requests().await.unwrap();
    assert_eq!(requests[1].headers.get("if-none-match").unwrap(), "\"v1\"");
    assert_eq!(requests[2].headers.get("if-none-match").unwrap(), b_etag);
    assert_eq!(c[0].name, format!("Board {b_board}"));
    assert_eq!(c.next(), Some(page(5).as_str()));
    assert_eq!(c.total_count(), Some(9));
}

fn temp_cache_dir(label: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "fizzy-sdk-cache-{label}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ))
}

#[tokio::test]
async fn a_delayed_304_keeps_a_newer_entry_in_memory() {
    a_delayed_304_keeps_a_newer_entry(Arc::new(InMemoryCache::new()), "\"v2\"", "2").await;
    a_delayed_304_keeps_a_newer_entry(Arc::new(InMemoryCache::new()), "\"v1\"", "1").await;
}

#[tokio::test]
async fn a_delayed_304_keeps_a_newer_entry_on_disk() {
    for (etag, board) in [("\"v2\"", "2"), ("\"v1\"", "1")] {
        let directory = temp_cache_dir("interleave");
        a_delayed_304_keeps_a_newer_entry(Arc::new(FileCache::new(&directory)), etag, board).await;
        let _ = std::fs::remove_dir_all(&directory);
    }
}

#[test]
fn a_cache_that_does_not_override_set_if_unchanged_stores_nothing() {
    struct Plain(InMemoryCache);
    impl ResponseCache for Plain {
        fn get(&self, key: &str) -> Option<CachedResponse> {
            self.0.get(key)
        }
        fn set(&self, key: &str, response: CachedResponse) {
            self.0.set(key, response);
        }
        fn invalidate(&self, key: &str) {
            self.0.invalidate(key);
        }
        fn clear(&self) {
            self.0.clear();
        }
    }
    let cache = Plain(InMemoryCache::new());
    let v1 = CachedResponse::new("\"v1\"", "[]");
    cache.set("k", v1.clone());
    assert!(!cache.set_if_unchanged("k", &v1, CachedResponse::new("\"v2\"", "[]")));
    assert_eq!(cache.get("k"), Some(v1));
}

#[test]
fn file_cache_ignores_headers_stored_under_another_validator() {
    let directory = std::env::temp_dir().join(format!(
        "fizzy-sdk-cache-headers-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let cache = FileCache::new(&directory);
    cache.set(
        "k",
        fizzy_sdk::cache::CachedResponse {
            etag: "\"v1\"".into(),
            body: "[]".into(),
            link: Some(next("/page=2")),
            total_count: Some("7".into()),
        },
    );
    assert_eq!(cache.get("k").unwrap().total_count.as_deref(), Some("7"));
    // Another writer sharing the directory (the Go layout) replaces the validator only.
    std::fs::write(directory.join("etags.json"), r#"{"k": "\"v9\""}"#).unwrap();
    let entry = cache.get("k").unwrap();
    assert_eq!(entry.etag, "\"v9\"");
    assert_eq!(entry.link, None);
    assert_eq!(entry.total_count, None);
    let _ = std::fs::remove_dir_all(&directory);
}

/// Every file the cache writes is owner-only, and so is every directory, whether the cache
/// made it or found it already there with wider permissions.
#[cfg(unix)]
#[test]
fn file_cache_writes_owner_only_files_and_directories() {
    use std::os::unix::fs::PermissionsExt;
    let mode =
        |path: &std::path::Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;

    let directory = temp_cache_dir("modes");
    std::fs::create_dir_all(&directory).unwrap();
    std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o755)).unwrap();
    // "missing" is made on the way to the cache directory and never holds a file itself.
    // Under the usual umask (022) main leaves it 0755; under 077 main passes this too.
    let cache = FileCache::new(directory.join("missing").join("nested"));
    cache.set("k", CachedResponse::new("\"v1\"", "[]"));

    let mut seen = 0;
    let mut stack = vec![directory.join("missing")];
    while let Some(dir) = stack.pop() {
        assert_eq!(mode(&dir), 0o700, "{}", dir.display());
        for entry in std::fs::read_dir(&dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                stack.push(path);
            } else {
                assert_eq!(mode(&path), 0o600, "{}", path.display());
                assert!(
                    !path.to_string_lossy().ends_with(".tmp"),
                    "{}",
                    path.display()
                );
                seen += 1;
            }
        }
    }
    assert!(seen >= 2, "expected a body and the etags file, saw {seen}");

    // A directory that already existed with wider permissions is narrowed on the next write.
    let responses = std::fs::read_dir(directory.join("missing").join("nested"))
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.is_dir())
        .unwrap();
    std::fs::set_permissions(&responses, std::fs::Permissions::from_mode(0o755)).unwrap();
    cache.set("k", CachedResponse::new("\"v2\"", "[1]"));
    assert_eq!(mode(&responses), 0o700);
    let _ = std::fs::remove_dir_all(&directory);
}

/// Sends its session in a second `Cookie` field, after an unrelated one, as a custom
/// strategy may.
struct TwoCookieAuth(&'static str);

#[async_trait::async_trait]
impl fizzy_sdk::AuthStrategy for TwoCookieAuth {
    async fn authenticate(
        &self,
        request: &mut http::Request<bytes::Bytes>,
    ) -> Result<(), fizzy_sdk::Error> {
        let headers = request.headers_mut();
        headers.append(
            http::header::COOKIE,
            http::HeaderValue::from_static("pref=dark"),
        );
        headers.append(
            http::header::COOKIE,
            http::HeaderValue::from_str(&format!("session_token={}", self.0)).unwrap(),
        );
        Ok(())
    }
}

/// Answers 304 to `If-None-Match: "v1"`, else a board named for the request's session.
struct BoardOfSession;

impl wiremock::Respond for BoardOfSession {
    fn respond(&self, request: &wiremock::Request) -> ResponseTemplate {
        if request
            .headers
            .get("if-none-match")
            .is_some_and(|value| value == "\"v1\"")
        {
            return ResponseTemplate::new(304);
        }
        let session = request
            .headers
            .get_all("cookie")
            .iter()
            .flat_map(|value| value.to_str().unwrap().split("; "))
            .find_map(|pair| pair.strip_prefix("session_token="))
            .unwrap()
            .to_string();
        ResponseTemplate::new(200)
            .insert_header("ETag", "\"v1\"")
            .set_body_json(json!([{"id": "1", "name": format!("Board of {session}")}]))
    }
}

/// A session carried in a second `Cookie` field still keys the cache: two such sessions
/// get separate entries, so neither's 304 replays the other's body.
#[tokio::test]
async fn a_session_in_a_second_cookie_field_keys_the_cache() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .respond_with(BoardOfSession)
        .mount(&server)
        .await;
    let directory = std::env::temp_dir().join(format!(
        "fizzy-sdk-cache-cookies-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    let session = |token: &'static str| {
        fizzy_sdk::Client::builder(fizzy_sdk::Config::default().with_base_url(server.uri()))
            .auth_strategy(TwoCookieAuth(token))
            .cache(FileCache::new(&directory))
            .build()
            .unwrap()
            .for_account("999")
            .unwrap()
    };
    let (alice, bob) = (session("alice"), session("bob"));

    for (account, want) in [
        (&alice, "Board of alice"),
        (&bob, "Board of bob"),
        (&alice, "Board of alice"),
        (&bob, "Board of bob"),
    ] {
        let response = account.get("/boards.json").await.unwrap();
        let body: serde_json::Value = serde_json::from_slice(&response.body).unwrap();
        assert_eq!(body[0]["name"], want);
    }
    let requests = server.received_requests().await.unwrap();
    let seen = requests
        .iter()
        .map(|request| {
            request
                .headers
                .get("if-none-match")
                .map(|value| value.to_str().unwrap().to_string())
        })
        .collect::<Vec<_>>();
    let v1 = Some("\"v1\"".to_string());
    assert_eq!(seen, [None, None, v1.clone(), v1]);
    let _ = std::fs::remove_dir_all(&directory);
}
