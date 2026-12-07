//! The typed values: open enums and instants.
//!
//! Every enum value `openapi.json` declares is driven from the document itself, so a value
//! added to the spec is covered here the moment the crate is regenerated, and a value that
//! decoded as `Unknown` (the failure a bare round-trip would hide, since `Unknown`
//! re-encodes as sent too) fails by name.

#![allow(clippy::unwrap_used, clippy::expect_used)]

use std::collections::BTreeSet;

use fizzy_sdk::DateTime;
use fizzy_sdk::models::{
    AccessTokenPermission, BoardInvolvement, BundleEmailFrequency, Card, CardStatus, ExportStatus,
    Notification, NotificationSettings, User, UserRole, WebhookDeliveryState,
};
use serde_json::{Value, json};

fn openapi() -> Value {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../openapi.json");
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

// openapi.json writes each open enum as anyOf [{type, enum: known}, {type}] so generators
// outside this repo admit a new value; the known values are the first branch's.
fn declared(openapi: &Value, schema: &str) -> Vec<String> {
    let any_of = &openapi["components"]["schemas"][schema]["anyOf"];
    assert_eq!(
        any_of[1],
        json!({"type": "string"}),
        "{schema}: second branch must admit any string"
    );
    any_of[0]["enum"]
        .as_array()
        .unwrap_or_else(|| panic!("{schema} declares no enum"))
        .iter()
        .map(|value| value.as_str().unwrap().to_string())
        .collect()
}

/// Every declared value of `$ty` decodes as a known variant, spells itself back, round-trips
/// through serde, and lands on a variant no other value shares; its default is no declared
/// value.
macro_rules! every_value_is_known {
    ($openapi:expr, $checked:expr, $($ty:ident),+ $(,)?) => {$(
        let values = declared($openapi, stringify!($ty));
        assert!(!values.is_empty(), "{} declares no values", stringify!($ty));
        let mut variants = BTreeSet::new();
        for value in &values {
            let decoded: $ty = serde_json::from_value(json!(value)).unwrap();
            assert!(
                !matches!(decoded, $ty::Unknown(_)),
                "{}: {value:?} decoded as Unknown",
                stringify!($ty)
            );
            assert_eq!(decoded, $ty::from(value.as_str()));
            assert_eq!(decoded, $ty::from(value.clone()));
            assert!(decoded.is_known(), "{}: {value:?} is not known", stringify!($ty));
            assert_eq!(decoded.as_str(), value);
            assert_eq!(decoded.to_string(), *value);
            assert_eq!(serde_json::to_value(&decoded).unwrap(), json!(value));
            assert!(
                variants.insert(format!("{decoded:?}")),
                "{}: {value:?} shares a variant with another value",
                stringify!($ty)
            );
        }
        assert_eq!(variants.len(), values.len());
        // The default is the empty unknown value, the `""` the string field defaulted to:
        // never a declared value sent as if the caller had chosen it.
        assert_eq!($ty::default(), $ty::Unknown(String::new()), "{}", stringify!($ty));
        assert_eq!(serde_json::to_value($ty::default()).unwrap(), json!(""));
        assert!(!$ty::default().is_known());
        assert!(!$ty::from(String::from("not-a-declared-value")).is_known());
        $checked.insert(stringify!($ty).to_string());
    )+};
}

#[test]
fn every_declared_enum_value_decodes_as_its_own_known_variant() {
    let openapi = openapi();
    let mut checked = BTreeSet::new();
    every_value_is_known!(
        &openapi,
        checked,
        AccessTokenPermission,
        BoardInvolvement,
        BundleEmailFrequency,
        CardStatus,
        ExportStatus,
        UserRole,
        WebhookDeliveryState,
    );
    // Every open enum in the document is covered: one added to the spec without a line here
    // fails rather than going unchecked.
    let in_spec: BTreeSet<String> = openapi["components"]["schemas"]
        .as_object()
        .unwrap()
        .iter()
        .filter(|(_, schema)| schema.get("x-fizzy-open-enum").is_some())
        .map(|(name, _)| name.clone())
        .collect();
    assert_eq!(in_spec, checked);
}

#[test]
fn known_values_with_separators_decode_as_their_cases() {
    assert_eq!(
        BoardInvolvement::from("access_only"),
        BoardInvolvement::AccessOnly
    );
    assert_eq!(
        BundleEmailFrequency::from("every_few_hours"),
        BundleEmailFrequency::EveryFewHours
    );
    assert_eq!(
        WebhookDeliveryState::from("in_progress"),
        WebhookDeliveryState::InProgress
    );
    assert_eq!(CardStatus::from("published"), CardStatus::Published);
    assert_eq!(UserRole::from("admin"), UserRole::Admin);
}

#[test]
fn an_unknown_value_decodes_and_re_encodes_as_sent() {
    for raw in ["archived", "Published", "published ", ""] {
        let decoded: CardStatus = serde_json::from_value(json!(raw)).unwrap();
        assert_eq!(decoded, CardStatus::Unknown(raw.to_string()), "{raw:?}");
        assert_eq!(decoded.as_str(), raw);
        assert_eq!(serde_json::to_value(&decoded).unwrap(), json!(raw));
    }
    let decoded: ExportStatus = serde_json::from_value(json!("expired")).unwrap();
    assert_eq!(decoded, ExportStatus::Unknown("expired".into()));
    assert_eq!(serde_json::to_string(&decoded).unwrap(), r#""expired""#);
    // Not a string at all is still a malformed body.
    assert!(serde_json::from_value::<ExportStatus>(json!(7)).is_err());
}

fn card(status: &str, role: &str) -> Value {
    json!({
        "id": "c1", "number": 7, "title": "Ship it", "status": status,
        "created_at": "2026-03-25T09:00:00.123+05:30",
        "last_active_at": "2026-03-25T15:11:04Z",
        "creator": {
            "id": "u1", "name": "Jason", "role": role, "active": true,
            "email_address": "jason@example.com", "created_at": "2026-01-01T00:00:00.000Z",
            "url": "https://fizzy.do/999/users/u1"
        }
    })
}

#[test]
fn an_unknown_value_decodes_inside_the_model_and_re_encodes_as_sent() {
    let decoded: Card = serde_json::from_value(card("archived", "guest"))
        .expect("a card with an unknown status and role decodes");
    assert_eq!(decoded.status, CardStatus::Unknown("archived".into()));
    assert_eq!(
        decoded.creator.as_ref().unwrap().role,
        UserRole::Unknown("guest".into())
    );
    let out = serde_json::to_value(&decoded).unwrap();
    assert_eq!(out["status"], json!("archived"));
    assert_eq!(out["creator"]["role"], json!("guest"));

    let known: Card = serde_json::from_value(card("published", "admin")).unwrap();
    assert_eq!(known.status, CardStatus::Published);
    assert_eq!(known.creator.unwrap().role, UserRole::Admin);

    let settings: NotificationSettings =
        serde_json::from_value(json!({"bundle_email_frequency": "monthly"})).unwrap();
    assert_eq!(
        settings.bundle_email_frequency,
        BundleEmailFrequency::Unknown("monthly".into())
    );
}

/// A required enum forgives `null` and absence the way the string it replaced did: both
/// read as the empty unknown value rather than failing the whole response.
#[test]
fn a_required_enum_sent_as_null_or_left_out_reads_as_the_empty_unknown_value() {
    let user: User = serde_json::from_value(json!({
        "id": "u1", "role": null, "created_at": "2026-01-01T00:00:00Z"
    }))
    .unwrap();
    assert_eq!(user.role, UserRole::Unknown(String::new()));
    let user: User =
        serde_json::from_value(json!({"id": "u1", "created_at": "2026-01-01T00:00:00Z"})).unwrap();
    assert_eq!(user.role, UserRole::default());
}

#[test]
fn an_owned_unknown_string_is_kept_without_a_copy() {
    let raw = String::from("superuser");
    let buffer = raw.as_ptr();
    let UserRole::Unknown(kept) = UserRole::from(raw) else {
        panic!("an undeclared value converted to a known variant");
    };
    assert_eq!(kept, "superuser");
    assert_eq!(kept.as_ptr(), buffer, "the unknown value was re-allocated");
    assert_eq!(UserRole::from(String::from("owner")), UserRole::Owner);
}

fn instant(raw: &str) -> DateTime {
    serde_json::from_value(json!(raw)).unwrap_or_else(|error| panic!("{raw:?}: {error}"))
}

#[test]
fn an_instant_decodes_with_or_without_a_fraction_and_with_z_or_an_offset() {
    let utc = instant("2022-10-28T08:23:58.169Z");
    assert_eq!(utc.as_millisecond(), 1_666_945_438_169);
    // The same moment with a numeric offset: the offset is applied, not dropped.
    assert_eq!(instant("2022-10-28T13:53:58.169+05:30"), utc);
    assert_eq!(
        instant("2022-10-28T08:23:58.169+05:30").as_millisecond(),
        1_666_945_438_169 - 19_800_000
    );
    let whole = instant("2022-11-22T17:56:27Z");
    assert_eq!(whole.as_millisecond(), 1_669_139_787_000);
    assert_eq!(instant("2022-11-22T12:56:27-05:00"), whole);
    // Re-encoding writes the moment in UTC, keeping the fraction it has.
    assert_eq!(
        serde_json::to_value(utc).unwrap(),
        json!("2022-10-28T08:23:58.169Z")
    );
    assert_eq!(
        serde_json::to_value(whole).unwrap(),
        json!("2022-11-22T17:56:27Z")
    );
    // A bare date, or a time with no offset, is not an instant.
    assert!(serde_json::from_value::<DateTime>(json!("2022-10-28")).is_err());
    assert!(serde_json::from_value::<DateTime>(json!("2022-10-28T08:23:58")).is_err());
}

#[test]
fn a_model_instant_re_encodes_as_the_same_moment_in_utc() {
    let decoded: Card = serde_json::from_value(card("published", "admin")).unwrap();
    let out = serde_json::to_value(&decoded).unwrap();
    assert_eq!(out["created_at"], json!("2026-03-25T03:30:00.123Z"));
    assert_eq!(out["last_active_at"], json!("2026-03-25T15:11:04Z"));
    assert_eq!(out["creator"]["created_at"], json!("2026-01-01T00:00:00Z"));
}

/// An optional instant reads `null` and absence as `None`, and a value as the moment it names.
#[test]
fn an_optional_instant_reads_null_and_absence_as_none() {
    let notification = |read_at: Option<Value>| -> Notification {
        let mut body = json!({"id": "n1", "read": false, "created_at": "2026-01-01T00:00:00Z"});
        if let Some(read_at) = read_at {
            body["read_at"] = read_at;
        }
        serde_json::from_value(body).unwrap()
    };
    assert_eq!(notification(None).read_at, None);
    assert_eq!(notification(Some(Value::Null)).read_at, None);
    assert_eq!(
        notification(Some(json!("2026-01-01T05:30:00.5+05:30"))).read_at,
        Some(instant("2026-01-01T00:00:00.5Z"))
    );
    let out = serde_json::to_value(notification(None)).unwrap();
    assert!(out.get("read_at").is_none());
    assert!(
        serde_json::from_value::<Notification>(json!({
            "id": "n1", "created_at": "2026-01-01T00:00:00Z", "read_at": "soon"
        }))
        .is_err()
    );
}

/// A malformed instant fails the response the way any body that does not read as the model
/// does: an API error carrying the status, through the generated service method.
#[cfg(feature = "reqwest")]
#[tokio::test]
async fn a_malformed_instant_fails_the_read() {
    use std::time::Duration;

    use fizzy_sdk::{Client, Config};
    use wiremock::matchers::{method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    let server = MockServer::start().await;
    let mut body = card("published", "admin");
    body["created_at"] = json!("yesterday");
    Mock::given(method("GET"))
        .and(path("/999/cards/7"))
        .respond_with(
            ResponseTemplate::new(200)
                .insert_header("x-request-id", "req-1")
                .set_body_json(body),
        )
        .expect(1)
        .mount(&server)
        .await;
    let client = Client::builder(Config::default().with_base_url(server.uri()))
        .access_token("test-token")
        .max_attempts(1)
        .max_jitter(Duration::ZERO)
        .build()
        .unwrap();
    let error = client
        .for_account("999")
        .unwrap()
        .cards()
        .get(7)
        .await
        .expect_err("a card whose created_at is not an instant must not decode");
    assert_eq!(error.code().as_str(), "api_error", "{error}");
    assert_eq!(error.http_status(), Some(200));
    assert_eq!(error.request_id(), Some("req-1"));
    assert!(error.to_string().contains("unexpected JSON"), "{error}");
    server.verify().await;
}
