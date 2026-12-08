//! An upload's tracing never renders the signed storage URL: every span and event across a
//! refused PUT and a failed one, captured whole.

#![cfg(all(feature = "reqwest", feature = "tracing"))]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use std::fmt::{Debug, Write as _};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::RequestOptions;
use fizzy_sdk::uploads::{UploadOptions, UploadSource};
use serde_json::json;
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Metadata, Subscriber};
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::{ACCOUNT, builder};

const SECRET: &str = "SECRETSIG";
const STORAGE: &str = "/storage/blob-key";

/// Every span and event, rendered: names, targets and each field's debug form.
#[derive(Default, Clone)]
struct Capture {
    lines: Arc<Mutex<Vec<String>>>,
    next: Arc<AtomicU64>,
}

struct Fields(String);

impl Visit for Fields {
    fn record_debug(&mut self, field: &Field, value: &dyn Debug) {
        let _ = write!(self.0, " {}={value:?}", field.name());
    }
}

impl Capture {
    fn push(&self, line: String) {
        self.lines.lock().unwrap().push(line);
    }

    fn lines(&self) -> Vec<String> {
        self.lines.lock().unwrap().clone()
    }
}

impl Subscriber for Capture {
    fn enabled(&self, _: &Metadata<'_>) -> bool {
        true
    }

    fn new_span(&self, span: &Attributes<'_>) -> Id {
        let mut fields = Fields(format!(
            "span {} {}",
            span.metadata().target(),
            span.metadata().name()
        ));
        span.record(&mut fields);
        self.push(fields.0);
        Id::from_u64(self.next.fetch_add(1, Ordering::SeqCst) + 1)
    }

    fn record(&self, _: &Id, values: &Record<'_>) {
        let mut fields = Fields("record".to_string());
        values.record(&mut fields);
        self.push(fields.0);
    }

    fn record_follows_from(&self, _: &Id, _: &Id) {}

    fn event(&self, event: &Event<'_>) {
        let mut fields = Fields(format!("event {}", event.metadata().target()));
        event.record(&mut fields);
        self.push(fields.0);
    }

    fn enter(&self, _: &Id) {}

    fn exit(&self, _: &Id) {}
}

/// A storage client whose failures quote the URL they failed on.
struct Leaky;

#[async_trait]
impl fizzy_sdk::HttpClient for Leaky {
    async fn send(
        &self,
        request: fizzy_sdk::http::Request<Bytes>,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        Err(fizzy_sdk::Error::network(std::io::Error::other(format!(
            "reset at {}",
            request.uri()
        ))))
    }

    async fn send_stream(
        &self,
        request: fizzy_sdk::http::Request<fizzy_sdk::http::Body>,
        _: &RequestOptions,
    ) -> Result<fizzy_sdk::http::Response<fizzy_sdk::http::Body>, fizzy_sdk::Error> {
        Err(fizzy_sdk::Error::network(std::io::Error::other(format!(
            "reset at {}",
            request.uri()
        ))))
    }
}

#[tokio::test]
async fn no_span_or_event_renders_the_signed_url() {
    let capture = Capture::default();
    let _guard = tracing::subscriber::set_default(capture.clone());

    for leaky in [false, true] {
        let server = MockServer::start().await;
        let url = format!("{}{STORAGE}?X-Amz-Signature={SECRET}", server.uri());
        Mock::given(method("POST"))
            .and(path("/999/rails/active_storage/direct_uploads"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "signed_id": "signed-123",
                "attachable_sgid": "sgid-456",
                "direct_upload": {"url": url, "headers": {"Content-Type": "image/png"}},
            })))
            .mount(&server)
            .await;
        Mock::given(method("PUT"))
            .and(path(STORAGE))
            .respond_with(
                ResponseTemplate::new(503).set_body_string(format!("<Error>{url}</Error>")),
            )
            .mount(&server)
            .await;
        let builder = builder(&server).max_attempts(2);
        let builder = if leaky {
            builder.storage_http_client(Leaky)
        } else {
            builder
        };
        let error = builder
            .build()
            .unwrap()
            .for_account(ACCOUNT)
            .unwrap()
            .uploads()
            .upload(
                UploadSource::bytes("abc"),
                UploadOptions::new().filename("a.png"),
            )
            .await
            .unwrap_err();
        assert!(!format!("{error:?}").contains(SECRET));
    }

    let lines = capture.lines();
    assert!(
        lines.iter().any(|line| line.contains("CreateDirectUpload")),
        "the capture saw the create: {lines:#?}"
    );
    for line in &lines {
        assert!(!line.contains(SECRET), "{line}");
        assert!(!line.contains(STORAGE), "{line}");
    }
}
