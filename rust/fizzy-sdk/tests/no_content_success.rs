//! An operation that may succeed with no content (`x-fizzy-no-content-success`):
//! `UpdateBoard` answers 200 with the board, or 204 with no body when the update removes
//! the caller's own access to the board. The result is `Option<Board>`: present on the
//! 200, absent on the 204, and never an empty board standing in for either.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, clippy::expect_used, missing_docs)]

mod support;

use fizzy_sdk::models::UpdateBoardRequestContent;
use serde_json::json;
use wiremock::matchers::{body_json, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::account;

fn removing_own_access() -> UpdateBoardRequestContent {
    UpdateBoardRequestContent {
        all_access: Some(false),
        user_ids: Some(vec!["7".into()]),
        ..Default::default()
    }
}

#[tokio::test]
async fn update_board_answers_the_updated_board_on_200() {
    let server = MockServer::start().await;
    let body = UpdateBoardRequestContent {
        name: Some("Renamed".into()),
        ..Default::default()
    };
    Mock::given(method("PATCH"))
        .and(path("/999/boards/42"))
        .and(body_json(json!({"name": "Renamed"})))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({
            "id": "42",
            "name": "Renamed",
            "all_access": true,
            "created_at": "2026-01-01T00:00:00Z",
            "url": "https://fizzy.do/999/boards/42",
        })))
        .expect(1)
        .mount(&server)
        .await;

    let board = account(&server)
        .boards()
        .update("42", &body)
        .await
        .unwrap()
        .expect("a 200 carries the board");

    assert_eq!(board.id, "42");
    assert_eq!(board.name, "Renamed");
    assert!(board.all_access);
    server.verify().await;
}

#[tokio::test]
async fn update_board_answers_no_board_on_204_with_an_empty_body() {
    let server = MockServer::start().await;
    Mock::given(method("PATCH"))
        .and(path("/999/boards/42"))
        .and(body_json(json!({"all_access": false, "user_ids": ["7"]})))
        .respond_with(ResponseTemplate::new(204))
        .expect(1)
        .mount(&server)
        .await;

    let answer = account(&server)
        .boards()
        .update("42", &removing_own_access())
        .await
        .unwrap();

    assert_eq!(answer, None);
    server.verify().await;
}

/// Only the 204 is "no board". A 200 with nothing in it is still the decode error it always
/// was, not `None` and not an empty board.
#[tokio::test]
async fn update_board_still_refuses_a_200_with_an_empty_body() {
    let server = MockServer::start().await;
    Mock::given(method("PATCH"))
        .and(path("/999/boards/42"))
        .respond_with(ResponseTemplate::new(200))
        .expect(1)
        .mount(&server)
        .await;

    let error = account(&server)
        .boards()
        .update("42", &removing_own_access())
        .await
        .unwrap_err();

    assert_eq!(error.http_status(), Some(200));
    assert!(error.to_string().contains("empty response body"), "{error}");
}
