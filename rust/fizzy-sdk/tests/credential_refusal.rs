//! A bearer token that cannot be a header value is refused before anything is sent,
//! without its value and without an HTTP status, so it is never taken for a 401
//! (basecamp/basecamp-sdk#1182). A session cookie is percent-encoded, so any value is
//! sendable there.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

use fizzy_sdk::{Client, Config, ErrorCode};
use wiremock::MockServer;

const SECRET: &str = "SECRETVALUE";

#[tokio::test]
async fn an_unsendable_bearer_token_is_refused_without_its_value_or_a_status() {
    let server = MockServer::start().await;
    for token in [
        format!("x\n{SECRET}"),
        format!("x\r{SECRET}"),
        format!("x\0{SECRET}"),
    ] {
        let error = Client::builder(Config::default().with_base_url(server.uri()))
            .access_token(token.clone())
            .build()
            .unwrap()
            .for_account("999")
            .unwrap()
            .boards()
            .get("b1")
            .await
            .unwrap_err();

        assert_eq!(error.code(), ErrorCode::AuthRequired, "{token:?}");
        assert_eq!(error.http_status(), None, "{token:?}: nothing was sent");
        assert!(!error.is_retryable(), "{token:?}");
        assert!(!format!("{error} {error:?}").contains(SECRET), "{error:?}");
    }
    assert!(
        server.received_requests().await.unwrap().is_empty(),
        "nothing was sent"
    );
}
