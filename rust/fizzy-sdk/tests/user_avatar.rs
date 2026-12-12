//! UpdateUser carries the avatar as the signed id of an upload, and a body with only one of
//! name and avatar sends only that key: a blank name is a 422 (Go's
//! `users_avatar_test.go`).

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use fizzy_sdk::models::UpdateUserRequestContent;
use serde_json::{Value, json};
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

const USER: &str = r#"{"id":"u1","name":"Kevin","role":"member","active":true,"email_address":"k@example.com","created_at":"2026-01-01T00:00:00Z","url":"https://fizzy.example/999/users/u1","avatar_url":"https://fizzy.example/999/users/u1/avatar"}"#;

async fn sent(body: UpdateUserRequestContent) -> Value {
    let server = MockServer::start().await;
    Mock::given(method("PATCH"))
        .and(path("/999/users/u1"))
        .respond_with(ResponseTemplate::new(200).set_body_raw(USER, "application/json"))
        .expect(1)
        .mount(&server)
        .await;
    let user = support::account(&server)
        .users()
        .update("u1", &body)
        .await
        .unwrap();
    assert_eq!(user.id, "u1");
    let requests = server.received_requests().await.unwrap();
    serde_json::from_slice(&requests[0].body).unwrap()
}

#[tokio::test]
async fn an_avatar_alone_sends_only_the_avatar() {
    let body = UpdateUserRequestContent {
        avatar: Some("signed-123".into()),
        ..UpdateUserRequestContent::default()
    };
    assert_eq!(sent(body).await, json!({"avatar": "signed-123"}));
}

#[tokio::test]
async fn a_name_alone_sends_no_avatar_key() {
    let body = UpdateUserRequestContent {
        name: Some("Kevin".into()),
        ..UpdateUserRequestContent::default()
    };
    assert_eq!(sent(body).await, json!({"name": "Kevin"}));
}

#[tokio::test]
async fn both_send_both() {
    let body = UpdateUserRequestContent {
        name: Some("Kevin".into()),
        avatar: Some("signed-123".into()),
    };
    assert_eq!(
        sent(body).await,
        json!({"name": "Kevin", "avatar": "signed-123"})
    );
}
