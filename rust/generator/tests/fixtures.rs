//! The generator against small models with known answers. A drift check only proves the
//! checked-in code matches the generator; these prove the generator is right about the
//! shapes that matter — sensitive fields, recursion, required-vs-optional, array query
//! parameters, the account split, retry and pagination facts — and that it refuses what it
//! should. Set `UPDATE_FIXTURES=1` to rewrite the expected output after a deliberate change.

#![allow(clippy::unwrap_used, missing_docs)]

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use fizzy_sdk_generator::model::{FieldType, Model, ResourceTypes, Shape};
use fizzy_sdk_generator::naming::Naming;
use fizzy_sdk_generator::{format, render_inputs, write_all};

/// One scratch directory per generation, so parallel tests never share one.
static RUNS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

fn fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name)
}

/// The generator's output for a fixture, formatted the way the checked-in code is.
fn generate(name: &str) -> BTreeMap<PathBuf, String> {
    let dir = fixture(name);
    let files = render_inputs(
        &dir.join("openapi.json"),
        &dir.join("behavior-model.json"),
        &dir.join("names.toml"),
    )
    .unwrap();
    let run = RUNS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let scratch = std::env::temp_dir().join(format!(
        "fizzy-sdk-generator-fixture-{name}-{}-{run}",
        std::process::id()
    ));
    let paths = write_all(&scratch, &files).unwrap();
    format(&paths).unwrap();
    let formatted = files
        .keys()
        .map(|relative| {
            (
                relative.clone(),
                fs::read_to_string(scratch.join(relative)).unwrap(),
            )
        })
        .collect();
    let _ = fs::remove_dir_all(&scratch);
    formatted
}

fn list(root: &Path, directory: &Path, into: &mut Vec<PathBuf>) {
    for entry in fs::read_dir(directory).into_iter().flatten().flatten() {
        let path = entry.path();
        if path.is_dir() {
            list(root, &path, into);
        } else {
            into.push(path.strip_prefix(root).unwrap().to_path_buf());
        }
    }
}

#[test]
fn the_mini_model_renders_as_expected() {
    let files = generate("mini");
    let expected_dir = fixture("mini").join("expected");
    if std::env::var_os("UPDATE_FIXTURES").is_some() {
        let _ = fs::remove_dir_all(&expected_dir);
        write_all(&expected_dir, &files).unwrap();
        return;
    }
    let mut mismatched = Vec::new();
    for (relative, content) in &files {
        let expected = fs::read_to_string(expected_dir.join(relative)).unwrap_or_default();
        if &expected != content {
            mismatched.push(relative.display().to_string());
        }
    }
    let mut existing = Vec::new();
    list(&expected_dir, &expected_dir, &mut existing);
    for relative in existing {
        if !files.contains_key(&relative) {
            mismatched.push(format!("{} (no longer generated)", relative.display()));
        }
    }
    assert!(
        mismatched.is_empty(),
        "generated output differs from tests/fixtures/mini/expected for:\n  {}\nrun with UPDATE_FIXTURES=1 after checking the diff is intended",
        mismatched.join("\n  ")
    );
}

#[test]
fn the_mini_model_says_what_it_should() {
    let files = generate("mini");
    let types = &files[Path::new("src/generated/types.rs")];
    let routes = &files[Path::new("src/generated/routes.rs")];
    let widgets = &files[Path::new("src/generated/services/widgets.rs")];
    let sessions = &files[Path::new("src/generated/services/sessions.rs")];
    let accessors = &files[Path::new("src/generated/accessors.rs")];
    let redaction = &files[Path::new("src/generated/redaction.rs")];

    // Sensitive strings from both spellings; a recursive field boxed; a keyword escaped; a
    // required timestamp without a default; a request type open to construction and a
    // response type closed.
    assert!(types.contains("pub email_address: SensitiveString,"));
    assert!(types.contains("pub owner_name: Option<SensitiveString>,"));
    // A bearer member that omits `redact` is sensitive all the same.
    assert!(types.contains("pub push_token: Option<SensitiveString>,"));
    assert!(types.contains("pub parent: Option<::std::boxed::Box<Widget>>,"));
    assert!(types.contains("pub r#type: Option<String>,"));
    assert!(types.contains("pub created_at: DateTime,"));
    // Only `format: date-time` makes an instant: a request's unformatted `*_at` stays the
    // string the caller wrote.
    assert!(types.contains("pub sent_at: Option<String>,"));
    assert_eq!(types.matches(": DateTime,").count(), 1);
    // The anyOf-wrapped open enum: a variant per value (a leading digit gains a `V`), the
    // open case, and serde through the raw string. A required one forgives `null` the way
    // the string it replaced did; a list of them is a list of the enum.
    assert!(types.contains("#[non_exhaustive]\npub enum WidgetState {"));
    assert!(types.contains("    Active,\n"));
    assert!(types.contains("    InProgress,\n"));
    assert!(types.contains("    V2faPending,\n"));
    assert!(types.contains("    Unknown(String),\n}"));
    assert!(types.contains("WidgetState::InProgress => \"in_progress\","));
    assert!(types.contains("\"in_progress\" => WidgetState::InProgress,"));
    assert!(types.contains("_ => WidgetState::Unknown(value),"));
    assert!(types.contains("Self::Unknown(String::new())"));
    assert!(types.contains("pub fn is_known(&self) -> bool"));
    assert!(types.contains("impl<'de> Deserialize<'de> for WidgetState {"));
    assert!(types.contains(
        "    #[serde(\n        default,\n        deserialize_with = \"crate::types::null_as_default::deserialize\"\n    )]\n    pub state: WidgetState,"
    ));
    assert!(types.contains("pub past_states: Option<Vec<WidgetState>>,"));
    assert!(!types.contains("anyOf"));
    assert!(types.contains("pub extra: Option<BTreeMap<String, String>>,"));
    assert!(types.contains("#[non_exhaustive]\npub struct Widget {"));
    assert!(!types.contains("#[non_exhaustive]\npub struct CreateSessionRequestContent {"));
    assert!(types.contains("pub type ListWidgetsResponseContent = Vec<Widget>;"));

    // Routes carry the account split, the retry budget and the page parameter.
    assert!(routes.contains("retry: None,"));
    assert!(routes.contains("retry_on: &[429, 500, 503],"));
    assert!(routes.contains("pagination: Pagination::Link { page_param: \"page\" },"));
    assert!(routes.contains("account_scoped: true,"));
    assert!(routes.contains("kind: ParamKind::Int32"));

    // Services: array and scalar query parameters, typed path parameters, resolved response
    // types, and the accessor split.
    assert!(widgets.contains("pub tag_ids: Option<Vec<String>>,"));
    assert!(
        widgets.contains("operation.query_all_optional(\"tag_ids[]\", params.tag_ids.as_deref());")
    );
    assert!(widgets.contains(
        "pub async fn get(&self, widget_number: i32, expand: bool) -> Result<Widget, Error>"
    ));
    assert!(widgets.contains("Result<Page<Vec<Widget>>, Error>"));

    // A Link-paginated read gets a single-page sibling: the walking method's arguments plus
    // a continuation, the same first request, sent through `read_page`.
    assert!(widgets.contains("pub async fn list_page("));
    assert!(widgets.contains("continuation: Option<&str>,"));
    assert!(widgets.contains("self.scope.client().read_page(operation, continuation).await"));
    // The walk's required query parameter stays required on the walk and is optional on
    // the sibling, where one left out is noted for the first page to refuse; path
    // parameters are not touched (`get` keeps `widget_number: i32` below).
    assert!(widgets.contains("pub async fn list(\n        &self,\n        q: &str,\n"));
    assert!(widgets.contains("operation.query(\"q\", q);"));
    assert!(widgets.contains(
        "pub async fn list_page(\n        &self,\n        q: Option<&str>,\n        params: &ListWidgetsParams,\n        continuation: Option<&str>,\n"
    ));
    assert!(widgets.contains(
        "operation.query_optional(\"q\", q.as_ref());\n        if q.is_none() {\n            operation.missing_query(\"q\");\n        }"
    ));
    assert_eq!(widgets.matches("operation.missing_query(").count(), 1);
    assert!(widgets.contains("Unlike [`Self::list`], this takes `q` as optional"));
    assert!(widgets.contains(
        "or whose\n    /// path is not the one this call's account and path parameters build"
    ));
    assert_eq!(
        widgets.matches("pub async fn ").count(),
        widgets.matches("pub async fn list_page(").count() + 4,
        "one sibling, for the one Link-paginated read"
    );
    assert!(widgets.contains("pub async fn close(&self, widget_number: i32) -> Result<(), Error>"));

    // `x-fizzy-no-content-success`: the result is optional, decoded through `send_optional`,
    // and the doc says when it is absent. Only that operation: every other JSON answer is
    // still decoded through `send` into its plain type.
    assert!(widgets.contains(
        "pub async fn update(\n        &self,\n        widget_number: i32,\n        body: &UpdateWidgetRequestContent,\n    ) -> Result<Option<Widget>, Error> {"
    ));
    assert!(widgets.contains(
        "/// Returns no widget (`None`) when the update hides the widget from the caller: Fizzy answers 204 with no body then."
    ));
    assert_eq!(widgets.matches("send_optional(operation)").count(), 1);
    assert_eq!(widgets.matches("Option<Widget>").count(), 1);
    assert!(widgets.contains("self.scope.client().send(operation).await"));
    assert!(!routes.contains("Returns no widget"));
    let widget_tests = &files[Path::new("tests/generated_calls/widgets.rs")];
    assert!(widget_tests.contains("assert_eq!(answer, Some(expected));"));
    assert!(widget_tests.contains("async fn update_no_content() {"));
    assert!(widget_tests.contains(".respond_with(ResponseTemplate::new(204))"));
    assert!(widget_tests.contains("assert_eq!(answer, None);"));
    assert!(sessions.contains("body: &CreateSessionRequestContent,"));
    assert!(
        accessors
            .contains("impl Client {\n    /// The `Sessions` operations that need no account.")
    );
    assert!(accessors.contains(
        "impl AccountClient {\n    /// The `Widgets` operations, scoped to this account."
    ));
    assert!(!accessors[..accessors.find("impl AccountClient").unwrap()].contains("widgets"));

    // Every sensitive field, whichever spelling marked it, is in the redaction table.
    assert!(redaction.contains("(\"CreateSessionRequestContent\", &[\"$.email_address\"]),"));
    assert!(redaction.contains("\"$.owner_name\""));
    assert!(redaction.contains("\"$.push_token\""));
}

fn build(openapi: &str, behavior: &str, names: &str) -> Result<Model, String> {
    let openapi = serde_json::from_str(openapi).unwrap();
    let behavior = serde_json::from_str(behavior).unwrap();
    Model::build(
        &openapi,
        &behavior,
        &Naming::parse(names).unwrap(),
        &ResourceTypes::parse(names).unwrap(),
    )
}

const WIDGET_GET: &str = r##"{
  "info": {"version": "1"},
  "paths": {"/{accountId}/widgets/{id}": {"get": {"operationId": "GetWidget",
    "parameters": [{"name": "accountId", "in": "path", "schema": {"type": "string"}}, {"name": "id", "in": "path", "schema": {"type": "string"}}],
    "responses": {"200": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Widget"}}}}}}}},
  "components": {"schemas": {"Widget": {"type": "object", "properties": {"id": {"type": "string"}}}}}
}"##;
const WIDGET_BEHAVIOR: &str = r#"{"operations": {"GetWidget": {"retry": {"max": 1}}}}"#;
const WIDGET_NAMES: &str = "service_suffixes = [{ suffix = \"Widget\", service = \"widgets\" }]\n[resource_types]\nwidgets = \"widget\"\n";

#[test]
fn an_operation_no_rule_covers_fails_generation() {
    let error = build(
        WIDGET_GET,
        WIDGET_BEHAVIOR,
        "[resource_types]\nwidgets = \"widget\"\n",
    )
    .err()
    .unwrap();
    assert!(
        error.contains("cannot derive a service for GetWidget"),
        "{error}"
    );
}

#[test]
fn a_service_without_a_resource_type_fails_generation() {
    let error = build(
        WIDGET_GET,
        WIDGET_BEHAVIOR,
        "service_suffixes = [{ suffix = \"Widget\", service = \"widgets\" }]\n",
    )
    .err()
    .unwrap();
    assert!(error.contains("widgets has no resource type"), "{error}");
}

#[test]
fn an_operation_missing_from_the_behavior_model_fails_generation() {
    let error = build(WIDGET_GET, r#"{"operations": {}}"#, WIDGET_NAMES)
        .err()
        .unwrap();
    assert!(
        error.contains("GetWidget is missing from behavior-model.json"),
        "{error}"
    );
}

#[test]
fn a_redaction_entry_the_generator_does_not_treat_as_sensitive_fails_generation() {
    let behavior = r#"{"operations": {"GetWidget": {"retry": {"max": 1}}}, "redaction": {"Widget": [{"path": "$.id"}]}}"#;
    let error = build(WIDGET_GET, behavior, WIDGET_NAMES).err().unwrap();
    assert!(error.contains("redaction names Widget $.id"), "{error}");
}

#[test]
fn two_operations_landing_on_one_method_fail_generation() {
    let openapi = WIDGET_GET.replace(
        r#""/{accountId}/widgets/{id}": {"get""#,
        r##""/{accountId}/widgets/{id}.json": {"get": {"operationId": "GetWidgetJson", "parameters": [{"name": "accountId", "in": "path", "schema": {"type": "string"}}, {"name": "id", "in": "path", "schema": {"type": "string"}}], "responses": {"200": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Widget"}}}}}}}, "/{accountId}/widgets/{id}": {"get""##,
    );
    let behavior = r#"{"operations": {"GetWidget": {"retry": {"max": 1}}, "GetWidgetJson": {"retry": {"max": 1}}}}"#;
    let names = "service_suffixes = [{ suffix = \"WidgetJson\", service = \"widgets\" }, { suffix = \"Widget\", service = \"widgets\" }]\n[operation_methods]\nGetWidgetJson = \"get\"\n[resource_types]\nwidgets = \"widget\"\n";
    let error = build(&openapi, behavior, names).err().unwrap();
    assert!(error.contains("both become widgets::get"), "{error}");
}

const PAGED_BEHAVIOR: &str = r#"{"operations": {"GetWidget": {"retry": {"max": 1}}, "ListWidgets": {"retry": {"max": 1}, "pagination": {"style": "link", "page_param": "page"}}}}"#;

/// `WIDGET_GET` plus a Link-paginated `ListWidgets`, listed before or after `GetWidget`.
fn with_paged_list(list_first: bool) -> String {
    let mut openapi: serde_json::Value = serde_json::from_str(WIDGET_GET).unwrap();
    let get = openapi["paths"].as_object().unwrap().clone();
    let list = serde_json::json!({"/{accountId}/widgets.json": {"get": {"operationId": "ListWidgets",
        "parameters": [{"name": "accountId", "in": "path", "schema": {"type": "string"}}],
        "responses": {"200": {"content": {"application/json": {"schema": {"type": "array", "items": {"$ref": "#/components/schemas/Widget"}}}}}}}}});
    let list = list.as_object().unwrap().clone();
    let mut paths = serde_json::Map::new();
    let (first, second) = if list_first { (list, get) } else { (get, list) };
    paths.extend(first);
    paths.extend(second);
    openapi["paths"] = serde_json::Value::Object(paths);
    openapi.to_string()
}

/// A Link-paginated read's page sibling is named after its walking method with `_page`
/// appended. One that would take another method's name is refused rather than emitted
/// beside it, which would not compile, or in place of it, which would drop an operation;
/// and refused whichever of the two the spec lists first.
#[test]
fn a_page_sibling_taking_another_methods_name_fails_generation() {
    let names = "service_suffixes = [{ suffix = \"Widgets\", service = \"widgets\" }, { suffix = \"Widget\", service = \"widgets\" }]\n[operation_methods]\nGetWidget = \"list_page\"\nListWidgets = \"list\"\n[resource_types]\nwidgets = \"widget\"\n";
    for list_first in [true, false] {
        let error = build(&with_paged_list(list_first), PAGED_BEHAVIOR, names)
            .err()
            .unwrap();
        assert!(
            error.contains("ListWidgets's page sibling widgets::list_page collides with GetWidget"),
            "{error}"
        );
    }
    let fine = names.replace("\"list_page\"", "\"get\"");
    assert!(build(&with_paged_list(true), PAGED_BEHAVIOR, &fine).is_ok());
}

/// `x-fizzy-no-content-success` without a `when` has nothing to document and is refused;
/// on an operation that answers no body, or a paginated read, it has nothing to make
/// optional and is refused too.
#[test]
fn a_malformed_no_content_success_fails_generation() {
    let with = |extension: &str| {
        WIDGET_GET.replace(
            r#""operationId": "GetWidget","#,
            &format!(r#""operationId": "GetWidget", "x-fizzy-no-content-success": {extension},"#),
        )
    };
    assert!(
        build(
            &with(r#"{"when": "it is gone"}"#),
            WIDGET_BEHAVIOR,
            WIDGET_NAMES
        )
        .is_ok()
    );
    for extension in ["{}", r#"{"when": ""}"#, r#"{"when": 1}"#, "true"] {
        let error = build(&with(extension), WIDGET_BEHAVIOR, WIDGET_NAMES)
            .err()
            .unwrap();
        assert!(
            error.contains("GetWidget: x-fizzy-no-content-success without a `when`"),
            "{extension}: {error}"
        );
    }
    let empty = with(r#"{"when": "it is gone"}"#).replace(
        r##"{"200": {"content": {"application/json": {"schema": {"$ref": "#/components/schemas/Widget"}}}}}"##,
        r#"{"204": {"description": "gone"}}"#,
    );
    let error = build(&empty, WIDGET_BEHAVIOR, WIDGET_NAMES).err().unwrap();
    assert!(error.contains("answers no body already"), "{error}");
    let mut listed: serde_json::Value =
        serde_json::from_str(&with(r#"{"when": "it is gone"}"#)).unwrap();
    listed["components"]["schemas"]["GetWidgetResponseContent"] = serde_json::json!(
        {"type": "array", "items": {"$ref": "#/components/schemas/Widget"}}
    );
    for item in listed["paths"].as_object_mut().unwrap().values_mut() {
        item["get"]["responses"]["200"]["content"]["application/json"]["schema"]["$ref"] =
            serde_json::json!("#/components/schemas/GetWidgetResponseContent");
    }
    let error = build(&listed.to_string(), WIDGET_BEHAVIOR, WIDGET_NAMES)
        .err()
        .unwrap();
    assert!(
        error.contains("GetWidget: x-fizzy-no-content-success on a list"),
        "{error}"
    );
    let paged = with_paged_list(true).replace(
        r#""operationId":"ListWidgets","#,
        r#""operationId":"ListWidgets","x-fizzy-no-content-success":{"when":"it is gone"},"#,
    );
    assert_ne!(paged, with_paged_list(true));
    let names = "service_suffixes = [{ suffix = \"Widgets\", service = \"widgets\" }, { suffix = \"Widget\", service = \"widgets\" }]\n[resource_types]\nwidgets = \"widget\"\n";
    assert!(build(&with_paged_list(true), PAGED_BEHAVIOR, names).is_ok());
    let error = build(&paged, PAGED_BEHAVIOR, names).err().unwrap();
    assert!(
        error.contains("ListWidgets: x-fizzy-no-content-success on a paginated read"),
        "{error}"
    );
}

#[test]
fn an_unsupported_query_serialization_fails_generation() {
    let openapi = WIDGET_GET.replace(
        r#"{"name": "id", "in": "path", "schema": {"type": "string"}}"#,
        r#"{"name": "id", "in": "path", "schema": {"type": "string"}}, {"name": "ids", "in": "query", "explode": false, "schema": {"type": "array", "items": {"type": "string"}}}"#,
    );
    let error = build(&openapi, WIDGET_BEHAVIOR, WIDGET_NAMES)
        .err()
        .unwrap();
    assert!(
        error.contains("only form/explode array serialization is supported"),
        "{error}"
    );
}

#[test]
fn a_keyword_method_name_fails_generation() {
    let openapi = WIDGET_GET.replace("GetWidget", "MoveWidget");
    let behavior = WIDGET_BEHAVIOR.replace("GetWidget", "MoveWidget");
    let error = build(&openapi, &behavior, WIDGET_NAMES).err().unwrap();
    assert!(error.contains("MoveWidget becomes `move`"), "{error}");
}

/// `WIDGET_GET` with `Widget.id` replaced by the property given.
fn widget_with(property: &str) -> String {
    let openapi = WIDGET_GET.replace(r#""id": {"type": "string"}"#, property);
    assert_ne!(openapi, WIDGET_GET);
    openapi
}

#[test]
fn a_calendar_date_is_refused_until_it_has_a_rust_type() {
    let error = build(
        &widget_with(r#""due_on": {"type": "string", "format": "date"}"#),
        WIDGET_BEHAVIOR,
        WIDGET_NAMES,
    )
    .err()
    .unwrap();
    assert!(
        error.contains(
            "Widget.due_on: format: date has no Rust mapping yet; port basecamp-sdk's CalendarDate"
        ),
        "{error}"
    );
}

#[test]
fn a_date_or_instant_is_refused_until_it_has_a_rust_type() {
    let error = build(
        &widget_with(r#""starts": {"type": "string", "x-fizzy-date-or-date-time": true}"#),
        WIDGET_BEHAVIOR,
        WIDGET_NAMES,
    )
    .err()
    .unwrap();
    assert!(
        error.contains("Widget.starts: x-fizzy-date-or-date-time has no Rust mapping yet"),
        "{error}"
    );
}

/// A query parameter or a request member is refused as surely as a model field: the
/// document is walked whole before anything is built.
#[test]
fn an_unmapped_format_is_found_anywhere_in_the_document() {
    let doc: serde_json::Value = serde_json::json!({
        "paths": {"/cards.json": {"get": {"parameters": [
            {"name": "since", "in": "query", "schema": {"type": "string", "format": "date"}}
        ]}}},
        "components": {"schemas": {"CreateThingRequestContent": {"properties": {
            "due": {"type": "string", "x-fizzy-date-or-date-time": true},
            "at": {"type": "string", "format": "date-time"}
        }}}}
    });
    let mut problems = Vec::new();
    fizzy_sdk_generator::model::unmapped_wire_formats(&doc, "", &mut problems);
    assert_eq!(problems.len(), 2, "{problems:?}");
    assert!(
        problems[0].starts_with(
            "components.schemas.CreateThingRequestContent.properties.due: x-fizzy-date-or-date-time"
        ),
        "{}",
        problems[0]
    );
    assert!(
        problems[1].starts_with(
            "paths./cards.json.get.parameters[0].schema: format: date has no Rust mapping"
        ),
        "{}",
        problems[1]
    );
    assert!(fizzy_sdk_generator::model::refuse_unmapped_wire_formats(&doc).is_err());
}

#[test]
fn an_instant_is_read_from_the_format_alone() {
    let model = build(
        &widget_with(
            r#""seen": {"type": "string", "format": "date-time"}, "updated_at": {"type": "string"}"#,
        ),
        WIDGET_BEHAVIOR,
        WIDGET_NAMES,
    )
    .unwrap();
    let Some(fizzy_sdk_generator::model::Schema {
        shape: Shape::Struct(widget),
        ..
    }) = model.schema("Widget")
    else {
        panic!("Widget is not a struct");
    };
    let kind = |name: &str| {
        &widget
            .fields
            .iter()
            .find(|field| field.wire_name == name)
            .unwrap()
            .kind
    };
    assert_eq!(kind("seen"), &FieldType::DateTime);
    assert_eq!(kind("updated_at"), &FieldType::String);
}

/// The open-enum collapse runs inside `Model::build`, so a malformed wrapper fails here too.
#[test]
fn a_malformed_open_enum_fails_generation() {
    let openapi = WIDGET_GET.replace(
        r#""components": {"schemas": {"#,
        r#""components": {"schemas": {"Bad": {"anyOf": [{"type": "string", "enum": ["a"]}, {"type": "integer"}], "x-fizzy-open-enum": true}, "#,
    );
    let error = build(&openapi, WIDGET_BEHAVIOR, WIDGET_NAMES)
        .err()
        .unwrap();
    assert!(
        error.contains("Bad: x-fizzy-open-enum wrapper must be"),
        "{error}"
    );
}

#[test]
fn an_enum_not_marked_open_fails_generation() {
    let openapi = WIDGET_GET.replace(
        r#""components": {"schemas": {"#,
        r#""components": {"schemas": {"Closed": {"type": "string", "enum": ["a"]}, "#,
    );
    let error = build(&openapi, WIDGET_BEHAVIOR, WIDGET_NAMES)
        .err()
        .unwrap();
    assert!(
        error.contains("Closed: an enum without x-fizzy-open-enum: true"),
        "{error}"
    );
    let error = build(
        &widget_with(r#""kind": {"type": "string", "enum": ["a"]}"#),
        WIDGET_BEHAVIOR,
        WIDGET_NAMES,
    )
    .err()
    .unwrap();
    assert!(error.contains("Widget.kind: an inline enum"), "{error}");
}

#[test]
fn enum_values_that_share_a_variant_fail_generation() {
    for (values, expected) in [
        (r#"["in_progress", "InProgress"]"#, "both become InProgress"),
        (r#"["unknown"]"#, "becomes Unknown"),
        (r#"["::"]"#, "has no Rust variant name"),
    ] {
        let openapi = WIDGET_GET.replace(
            r#""components": {"schemas": {"#,
            &format!(
                r#""components": {{"schemas": {{"State": {{"anyOf": [{{"type": "string", "enum": {values}}}, {{"type": "string"}}], "x-fizzy-open-enum": true}}, "#
            ),
        );
        let error = build(&openapi, WIDGET_BEHAVIOR, WIDGET_NAMES)
            .err()
            .unwrap();
        assert!(error.contains(expected), "{values}: {error}");
    }
}
