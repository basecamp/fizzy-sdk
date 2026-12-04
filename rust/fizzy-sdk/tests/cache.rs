//! The ETag cache: a repeated read revalidates and takes a 304 as the body it holds.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use fizzy_sdk::AccountClient;
use fizzy_sdk::cache::{FileCache, InMemoryCache, ResponseCache};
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
