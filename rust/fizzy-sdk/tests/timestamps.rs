//! Timestamps at the typed boundary. A response's instants (`format: date-time`) read as
//! `DateTime`; a request's `created_at` carries no format, so it is the string the caller
//! wrote and goes out exactly as written.

#![allow(clippy::unwrap_used)]

use fizzy_sdk::models::CreateCardRequestContent;

#[test]
fn a_card_body_sends_its_timestamps_as_written() {
    let card = CreateCardRequestContent {
        title: "Imported".to_string(),
        board_id: "1".to_string(),
        created_at: Some("2025-12-31T19:00:00.100-05:00".to_string()),
        ..Default::default()
    };
    let body = serde_json::to_value(&card).unwrap();
    assert_eq!(body["created_at"], "2025-12-31T19:00:00.100-05:00");
    assert!(body.get("last_active_at").is_none());
}

/// Through the generated service, over HTTP: the card body that reaches Fizzy carries the
/// timestamp as the caller wrote it, and the instant Fizzy answers with reads as one.
#[cfg(feature = "reqwest")]
#[tokio::test]
async fn a_created_card_sends_its_timestamp_and_reads_the_answer_as_an_instant() {
    use std::time::Duration;

    use fizzy_sdk::jiff::Timestamp;
    use fizzy_sdk::models::Card;
    use fizzy_sdk::{Client, Config};
    use wiremock::matchers::{body_partial_json, method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/cards.json"))
        .and(body_partial_json(serde_json::json!({
            "created_at": "2026-01-01T00:00:00.100Z",
        })))
        .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
            "id": "1",
            "created_at": "2026-01-01T05:30:00.100+05:30",
        })))
        .expect(1)
        .mount(&server)
        .await;
    let client = Client::builder(Config::default().with_base_url(server.uri()))
        .access_token("test-token")
        .max_attempts(1)
        .max_jitter(Duration::ZERO)
        .build()
        .unwrap();
    let card = CreateCardRequestContent {
        title: "Imported".to_string(),
        board_id: "1".to_string(),
        created_at: Some("2026-01-01T00:00:00.100Z".to_string()),
        ..Default::default()
    };
    let answer: Card = client
        .for_account("999")
        .unwrap()
        .cards()
        .create(&card)
        .await
        .unwrap();
    assert_eq!(
        answer.created_at,
        "2026-01-01T00:00:00.1Z".parse::<Timestamp>().unwrap()
    );
    server.verify().await;
}
