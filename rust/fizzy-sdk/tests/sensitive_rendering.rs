//! Bearer members render redacted (basecamp-sdk SPEC §9 "Bearer Members Render Redacted"). A
//! bearer member is one whose `x-fizzy-sensitive` carries `bearer: true`: a value whose holder
//! can act with it. Rust redacts wider than the bearer set: every member carrying
//! `x-fizzy-sensitive` is a `SensitiveString`, so `{:?}` and `{:#?}` print `[REDACTED]`
//! wherever the value sits, while reading it, serde and equality keep the value. An empty value
//! renders as itself. The hooks test holds that no hook argument, nor any error in its chain,
//! carries a bearer value on success or on failure.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, clippy::expect_used, missing_docs)]

mod support;

use std::fmt::Write as _;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use fizzy_sdk::Error;
use fizzy_sdk::models::{
    AccessToken, CreatePushSubscriptionRequestContent, CreateSessionRequestContent,
    PendingAuthentication, RedeemMagicLinkRequestContent, RegisterDeviceRequestContent,
    SessionAuthorization, Webhook,
};
use fizzy_sdk::observability::{Hooks, OperationInfo, OperationState, RequestInfo, RequestResult};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::builder;

const ACCESS_TOKEN: &str = "canary-access-token-7f3a";
const PENDING: &str = "canary-pending-auth-7f3a";
const SESSION: &str = "canary-session-token-7f3a";
const CODE: &str = "canary-magic-code-7f3a";
const SIGNING: &str = "canary-signing-secret-7f3a";
const PUSH: &str = "canary-apns-push-token-7f3a";
const AUTH_KEY: &str = "canary-push-auth-key-7f3a";

const CANARIES: [&str; 7] = [
    ACCESS_TOKEN,
    PENDING,
    SESSION,
    CODE,
    SIGNING,
    PUSH,
    AUTH_KEY,
];

fn access_token_wire() -> Value {
    json!({"id": "t1", "description": "CLI", "permission": "write",
           "created_at": "2026-12-11T00:00:00Z", "token": ACCESS_TOKEN})
}

fn webhook_wire() -> Value {
    json!({"id": "w1", "name": "Deploys", "payload_url": "https://hooks.example.com/in",
           "url": "https://fizzy.example.com/999/boards/b1/webhooks/w1",
           "subscribed_actions": ["card_published"], "signing_secret": SIGNING, "active": true,
           "created_at": "2026-12-11T00:00:00Z"})
}

/// Each type with a bearer member, the wire JSON carrying a canary in it, the member's
/// name and the canary.
fn cases() -> Vec<(&'static str, Value, &'static str, &'static str)> {
    vec![
        ("AccessToken", access_token_wire(), "token", ACCESS_TOKEN),
        (
            "PendingAuthentication",
            json!({"pending_authentication_token": PENDING}),
            "pending_authentication_token",
            PENDING,
        ),
        (
            "SessionAuthorization",
            json!({"session_token": SESSION, "requires_signup_completion": false}),
            "session_token",
            SESSION,
        ),
        (
            "RedeemMagicLinkRequestContent",
            json!({"code": CODE}),
            "code",
            CODE,
        ),
        ("Webhook", webhook_wire(), "signing_secret", SIGNING),
        (
            "RegisterDeviceRequestContent",
            json!({"token": PUSH, "platform": "apple", "name": "phone"}),
            "token",
            PUSH,
        ),
        (
            "CreatePushSubscriptionRequestContent",
            json!({"endpoint": "https://push.example.com/e", "p256dh_key": "p256", "auth_key": AUTH_KEY}),
            "auth_key",
            AUTH_KEY,
        ),
    ]
}

fn renderings<T: std::fmt::Debug>(value: &T) -> Vec<String> {
    vec![
        format!("{value:?}"),
        format!("{value:#?}"),
        format!("{:?}", vec![value]),
        format!("{:?}", Some(value)),
        format!("{:?}", (value, 1)),
    ]
}

/// Reads `wire` as `T`, and checks that every rendering hides `secret` and says
/// `[REDACTED]`, and that serde writes the value back as it came.
fn check<T: std::fmt::Debug + Serialize + DeserializeOwned>(
    name: &str,
    wire: &Value,
    member: &str,
    secret: &str,
) {
    let value: T = serde_json::from_value(wire.clone()).unwrap();
    for text in renderings(&value) {
        assert!(
            !text.contains(secret),
            "{name} renders its {member}: {text}"
        );
        assert!(
            text.contains("[REDACTED]"),
            "{name}: no [REDACTED] in {text}"
        );
    }
    assert_eq!(
        serde_json::to_value(&value).unwrap()[member],
        Value::from(secret),
        "{name}: the wire form lost its {member}"
    );
}

#[test]
fn every_type_with_a_bearer_member_debug_prints_it_redacted_and_serde_keeps_it() {
    for (name, wire, member, secret) in cases() {
        match name {
            "AccessToken" => check::<AccessToken>(name, &wire, member, secret),
            "PendingAuthentication" => check::<PendingAuthentication>(name, &wire, member, secret),
            "SessionAuthorization" => check::<SessionAuthorization>(name, &wire, member, secret),
            "RedeemMagicLinkRequestContent" => {
                check::<RedeemMagicLinkRequestContent>(name, &wire, member, secret);
            }
            "Webhook" => check::<Webhook>(name, &wire, member, secret),
            "RegisterDeviceRequestContent" => {
                check::<RegisterDeviceRequestContent>(name, &wire, member, secret);
            }
            "CreatePushSubscriptionRequestContent" => {
                check::<CreatePushSubscriptionRequestContent>(name, &wire, member, secret);
            }
            other => panic!("no case for {other}"),
        }
    }
}

#[test]
fn a_bearer_member_keeps_its_value_and_equality() {
    let token: AccessToken = serde_json::from_value(access_token_wire()).unwrap();
    assert_eq!(token.token.as_ref().unwrap().expose(), ACCESS_TOKEN);
    let webhook: Webhook = serde_json::from_value(webhook_wire()).unwrap();
    assert_eq!(webhook.signing_secret.expose(), SIGNING);

    let device = RegisterDeviceRequestContent {
        token: PUSH.into(),
        platform: "apple".into(),
        ..Default::default()
    };
    assert_eq!(device.token.expose(), PUSH);
    assert_eq!(
        serde_json::to_value(&device).unwrap()["token"],
        Value::from(PUSH)
    );
    let same: RegisterDeviceRequestContent =
        serde_json::from_value(json!({"token": PUSH, "platform": "apple"})).unwrap();
    assert_eq!(device, same);
    let other: RegisterDeviceRequestContent =
        serde_json::from_value(json!({"token": "another-token", "platform": "apple"})).unwrap();
    assert_ne!(
        device, other,
        "two different tokens compare by value, not as [REDACTED]"
    );

    let subscription = CreatePushSubscriptionRequestContent {
        auth_key: AUTH_KEY.into(),
        ..Default::default()
    };
    assert_eq!(subscription.auth_key.expose(), AUTH_KEY);
    assert_eq!(
        serde_json::to_value(&subscription).unwrap()["auth_key"],
        Value::from(AUTH_KEY)
    );
}

#[test]
fn an_empty_or_absent_bearer_value_renders_as_itself() {
    let device: RegisterDeviceRequestContent =
        serde_json::from_value(json!({"token": "", "platform": "apple"})).unwrap();
    let text = format!("{device:?}");
    assert!(text.contains("token: \"\""), "{text}");
    assert!(!text.contains("[REDACTED]"), "{text}");

    let token: AccessToken = serde_json::from_value(json!({
        "id": "t1", "description": "CLI", "permission": "read", "created_at": "2026-12-11T00:00:00Z"
    }))
    .unwrap();
    let text = format!("{token:?}");
    assert!(text.contains("token: None"), "{text}");
}

/// Everything the SDK hands a hook, as a hook that logs it would render it.
#[derive(Default)]
struct Recording(Mutex<Vec<String>>);

impl Recording {
    fn push(&self, line: String) {
        self.0.lock().unwrap().push(line);
    }
}

fn chain(error: Option<&Error>) -> String {
    let mut text = String::new();
    let mut next: Option<&dyn std::error::Error> = error.map(|e| e as &dyn std::error::Error);
    while let Some(e) = next {
        let _ = write!(text, "{e} {e:?} ");
        next = e.source();
    }
    text
}

impl Hooks for Recording {
    fn on_operation_start(&self, op: &OperationInfo) -> OperationState {
        self.push(format!("{op:?}"));
        None
    }
    fn on_operation_end(
        &self,
        op: &OperationInfo,
        _state: OperationState,
        outcome: Result<(), &Error>,
        duration: Duration,
    ) {
        self.push(format!(
            "{op:?} {outcome:?} {duration:?} {}",
            chain(outcome.err())
        ));
    }
    fn on_request_start(&self, info: &RequestInfo) {
        self.push(format!("{info:?}"));
    }
    fn on_request_end(&self, info: &RequestInfo, result: &RequestResult<'_>) {
        self.push(format!("{info:?} {result:?} {}", chain(result.error)));
    }
    fn on_retry(&self, info: &RequestInfo, next: u32, cause: &Error) {
        self.push(format!("{info:?} {next} {}", chain(Some(cause))));
    }
}

#[tokio::test]
async fn hooks_never_carry_a_bearer_value_on_success_or_failure() {
    let server = MockServer::start().await;
    // Success: the push token goes out in the request body.
    Mock::given(method("POST"))
        .and(path("/999/devices"))
        .respond_with(ResponseTemplate::new(204))
        .mount(&server)
        .await;
    // Failure: a 422 whose body carries the auth key back.
    Mock::given(method("POST"))
        .and(path("/999/users/u1/push_subscriptions.json"))
        .respond_with(ResponseTemplate::new(422).set_body_json(json!({
            "error": "Validation failed",
            "push_subscription": {"auth_key": AUTH_KEY}
        })))
        .mount(&server)
        .await;
    // The code goes out; a session token comes back.
    Mock::given(method("POST"))
        .and(path("/session/magic_link.json"))
        .respond_with(
            ResponseTemplate::new(200).set_body_json(
                json!({"session_token": SESSION, "requires_signup_completion": false}),
            ),
        )
        .mount(&server)
        .await;
    Mock::given(method("POST"))
        .and(path("/session.json"))
        .respond_with(
            ResponseTemplate::new(201)
                .set_body_json(json!({"pending_authentication_token": PENDING})),
        )
        .mount(&server)
        .await;
    Mock::given(method("GET"))
        .and(path("/999/boards/b1/webhooks/w1"))
        .respond_with(ResponseTemplate::new(200).set_body_json(webhook_wire()))
        .mount(&server)
        .await;
    let recording = Arc::new(Recording::default());
    let client = builder(&server).hooks(recording.clone()).build().unwrap();
    let account = client.for_account("999").unwrap();

    account
        .devices()
        .register(&RegisterDeviceRequestContent {
            token: PUSH.into(),
            platform: "apple".into(),
            ..Default::default()
        })
        .await
        .unwrap();
    let rejected = account
        .users()
        .create_push_subscription(
            "u1",
            &CreatePushSubscriptionRequestContent {
                endpoint: "https://push.example.com/e".into(),
                auth_key: AUTH_KEY.into(),
                ..Default::default()
            },
        )
        .await
        .unwrap_err();
    assert_eq!(rejected.http_status(), Some(422));
    let session = client
        .sessions()
        .redeem_magic_link(&RedeemMagicLinkRequestContent { code: CODE.into() })
        .await
        .unwrap();
    assert_eq!(session.session_token.expose(), SESSION);
    let pending = client
        .sessions()
        .create(&CreateSessionRequestContent {
            email_address: "annie@example.com".into(),
        })
        .await
        .unwrap();
    assert_eq!(pending.pending_authentication_token.expose(), PENDING);
    let webhook = account.webhooks().get("b1", "w1").await.unwrap();
    assert_eq!(webhook.signing_secret.expose(), SIGNING);

    let lines = recording.0.lock().unwrap();
    assert!(lines.len() >= 15, "{lines:?}");
    for line in lines.iter() {
        for canary in CANARIES {
            assert!(!line.contains(canary), "a hook carries {canary}: {line}");
        }
    }
    let rejection = format!("{rejected} {rejected:?} {}", chain(Some(&rejected)));
    assert!(!rejection.contains(AUTH_KEY), "{rejection}");
}
