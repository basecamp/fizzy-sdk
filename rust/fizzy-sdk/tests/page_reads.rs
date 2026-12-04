//! Single-page reads: the `*_page` siblings of the `Link`-paginated reads, which send
//! exactly one request and hand back the continuation for the next page.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use std::sync::Arc;

use fizzy_sdk::ErrorCode;
use fizzy_sdk::services::cards::ListCardsParams;
use serde_json::json;
use wiremock::matchers::{method, path, query_param, query_param_is_missing};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::{Recorder, account, builder};

fn board(id: &str) -> serde_json::Value {
    json!({"id": id, "name": format!("Board {id}"), "all_access": true, "created_at": "2026-01-01T00:00:00Z", "url": format!("https://fizzy.do/999/boards/{id}")})
}

fn first_page(link: Option<&str>) -> ResponseTemplate {
    let response = ResponseTemplate::new(200).set_body_json(json!([board("1"), board("2")]));
    match link {
        Some(link) => response.insert_header("Link", format!("<{link}>; rel=\"next\"").as_str()),
        None => response,
    }
}

async fn mount_first(server: &MockServer, response: ResponseTemplate) {
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .and(query_param_is_missing("page"))
        .respond_with(response)
        .mount(server)
        .await;
}

/// Every request the server saw, as `path?query`.
async fn requested(server: &MockServer) -> Vec<String> {
    server
        .received_requests()
        .await
        .unwrap()
        .iter()
        .map(|request| match request.url.query() {
            Some(query) => format!("{}?{query}", request.url.path()),
            None => request.url.path().to_string(),
        })
        .collect()
}

#[tokio::test]
async fn a_page_read_sends_one_request_and_hands_back_the_next_url() {
    let server = MockServer::start().await;
    mount_first(&server, first_page(Some("/999/boards.json?page=2"))).await;

    let page = account(&server).boards().list_page(None).await.unwrap();

    assert_eq!(page.len(), 2);
    assert_eq!(page[1].name, "Board 2");
    assert_eq!(
        page.next(),
        Some(format!("{}/999/boards.json?page=2", server.uri()).as_str())
    );
    assert!(page.has_next());
    assert_eq!(page.total_count(), None);
    assert_eq!(requested(&server).await, ["/999/boards.json"]);
}

#[tokio::test]
async fn a_page_read_reports_x_total_count() {
    let server = MockServer::start().await;
    mount_first(
        &server,
        first_page(None).insert_header("X-Total-Count", "42"),
    )
    .await;

    let page = account(&server).boards().list_page(None).await.unwrap();

    assert_eq!(page.total_count(), Some(42));
}

#[tokio::test]
async fn the_last_page_has_no_continuation() {
    let server = MockServer::start().await;
    mount_first(&server, first_page(None)).await;

    let page = account(&server).boards().list_page(None).await.unwrap();

    assert_eq!(page.next(), None);
    assert!(!page.has_next());
}

#[tokio::test]
async fn a_continuation_is_fetched_verbatim_in_exactly_one_request() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards/archive.json"))
        .and(query_param("page", "2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!([board("3")])))
        .mount(&server)
        .await;
    let continuation = format!("{}/999/boards/archive.json?page=2", server.uri());

    let page = account(&server)
        .boards()
        .list_page(Some(&continuation))
        .await
        .unwrap();

    assert_eq!(page[0].name, "Board 3");
    assert_eq!(page.next(), None);
    assert_eq!(
        requested(&server).await,
        ["/999/boards/archive.json?page=2"]
    );
}

#[tokio::test]
async fn a_continuation_ignores_the_filters() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/cards.json"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!([])))
        .mount(&server)
        .await;
    let continuation = format!("{}/999/cards.json?page=2", server.uri());
    let params = ListCardsParams {
        board_ids: Some(vec!["b1".into()]),
        ..Default::default()
    };

    account(&server)
        .cards()
        .list_page(&params, Some(&continuation))
        .await
        .unwrap();

    assert_eq!(requested(&server).await, ["/999/cards.json?page=2"]);
}

#[tokio::test]
async fn an_empty_continuation_reads_the_first_page() {
    let server = MockServer::start().await;
    mount_first(&server, first_page(None)).await;

    let page = account(&server).boards().list_page(Some("")).await.unwrap();

    assert_eq!(page.len(), 2);
    assert_eq!(requested(&server).await, ["/999/boards.json"]);
}

#[tokio::test]
async fn a_next_link_off_the_origin_is_refused_when_the_page_is_read() {
    let server = MockServer::start().await;
    mount_first(
        &server,
        first_page(Some("https://evil.example.com/999/boards.json?page=2")),
    )
    .await;

    let error = account(&server).boards().list_page(None).await.unwrap_err();

    assert_eq!(error.code(), ErrorCode::Usage);
    assert_eq!(requested(&server).await.len(), 1);
}

#[tokio::test]
async fn a_continuation_that_is_not_an_absolute_url_on_the_base_origin_is_refused_unsent() {
    let server = MockServer::start().await;
    mount_first(&server, first_page(None)).await;
    let port = url::Url::parse(&server.uri()).unwrap().port().unwrap();
    let other_port = format!("http://127.0.0.1:{}/999/boards.json?page=2", port ^ 1);
    let refused = [
        "https://evil.example.com/999/boards.json?page=2",
        other_port.as_str(),
        "/999/boards.json?page=2",
        "999/boards.json?page=2",
        "//evil.example.com/999/boards.json?page=2",
        "mailto:someone@example.com",
        "not a url",
    ];
    let account = account(&server);

    for continuation in refused {
        let error = account
            .boards()
            .list_page(Some(continuation))
            .await
            .unwrap_err();
        assert_eq!(error.code(), ErrorCode::Usage, "{continuation}");
    }

    assert!(requested(&server).await.is_empty());
}

#[tokio::test]
async fn a_continuation_is_retried_and_announced_as_the_walking_operation() {
    let server = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .and(query_param("page", "2"))
        .respond_with(ResponseTemplate::new(503))
        .up_to_n_times(1)
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .and(query_param("page", "2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!([board("3")])))
        .mount(&server)
        .await;
    let recorder = Arc::new(Recorder::default());
    let client = builder(&server).hooks(recorder.clone()).build().unwrap();
    let continuation = format!("{}/999/boards.json?page=2", server.uri());

    let page = client
        .for_account("999")
        .unwrap()
        .boards()
        .list_page(Some(&continuation))
        .await
        .unwrap();

    assert_eq!(page[0].name, "Board 3");
    assert_eq!(requested(&server).await.len(), 2);
    assert_eq!(recorder.started(), ["Boards.ListBoards"]);
    assert_eq!(recorder.retries(), [2]);
}

#[tokio::test]
async fn a_page_read_walks_on_with_next_page() {
    let server = MockServer::start().await;
    mount_first(&server, first_page(Some("/999/boards.json?page=2"))).await;
    Mock::given(method("GET"))
        .and(path("/999/boards.json"))
        .and(query_param("page", "2"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!([board("3")])))
        .mount(&server)
        .await;
    let account = account(&server);

    let first = account.boards().list_page(None).await.unwrap();
    let second = account.client().next_page(&first).await.unwrap().unwrap();

    assert_eq!(second[0].name, "Board 3");
    assert!(account.client().next_page(&second).await.unwrap().is_none());
}

#[tokio::test]
async fn a_relative_next_link_resolves_against_the_url_that_answered() {
    let server = MockServer::start().await;
    mount_first(
        &server,
        ResponseTemplate::new(302).insert_header("Location", "/999/moved/boards.json"),
    )
    .await;
    Mock::given(method("GET"))
        .and(path("/999/moved/boards.json"))
        .respond_with(first_page(Some("boards.json?page=2")))
        .mount(&server)
        .await;

    let page = account(&server).boards().list_page(None).await.unwrap();

    assert_eq!(
        page.next(),
        Some(format!("{}/999/moved/boards.json?page=2", server.uri()).as_str())
    );
}
