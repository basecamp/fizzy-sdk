//! CreateDirectUpload's wire contract, from Rails' DirectUploadsController: the file's
//! fields go under `blob` (`params.expect(blob: [...])`), and the response carries
//! `signed_id`, `attachable_sgid` and the storage service's upload headers keyed by HTTP
//! header name, every one of which the PUT to storage must send.

#![cfg(feature = "reqwest")]
#![allow(clippy::unwrap_used, missing_docs)]

mod support;

use fizzy_sdk::models::{CreateDirectUploadRequestContent, DirectUploadBlob, StringMap};
use fizzy_sdk::{Error, ErrorCode};
use serde_json::json;
use wiremock::matchers::{body_json, method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

use support::account;

fn blob() -> CreateDirectUploadRequestContent {
    CreateDirectUploadRequestContent {
        blob: DirectUploadBlob {
            filename: "a.png".into(),
            content_type: "image/png".into(),
            byte_size: 3,
            checksum: "rL0Y20zC+Fzt72VPzMSk2A==".into(),
        },
    }
}

#[tokio::test]
async fn create_direct_upload_sends_the_file_under_blob_and_keeps_every_upload_header() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/rails/active_storage/direct_uploads"))
        .and(body_json(json!({"blob": {
            "filename": "a.png",
            "content_type": "image/png",
            "byte_size": 3,
            "checksum": "rL0Y20zC+Fzt72VPzMSk2A==",
        }})))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"id":"blob-1","key":"k1","filename":"a.png","content_type":"image/png","byte_size":3,"checksum":"rL0Y20zC+Fzt72VPzMSk2A==","direct_upload":{"url":"https://storage.example.com/upload","headers":{"Content-Type":"image/png","Content-MD5":"rL0Y20zC+Fzt72VPzMSk2A==","Content-Disposition":"inline; filename=\"a.png\"","x-amz-meta-custom_key":"v1"}},"signed_id":"signed-123","attachable_sgid":"sgid-456"})))
        .expect(1)
        .mount(&server)
        .await;

    let upload = account(&server)
        .uploads()
        .create_direct_upload(&blob())
        .await
        .unwrap();

    assert_eq!(upload.signed_id, "signed-123");
    assert_eq!(upload.attachable_sgid, "sgid-456");
    let headers: StringMap = [
        ("Content-Type", "image/png"),
        ("Content-MD5", "rL0Y20zC+Fzt72VPzMSk2A=="),
        ("Content-Disposition", "inline; filename=\"a.png\""),
        ("x-amz-meta-custom_key", "v1"),
    ]
    .into_iter()
    .map(|(name, value)| (name.to_string(), value.to_string()))
    .collect();
    assert_eq!(upload.direct_upload.headers, headers);
    server.verify().await;
}

#[tokio::test]
async fn create_direct_upload_reports_a_validation_error() {
    let server = MockServer::start().await;
    Mock::given(method("POST"))
        .and(path("/999/rails/active_storage/direct_uploads"))
        .respond_with(
            ResponseTemplate::new(422).set_body_json(json!({"error": "Validation failed"})),
        )
        .mount(&server)
        .await;

    let error: Error = account(&server)
        .uploads()
        .create_direct_upload(&blob())
        .await
        .unwrap_err();
    assert_eq!(error.code(), ErrorCode::Validation);
}
