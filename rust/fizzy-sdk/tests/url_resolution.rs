//! Every case in conformance/vectors/url-resolution.json, read at run time
//! (spec/url-resolution.md, Conformance).

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, clippy::expect_used, missing_docs)]

use fizzy_sdk::{Client, Config, ErrorCode, ParamValue, ResolvedUrl};
use serde_json::Value;

const VECTORS: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../conformance/vectors/url-resolution.json"
);

/// The outcome, account id and resource a case's expectation names, in one comparable shape.
#[derive(Debug, PartialEq)]
struct Seen {
    outcome: String,
    account_id: Option<String>,
    kind: Option<String>,
    operation: Option<String>,
    params: Vec<(String, Value)>,
    anchor: Option<String>,
}

fn seen(resolved: &ResolvedUrl) -> Seen {
    let mut s = Seen {
        outcome: String::new(),
        account_id: None,
        kind: None,
        operation: None,
        params: Vec::new(),
        anchor: None,
    };
    match resolved {
        ResolvedUrl::Resource(r) => {
            s.outcome = "resource".into();
            s.account_id = Some(r.account_id.clone());
            s.kind = Some(r.kind.as_str().into());
            s.operation = Some(r.operation.into());
            // An integer label must come back as an integer, an id label as a string.
            s.params = r
                .params
                .iter()
                .map(|p| {
                    let value = match &p.value {
                        ParamValue::Int32(n) => Value::from(*n),
                        // Every integer label today is int32, as the generated reads
                        // take it; an i64 here would not reach them.
                        ParamValue::Int64(n) => Value::from(format!("int64 {n}")),
                        ParamValue::Id(id) => Value::from(id.as_str()),
                    };
                    (p.name.to_owned(), value)
                })
                .collect();
            s.anchor.clone_from(&r.anchor);
        }
        ResolvedUrl::OtherAccount { account_id } => {
            s.outcome = "other_account".into();
            s.account_id = Some(account_id.clone());
        }
        ResolvedUrl::Unrecognized { account_id } => {
            s.outcome = "unrecognized".into();
            s.account_id.clone_from(account_id);
        }
        ResolvedUrl::Foreign => s.outcome = "foreign".into(),
        ResolvedUrl::Invalid => s.outcome = "invalid".into(),
    }
    s
}

fn expected(expect: &Value) -> Seen {
    let text = |key: &str| expect.get(key).and_then(Value::as_str).map(str::to_owned);
    Seen {
        outcome: text("outcome").unwrap(),
        account_id: text("account_id"),
        kind: text("kind"),
        operation: text("operation"),
        params: expect
            .get("params")
            .and_then(Value::as_array)
            .map(|pairs| {
                pairs
                    .iter()
                    .map(|pair| (pair[0].as_str().unwrap().to_owned(), pair[1].clone()))
                    .collect()
            })
            .unwrap_or_default(),
        anchor: text("anchor"),
    }
}

#[test]
fn every_url_resolution_vector() {
    let raw = std::fs::read_to_string(VECTORS).expect("read the vectors file");
    let vectors: Value = serde_json::from_str(&raw).unwrap();
    let defaults = &vectors["defaults"];
    let cases = vectors["cases"].as_array().unwrap();
    assert!(!cases.is_empty(), "the vectors file has no cases");

    let mut failures = Vec::new();
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let field = |key: &str| {
            case.get(key)
                .or_else(|| defaults.get(key))
                .and_then(Value::as_str)
                .unwrap()
        };
        let origins: Vec<&str> = case
            .get("origins")
            .and_then(Value::as_array)
            .map(|o| o.iter().map(|v| v.as_str().unwrap()).collect())
            .unwrap_or_default();
        let account = Client::builder(Config::default().with_base_url(field("base_url")))
            .access_token("test")
            .build()
            .unwrap()
            .for_account(field("account_id"))
            .unwrap();
        let got = account.resolve_url(case["url"].as_str().unwrap(), &origins);
        let want = expected(&case["expect"]);

        let failure = if want.outcome == "origins_error" {
            match &got {
                Err(error) if error.code() == ErrorCode::Usage => None,
                other => Some(format!("want a usage error, got {other:?}")),
            }
        } else {
            match &got {
                Ok(resolved) if seen(resolved) == want => None,
                Ok(resolved) => Some(format!("got {:?}, want {want:?}", seen(resolved))),
                Err(error) => Some(format!("unexpected error {error}")),
            }
        };
        if let Some(failure) = failure {
            failures.push(format!("{name}: {failure}"));
        }
    }
    assert!(
        failures.is_empty(),
        "{} of {} cases failed:\n{}",
        failures.len(),
        cases.len(),
        failures.join("\n")
    );
    eprintln!("{} url-resolution cases passed", cases.len());
}
