use std::time::Duration;

use axum::http::HeaderMap;
use serde_json::Value;
use url::Url;

use crate::fixtures::{Assertion, TestCase};
use crate::operations::{Outcome, SdkError, code_of, request_id_of, status_of};
use crate::server::RequestRecord;

/// One case after it ran: what the SDK answered and what the mock server saw.
pub struct Run<'a> {
    pub case: &'a TestCase,
    pub outcome: &'a Result<Outcome, SdkError>,
    /// What the API origin saw. `requestCount` and every request assertion read this alone.
    pub recorded: &'a [RequestRecord],
    /// What the mock server's second origin — the one `{{foreignOrigin}}` names — saw, for
    /// `foreignRequestCount`.
    pub foreign_origin: &'a [RequestRecord],
    /// Requests the transport refused because they were bound anywhere but the mock server's
    /// two origins. Always a failure: no case asks the SDK to go anywhere else.
    pub refused_requests: usize,
    /// Follow-on requests for a page other than the one the previous `Link` named. Always
    /// a failure, whatever the SDK made of the answer.
    pub wrong_pages: usize,
    /// The base URL the client was configured with: the mock server's, whose origin a
    /// `responseMeta` expectation writes as `{origin}`.
    pub base_url: &'a str,
}

/// Every assertion in the case, in order; the first failure is the case's failure. An
/// assertion type the runner does not know is a failure too: a case is never passed by
/// being ignored.
pub fn check_all(run: &Run) -> Result<(), String> {
    if run.refused_requests > 0 {
        return Err(format!(
            "[origin] the SDK sent {} request(s) to an origin other than the mock server's",
            run.refused_requests
        ));
    }
    if run.wrong_pages > 0 {
        return Err(format!(
            "[pagination] the SDK asked for a page other than the one the Link named, {} time(s)",
            run.wrong_pages
        ));
    }
    check_request_methods(run)?;
    for assertion in &run.case.assertions {
        check(run, assertion).map_err(|message| format!("[{}] {message}", assertion.kind))?;
    }
    Ok(())
}

fn check(run: &Run, assertion: &Assertion) -> Result<(), String> {
    match assertion.kind.as_str() {
        "requestCount" => check_request_count(run, assertion),
        "delayBetweenRequests" => check_delay_between_requests(run, assertion),
        "statusCode" => check_status_code(run, assertion),
        "noError" => check_no_error(run),
        "errorCode" => check_error_code(run, assertion),
        "errorField" => check_error_field(run, assertion),
        "headerPresent" => check_header_present(run, assertion),
        "requestMethod" => check_request_method(run, assertion),
        "errorMessageAbsent" => check_error_message_absent(run, assertion),
        "headerValue" => check_header_value(run, assertion),
        "requestPath" => check_request_path(run, assertion),
        "urlOrigin" => check_url_origin(run, assertion),
        "responseMeta" => check_response_meta(run, assertion),
        "responseBody" => check_response_body(run, assertion),
        "errorMessage" => check_error_message(run, assertion),
        "headerInjected" => check_header_injected(run, assertion),
        "headerAbsent" => check_header_absent(run.recorded, assertion),
        "requestScheme" => check_request_scheme(run, assertion),
        "requestBodyField" => check_request_body_field(run, assertion),
        "requestQueryParam" => check_request_query_param(run, assertion),
        "foreignRequestCount" => check_foreign_request_count(run.foreign_origin.len(), assertion),
        "requestHeaderSame" => check_request_header_same(run.recorded, assertion),
        kind => Err(format!("unknown assertion type {kind:?}")),
    }
}

/// Every request the server saw — the first, a retry, a next page — must use the method
/// the case names; a paginated case follows its links with GET. An upload's requests after
/// its create are its storage PUTs, which `requestMethod` reads by index. A case with
/// `priorCalls` is left to its own `requestMethod` assertions, which index the whole run,
/// and a create's one `GetMyIdentity` probe (README, "Idempotency keys") is a GET of its
/// own.
fn check_request_methods(run: &Run) -> Result<(), String> {
    if !run.case.prior_calls.is_empty() {
        return Ok(());
    }
    let expected = if run.case.method.is_empty() {
        "GET"
    } else {
        run.case.method.as_str()
    };
    let checked = if run.case.operation == "UploadsUpload" {
        &run.recorded[..run.recorded.len().min(1)]
    } else {
        run.recorded
    };
    let probe = |record: &&RequestRecord| {
        run.case.operation != "GetMyIdentity"
            && record.method == "GET"
            && record.path == "/my/identity.json"
    };
    match checked
        .iter()
        .filter(|record| !probe(record))
        .find(|record| record.method != expected)
    {
        Some(record) => Err(format!(
            "[requestMethod] expected every request to be {expected}, got {} for {}",
            record.method, record.path
        )),
        None => Ok(()),
    }
}

fn check_request_count(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_int(assertion)?;
    let actual = i64::try_from(run.recorded.len()).unwrap_or(i64::MAX);
    if actual == expected {
        Ok(())
    } else {
        Err(format!("expected {expected} requests, got {actual}"))
    }
}

/// How many requests the foreign origin received: exactly `expected`, or with no
/// `expected`, at most `max`. A bound that is not an integer, or no bound at all, is a
/// fixture error rather than a pass.
fn check_foreign_request_count(actual: usize, assertion: &Assertion) -> Result<(), String> {
    let actual = i64::try_from(actual).unwrap_or(i64::MAX);
    if !assertion.expected.is_null() {
        let expected = expected_int(assertion)?;
        return if actual == expected {
            Ok(())
        } else {
            Err(format!(
                "expected {expected} requests to the foreign origin, got {actual}"
            ))
        };
    }
    let max = assertion
        .max
        .as_ref()
        .ok_or("needs an integer expected or max")?;
    let max = max
        .as_i64()
        .ok_or_else(|| format!("max must be an integer, got {}", display(max)))?;
    if actual <= max {
        Ok(())
    } else {
        Err(format!(
            "expected at most {max} requests to the foreign origin, got {actual}"
        ))
    }
}

/// Every interval between consecutive requests, not only the first: a retry loop that
/// backs off once and then hammers would pass a first-interval check. An interval runs from
/// the moment the previous answer was sent, so a delay the mock added is not credited to
/// the SDK's backoff.
fn check_delay_between_requests(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let minimum = if assertion.min > 0 {
        assertion.min
    } else {
        expected_int(assertion)?
    };
    let minimum = Duration::from_millis(u64::try_from(minimum).unwrap_or_default());
    if run.recorded.len() < 2 {
        return Err(format!(
            "need at least 2 requests to measure a delay, got {}",
            run.recorded.len()
        ));
    }
    for (index, pair) in run.recorded.windows(2).enumerate() {
        let delay = pair[1].time.saturating_duration_since(pair[0].served_at);
        if delay < minimum {
            return Err(format!(
                "delay between request {} and {} was {delay:?}, expected >= {minimum:?}",
                index + 1,
                index + 2
            ));
        }
    }
    Ok(())
}

/// The status the case is about. A failure has to carry it on the error itself — reading
/// it off the server instead would pass a case where the SDK dropped the status. Only a
/// success has no error to read it from, and there the response's status is the answer.
fn check_status_code(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_int(assertion)?;
    let actual = match run.outcome {
        Ok(Outcome::Response { status, .. }) if *status >= 400 => {
            return Err(format!(
                "the SDK answered success for a {status} response; a non-2xx status is an error"
            ));
        }
        Ok(Outcome::Response { status, .. }) => i64::from(*status),
        Ok(Outcome::Items(_) | Outcome::Page { .. }) => {
            return Err(format!(
                "expected status {expected}, but a paginated fetch has no single response"
            ));
        }
        Ok(Outcome::Decoded(_) | Outcome::Absent) => {
            return Err(format!(
                "expected status {expected}, but a typed read answers only its decoded result"
            ));
        }
        Ok(Outcome::Client) => {
            return Err(format!(
                "expected status {expected}, but no request was made"
            ));
        }
        Err(error) => match status_of(error) {
            Some(status) => i64::from(status),
            None => {
                return Err(format!(
                    "expected status {expected}, but the SDK error carries no HTTP status: {error}"
                ));
            }
        },
    };
    if actual == expected {
        Ok(())
    } else {
        Err(format!("expected status {expected}, got {actual}"))
    }
}

fn check_no_error(run: &Run) -> Result<(), String> {
    match run.outcome {
        Ok(_) => Ok(()),
        Err(error) => Err(format!("expected no error, got: {error}")),
    }
}

fn check_error_code(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    match run.outcome {
        Ok(_) => Err(format!("expected error code {expected:?}, got no error")),
        Err(error) if code_of(error) == expected => Ok(()),
        Err(error) => Err(format!(
            "expected error code {expected:?}, got {:?}",
            code_of(error)
        )),
    }
}

fn check_error_field(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let Err(error) = run.outcome else {
        return Err(format!(
            "expected an error to read {:?} from, got no error",
            assertion.path
        ));
    };
    match assertion.path.as_str() {
        "requestId" => {
            let expected = expected_string(assertion)?;
            let actual = request_id_of(error).unwrap_or_default();
            if actual == expected {
                Ok(())
            } else {
                Err(format!("expected requestId {expected:?}, got {actual:?}"))
            }
        }
        "httpStatus" => {
            let expected = expected_int(assertion)?;
            let actual = status_of(error).map(i64::from).unwrap_or_default();
            if actual == expected {
                Ok(())
            } else {
                Err(format!("expected httpStatus {expected}, got {actual}"))
            }
        }
        "retryable" => {
            let expected = assertion.expected.as_bool().ok_or_else(|| {
                format!("expected a boolean, got {}", display(&assertion.expected))
            })?;
            let actual = error.is_retryable();
            if actual == expected {
                Ok(())
            } else {
                Err(format!("expected retryable {expected}, got {actual}"))
            }
        }
        // The error's own message, exactly: errorMessage only checks containment.
        "message" => {
            let expected = expected_string(assertion)?;
            let actual = error.message();
            if actual == expected {
                Ok(())
            } else {
                Err(format!("expected message {expected:?}, got {actual:?}"))
            }
        }
        // The Idempotency-Key the failed create sent, exactly as it went out.
        "idempotencyKey" => {
            let expected = expected_string(assertion)?;
            match error.idempotency_key() {
                Some(actual) if actual == expected => Ok(()),
                actual => Err(format!(
                    "expected idempotencyKey {expected:?}, got {actual:?}"
                )),
            }
        }
        field => Err(format!("unknown error field {field:?}")),
    }
}

/// The method of the request at `index` (the first when absent).
fn check_request_method(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    let record = indexed_request(run, assertion)?;
    if record.method.eq_ignore_ascii_case(expected) {
        Ok(())
    } else {
        Err(format!(
            "request {} expected method {expected}, got {}",
            assertion.index.unwrap_or(0),
            record.method
        ))
    }
}

/// The error's every rendering (its message, hint and debug form) never contains
/// `expected`: a signed URL's query, say. Success is a failure: there is nothing to read.
fn check_error_message_absent(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    if expected.is_empty() {
        return Err("errorMessageAbsent needs a non-empty expected".to_string());
    }
    let error =
        run.outcome.as_ref().err().ok_or_else(|| {
            "expected an error whose message lacks a value, got success".to_string()
        })?;
    let mut renderings = vec![error.to_string(), format!("{error:?}")];
    let mut cause = std::error::Error::source(error);
    while let Some(next) = cause {
        renderings.push(next.to_string());
        cause = next.source();
    }
    match renderings.iter().find(|text| text.contains(expected)) {
        Some(_) => Err(format!(
            "the error renders {expected:?}, which it must not (message len={})",
            error.to_string().len()
        )),
        None => Ok(()),
    }
}

/// A header on the request at `index` (the last when absent).
fn check_header_present(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let record = indexed_or_last(run, assertion)?;
    if header(&record.headers, &assertion.path).is_empty() {
        Err(format!("header {:?} not present", assertion.path))
    } else {
        Ok(())
    }
}

/// A header's value on the request at `index` (the last when absent).
fn check_header_value(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    let record = indexed_or_last(run, assertion)?;
    let actual = header(&record.headers, &assertion.path);
    if actual == expected {
        Ok(())
    } else {
        Err(format!(
            "header {:?} expected {expected:?}, got mismatch (len={})",
            assertion.path,
            actual.len()
        ))
    }
}

/// The path of the request at `index` (the first when absent), matched exactly. Fizzy
/// serves some routes with `.json` and some without, and the fixtures spell each one the
/// way the API takes it.
fn check_request_path(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    let index = assertion.index.unwrap_or(0);
    let record = run.recorded.get(index).ok_or_else(|| {
        format!(
            "expected a request at index {index}, got {} request(s)",
            run.recorded.len()
        )
    })?;
    if record.path == expected {
        Ok(())
    } else {
        Err(format!("expected {expected:?}, got {:?}", record.path))
    }
}

/// A cross-origin `Link` must be refused as a usage error before any request goes out
/// to it; the mock server serving a foreign link is the fixture's sanity check.
fn check_url_origin(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    if expected != "rejected" {
        return Err(format!(
            "unsupported expected value {expected:?} (only \"rejected\" is supported)"
        ));
    }
    let link = run
        .case
        .mock_responses
        .iter()
        .rev()
        .find_map(|mock| {
            mock.headers
                .iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("link"))
                .map(|(_, value)| value.clone())
        })
        .ok_or_else(|| "no Link header in the mock responses to reject".to_string())?;
    let target = next_link(&link).ok_or_else(|| format!("no next URL in Link header {link:?}"))?;
    let configured = Url::parse(run.case.link_origin())
        .map_err(|error| format!("bad configured origin: {error}"))?;
    let next = configured
        .join(&target)
        .map_err(|error| format!("Link target {target:?} does not resolve: {error}"))?;
    if same_origin(&next, &configured) {
        return Err(format!(
            "fixture Link {target} resolves to the configured origin {}; nothing to reject",
            run.case.link_origin()
        ));
    }
    let pages = run.case.mock_responses.len();
    if run.recorded.len() != pages {
        return Err(format!(
            "expected the {pages} mocked page(s) to be fetched before the Link was refused, got {} requests",
            run.recorded.len()
        ));
    }
    match run.outcome {
        Err(error) if code_of(error) == "usage" => Ok(()),
        Err(error) => Err(format!(
            "expected the cross-origin Link to be refused as a usage error, got {:?}: {error}",
            code_of(error)
        )),
        Ok(_) => Err("expected the cross-origin Link to be rejected, got success".to_string()),
    }
}

fn check_response_meta(run: &Run, assertion: &Assertion) -> Result<(), String> {
    if let Ok(Outcome::Page { meta, .. }) = run.outcome {
        return check_page_meta(run, meta, assertion);
    }
    let Ok(Outcome::Response { headers, .. }) = run.outcome else {
        return Err(format!(
            "expected a response to read responseMeta.{} from",
            assertion.path
        ));
    };
    match assertion.path.as_str() {
        "nextPage" => {
            let expected = expected_string(assertion)?;
            let actual = header(headers, "link");
            match next_link(actual) {
                Some(next) if next == expected => Ok(()),
                Some(next) => Err(format!("expected next page {expected:?}, got {next:?}")),
                None => Err("Link header has no next URL".to_string()),
            }
        }
        "totalCount" => {
            let expected = expected_int(assertion)?;
            match header(headers, "x-total-count").parse::<i64>() {
                Ok(actual) if actual == expected => Ok(()),
                Ok(actual) => Err(format!("expected X-Total-Count {expected}, got {actual}")),
                Err(_) => Err("X-Total-Count header not present".to_string()),
            }
        }
        path => Err(format!("unknown responseMeta path {path:?}")),
    }
}

/// What a page read reported, against the expectation with `{origin}` standing for the
/// configured base URL's origin. `null` compares as null.
fn check_page_meta(
    run: &Run,
    meta: &std::collections::BTreeMap<String, Value>,
    assertion: &Assertion,
) -> Result<(), String> {
    let actual = meta
        .get(&assertion.path)
        .ok_or_else(|| format!("unknown responseMeta path {:?}", assertion.path))?;
    let expected = match &assertion.expected {
        Value::String(text) => {
            let origin = Url::parse(run.base_url)
                .map_err(|error| format!("bad base URL {:?}: {error}", run.base_url))?
                .origin()
                .ascii_serialization();
            Value::String(text.replace("{origin}", &origin))
        }
        other => other.clone(),
    };
    if values_match(&expected, actual) {
        Ok(())
    } else {
        Err(format!(
            "expected {} {}, got {}",
            assertion.path,
            display(&expected),
            display(actual)
        ))
    }
}

/// With a `path`, that field of the decoded result. With none, the whole result, and an
/// `expected` of `null` asks that the SDK returned no value at all (`Option::None`), which
/// only [`Outcome::Absent`] is: a decoded `null` or an empty body read raw does not pass it.
fn check_response_body(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let outcome = match run.outcome {
        Err(error) => return Err(format!("expected a response body, got: {error}")),
        Ok(outcome) => outcome,
    };
    if assertion.path.is_empty() && assertion.expected.is_null() {
        return match outcome {
            Outcome::Absent => Ok(()),
            Outcome::Decoded(value) => Err(format!(
                "expected the SDK to return no value, got {}",
                display(value)
            )),
            _ => Err(
                "expected the SDK to return no value, but this dispatch cannot return one or none"
                    .to_string(),
            ),
        };
    }
    if matches!(outcome, Outcome::Absent) {
        return Err(format!(
            "expected {}{} = {}, but the SDK returned no value",
            "body",
            if assertion.path.is_empty() {
                String::new()
            } else {
                format!(".{}", assertion.path)
            },
            display(&assertion.expected)
        ));
    }
    let body = outcome
        .body()
        .ok_or_else(|| "no response body captured".to_string())?;
    let actual = lookup(body, &assertion.path)
        .ok_or_else(|| format!("field {:?} not present in the response", assertion.path))?;
    if values_match(&assertion.expected, actual) || same_instant(&assertion.expected, actual) {
        Ok(())
    } else {
        Err(format!(
            "expected {}.{} = {}, got {}",
            "body",
            assertion.path,
            display(&assertion.expected),
            display(actual)
        ))
    }
}

fn check_error_message(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    match run.outcome {
        Ok(_) => Err(format!(
            "expected an error containing {expected:?}, got no error"
        )),
        Err(error) if error.to_string().contains(expected) => Ok(()),
        Err(error) => Err(format!(
            "expected message containing {expected:?}, got {:?}",
            error.to_string()
        )),
    }
}

/// A header the SDK adds on its own: present on the first request, and equal to the
/// expected value when the assertion names one.
fn check_header_injected(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let index = assertion.index.unwrap_or(0);
    let record = run.recorded.get(index).ok_or_else(|| {
        format!(
            "expected a request at index {index}, got {} request(s)",
            run.recorded.len()
        )
    })?;
    let actual = header(&record.headers, &assertion.path);
    match assertion.expected.as_str() {
        _ if actual.is_empty() => Err(format!("header {:?} not injected", assertion.path)),
        Some(expected) if actual != expected => Err(format!(
            "header {:?} expected {expected:?}, got {actual:?}",
            assertion.path
        )),
        _ => Ok(()),
    }
}

/// A header the request at `index` (the first when absent) did not carry, its name matched
/// in any case. A request that was never sent fails it: absence is only shown on one that
/// went out.
fn check_header_absent(recorded: &[RequestRecord], assertion: &Assertion) -> Result<(), String> {
    if assertion.path.trim().is_empty() {
        return Err("headerAbsent needs a header name in path".to_string());
    }
    let index = assertion.index.unwrap_or(0);
    let record = recorded.get(index).ok_or_else(|| {
        format!(
            "expected a request at index {index}, got {} request(s)",
            recorded.len()
        )
    })?;
    match record.headers.get_all(assertion.path.trim()).iter().next() {
        None => Ok(()),
        Some(value) => Err(format!(
            "header {:?} expected absent on request {index}, got {value:?}",
            assertion.path
        )),
    }
}

/// Whether one header carries equal values on two requests, as `expected` says: the header
/// must be on each exactly once, so a value the SDK minted is pinned across its attempts
/// (or shown fresh on the next call).
fn check_request_header_same(
    recorded: &[RequestRecord],
    assertion: &Assertion,
) -> Result<(), String> {
    let name = assertion.path.trim();
    if name.is_empty() {
        return Err("requestHeaderSame needs a header name in path".to_string());
    }
    let expected = assertion
        .expected
        .as_bool()
        .ok_or_else(|| format!("expected a boolean, got {}", display(&assertion.expected)))?;
    let (Some(index), Some(other)) = (assertion.index, assertion.other_index) else {
        return Err("requestHeaderSame needs index and otherIndex".to_string());
    };
    let value = |index: usize| -> Result<&axum::http::HeaderValue, String> {
        let record = recorded.get(index).ok_or_else(|| {
            format!(
                "expected a request at index {index}, got {} request(s)",
                recorded.len()
            )
        })?;
        let mut values = record.headers.get_all(name).iter();
        match (values.next(), values.next()) {
            (Some(value), None) => Ok(value),
            (None, _) => Err(format!("header {name:?} absent on request {index}")),
            (Some(_), Some(_)) => Err(format!("header {name:?} sent twice on request {index}")),
        }
    };
    let same = value(index)? == value(other)?;
    if same == expected {
        Ok(())
    } else if expected {
        Err(format!(
            "header {name:?} differs between requests {index} and {other}"
        ))
    } else {
        Err(format!(
            "header {name:?} is the same on requests {index} and {other}"
        ))
    }
}

/// The scheme of the origin the case configured, which is where the request logically
/// went; the loopback mock only ever speaks plain HTTP, so the server's own scheme would
/// fail every honest `https` assertion.
fn check_request_scheme(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    first_request(run)?;
    let actual = Url::parse(run.case.link_origin())
        .map(|url| url.scheme().to_string())
        .map_err(|error| format!("bad configured origin: {error}"))?;
    if actual == expected {
        Ok(())
    } else {
        Err(format!("expected scheme {expected:?}, got {actual:?}"))
    }
}

/// A top-level field of the JSON body of the request at `index`. Without one, the last
/// request whose raw body is non-empty (an upload's create, before a bodyless resend or
/// PUT answer); when none has a body, the last request, which then fails to parse. With a
/// `value`, the field holds exactly that JSON (`false` is `false`, not absent, `null`
/// or `true`).
fn check_request_body_field(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let expected = expected_string(assertion)?;
    let record = match assertion.index {
        Some(_) => indexed_request(run, assertion)?,
        None => match run
            .recorded
            .iter()
            .rev()
            .find(|record| !record.body.is_empty())
        {
            Some(record) => record,
            None => run.recorded.last().ok_or_else(no_requests)?,
        },
    };
    let body: Value = serde_json::from_slice(&record.body)
        .map_err(|error| format!("could not parse the request body: {error}"))?;
    let Some(fields) = body.as_object() else {
        return Err("request body is not a JSON object".to_string());
    };
    match (fields.get(expected), &assertion.value) {
        (None, _) => Err(format!(
            "field {expected:?} not found in request body (keys: {:?})",
            fields.keys().collect::<Vec<_>>()
        )),
        (Some(_), None) => Ok(()),
        (Some(actual), Some(value)) if values_match(value, actual) => Ok(()),
        (Some(actual), Some(value)) => {
            Err(format!("field {expected:?} expected {value}, got {actual}"))
        }
    }
}

/// The query of the request at `index` (the first when absent, so a retry cannot stand in
/// for the request under test). An array expectation wants every repeated value, in order.
fn check_request_query_param(run: &Run, assertion: &Assertion) -> Result<(), String> {
    let index = assertion.index.unwrap_or(0);
    let record = run.recorded.get(index).ok_or_else(|| {
        format!(
            "expected a request at index {index}, got {} request(s)",
            run.recorded.len()
        )
    })?;
    let actual: Vec<&str> = record
        .query
        .iter()
        .filter(|(name, _)| *name == assertion.path)
        .map(|(_, value)| value.as_str())
        .collect();
    if let Some(items) = assertion.expected.as_array() {
        let expected: Vec<String> = items.iter().map(display).collect();
        if actual == expected {
            Ok(())
        } else {
            Err(format!(
                "param {:?} expected {expected:?}, got {actual:?}",
                assertion.path
            ))
        }
    } else {
        let expected = display(&assertion.expected);
        match actual.first() {
            Some(value) if *value == expected => Ok(()),
            Some(value) => Err(format!(
                "param {:?} expected {expected:?}, got {value:?}",
                assertion.path
            )),
            None => Err(format!(
                "param {:?} expected {expected:?}, got no value",
                assertion.path
            )),
        }
    }
}

fn first_request<'a>(run: &Run<'a>) -> Result<&'a RequestRecord, String> {
    run.recorded.first().ok_or_else(no_requests)
}

/// The request at the assertion's `index`, the last when it names none: main's reading for
/// `headerValue`, `headerPresent` and `requestBodyField`, so a retry's last attempt is the
/// one an un-indexed assertion holds to.
fn indexed_or_last<'a>(run: &Run<'a>, assertion: &Assertion) -> Result<&'a RequestRecord, String> {
    match assertion.index {
        Some(_) => indexed_request(run, assertion),
        None => run.recorded.last().ok_or_else(no_requests),
    }
}

/// The request at the assertion's `index`, the first when it names none.
fn indexed_request<'a>(run: &Run<'a>, assertion: &Assertion) -> Result<&'a RequestRecord, String> {
    let index = assertion.index.unwrap_or(0);
    run.recorded.get(index).ok_or_else(|| {
        format!(
            "expected a request at index {index}, got {} request(s)",
            run.recorded.len()
        )
    })
}

fn no_requests() -> String {
    "no requests recorded".to_string()
}

fn header<'a>(headers: &'a HeaderMap, name: &str) -> &'a str {
    headers
        .get(name)
        .and_then(|value| value.to_str().ok())
        .unwrap_or_default()
}

/// The `rel="next"` target of a `Link` header, read by the runner's own parser so the
/// oracle does not share the SDK's mistakes: a header with several links, or `rel` sets
/// like `"prev next"`, must yield the next one whatever the SDK picks. Targets are found by
/// their angle brackets, so a comma inside one does not split it.
pub fn next_link(header: &str) -> Option<String> {
    let mut rest = header;
    while let Some((_, after)) = rest.split_once('<') {
        let (target, tail) = after.split_once('>')?;
        let params_end = tail
            .find(",<")
            .or_else(|| tail.find(", <"))
            .unwrap_or(tail.len());
        let params = &tail[..params_end];
        let is_next = params.split(';').any(|param| {
            let param = param.trim();
            param
                .strip_prefix("rel=")
                .map(|value| value.trim_matches(['"', '\'']))
                .is_some_and(|value| {
                    value
                        .split_whitespace()
                        .any(|rel| rel.eq_ignore_ascii_case("next"))
                })
        });
        if is_next {
            return Some(target.to_string());
        }
        rest = &tail[params_end..];
    }
    None
}

fn same_origin(a: &Url, b: &Url) -> bool {
    a.scheme().eq_ignore_ascii_case(b.scheme())
        && a.host_str()
            .unwrap_or_default()
            .eq_ignore_ascii_case(b.host_str().unwrap_or_default())
        && a.port_or_known_default() == b.port_or_known_default()
}

fn expected_int(assertion: &Assertion) -> Result<i64, String> {
    assertion
        .expected
        .as_i64()
        .ok_or_else(|| format!("expected an integer, got {}", display(&assertion.expected)))
}

fn expected_string(assertion: &Assertion) -> Result<&str, String> {
    assertion
        .expected
        .as_str()
        .ok_or_else(|| format!("expected a string, got {}", display(&assertion.expected)))
}

/// Walks a decoded JSON value by a dot-separated path, reading integer segments as array
/// indexes. An empty path is the value itself.
fn lookup<'a>(value: &'a Value, path: &str) -> Option<&'a Value> {
    if path.is_empty() {
        return Some(value);
    }
    path.split('.')
        .try_fold(value, |current, segment| match current {
            Value::Object(fields) => fields.get(segment),
            Value::Array(items) => items.get(segment.parse::<usize>().ok()?),
            _ => None,
        })
}

/// Structural JSON equality, with one allowance: two numbers compare by value, so `1` and
/// `1.0` agree. A string never equals a number, `null` or an array, so a response that
/// changed type is caught rather than coerced.
fn values_match(expected: &Value, actual: &Value) -> bool {
    match (expected, actual) {
        (Value::Number(expected), Value::Number(actual)) => {
            if expected.is_f64() || actual.is_f64() {
                expected.as_f64() == actual.as_f64()
            } else {
                expected.as_i64() == actual.as_i64() && expected.as_u64() == actual.as_u64()
            }
        }
        (Value::Object(expected), Value::Object(actual)) => {
            expected.len() == actual.len()
                && expected.iter().all(|(key, value)| {
                    actual
                        .get(key)
                        .is_some_and(|other| values_match(value, other))
                })
        }
        (Value::Array(expected), Value::Array(actual)) => {
            expected.len() == actual.len()
                && expected
                    .iter()
                    .zip(actual)
                    .all(|(value, other)| values_match(value, other))
        }
        _ => expected == actual,
    }
}

/// Two strings that both read as RFC 3339 instants agree when they name the same moment, so
/// a fixture pins a time without making one SDK's rendering the contract:
/// `2026-03-25T09:00:00.123+05:30` and `2026-03-25T03:30:00.123Z` agree. Only for
/// `responseBody`, where the SDK re-encodes what it decoded; a dropped offset or fraction
/// names another moment and still fails.
fn same_instant(expected: &Value, actual: &Value) -> bool {
    use fizzy_sdk::jiff::Timestamp;
    match (expected, actual) {
        (Value::String(expected), Value::String(actual)) => matches!(
            (expected.parse::<Timestamp>(), actual.parse::<Timestamp>()),
            (Ok(expected), Ok(actual)) if expected == actual
        ),
        _ => false,
    }
}

fn display(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn next_link_reads_the_next_relation_only() {
        let link = "<https://fizzy.do/999/boards.json?page=1>; rel=\"prev\", </999/boards.json?page=2>; rel=\"next\"";
        assert_eq!(next_link(link).as_deref(), Some("/999/boards.json?page=2"));
        assert_eq!(next_link("<https://x/y>; rel=\"prev\""), None);
        assert_eq!(
            next_link("<https://x/a,b>; rel=\"prev next\"").as_deref(),
            Some("https://x/a,b")
        );
        assert_eq!(next_link(""), None);
    }

    #[test]
    fn lookup_walks_objects_and_arrays() {
        let body = json!({"boards": [{"id": "b1"}, {"id": "b2"}]});
        assert_eq!(lookup(&body, "boards.1.id"), Some(&json!("b2")));
        assert_eq!(lookup(&body, "boards.9.id"), None);
        assert_eq!(lookup(&body, "boards.x"), None);
    }

    #[test]
    fn values_match_is_structural() {
        assert!(values_match(&json!(1), &json!(1)));
        assert!(values_match(&json!(1), &json!(1.0)));
        assert!(values_match(
            &json!({"a": [1, "b"]}),
            &json!({"a": [1.0, "b"]})
        ));
        assert!(!values_match(&json!("1"), &json!(1)));
        assert!(!values_match(&json!("null"), &json!(null)));
        assert!(!values_match(&json!("[1]"), &json!([1])));
        assert!(!values_match(&json!(true), &json!(false)));
        assert!(!values_match(&json!({"a": 1}), &json!({"a": 1, "b": 2})));
        assert!(values_match(&json!(u64::MAX), &json!(u64::MAX)));
        assert!(!values_match(&json!(u64::MAX), &json!(u64::MAX - 1)));
        assert!(!values_match(&json!(-1), &json!(u64::MAX)));
    }

    #[test]
    fn instants_compare_by_the_moment_they_name() {
        assert!(same_instant(
            &json!("2026-03-25T09:00:00.123+05:30"),
            &json!("2026-03-25T03:30:00.123Z")
        ));
        assert!(same_instant(
            &json!("2026-01-01T00:00:00.000Z"),
            &json!("2026-01-01T00:00:00Z")
        ));
        // A dropped offset or fraction names another moment.
        assert!(!same_instant(
            &json!("2026-03-25T09:00:00.123+05:30"),
            &json!("2026-03-25T09:00:00.123Z")
        ));
        assert!(!same_instant(
            &json!("2026-03-25T09:00:00.123Z"),
            &json!("2026-03-25T09:00:00Z")
        ));
        // Not instants: no allowance at all.
        assert!(!same_instant(&json!("admin"), &json!("admin")));
        assert!(!same_instant(
            &json!("2026-03-25"),
            &json!("2026-03-25T00:00:00Z")
        ));
        assert!(!same_instant(&json!(1), &json!("1970-01-01T00:00:01Z")));
    }

    #[test]
    fn lookup_of_an_empty_path_is_the_root() {
        let body = json!([{"id": "b1"}]);
        assert_eq!(lookup(&body, ""), Some(&body));
    }

    #[test]
    fn foreign_request_count_is_exact_or_bounded_and_needs_an_integer() {
        let assertion = |value: Value| -> Assertion { serde_json::from_value(value).unwrap() };
        let exact = assertion(json!({"type": "foreignRequestCount", "expected": 0}));
        assert!(check_foreign_request_count(0, &exact).is_ok());
        assert!(check_foreign_request_count(1, &exact).is_err());
        let bounded = assertion(json!({"type": "foreignRequestCount", "max": 1}));
        assert!(check_foreign_request_count(1, &bounded).is_ok());
        assert!(check_foreign_request_count(2, &bounded).is_err());
        for bad in [
            json!({"type": "foreignRequestCount", "expected": 0.5}),
            json!({"type": "foreignRequestCount", "expected": "0"}),
            json!({"type": "foreignRequestCount", "max": 1.5}),
            json!({"type": "foreignRequestCount"}),
        ] {
            assert!(check_foreign_request_count(0, &assertion(bad)).is_err());
        }
    }

    #[test]
    fn header_absent_reads_the_indexed_request_in_any_case() {
        let record = |headers: &[(&str, &str)]| {
            let mut map = HeaderMap::new();
            for (name, value) in headers {
                map.insert(
                    axum::http::HeaderName::from_bytes(name.as_bytes()).unwrap(),
                    value.parse().unwrap(),
                );
            }
            RequestRecord {
                time: std::time::Instant::now(),
                served_at: std::time::Instant::now(),
                method: "GET".into(),
                path: "/999/boards.json".into(),
                query: Vec::new(),
                body: bytes::Bytes::default(),
                headers: map,
            }
        };
        let assertion = |value: Value| -> Assertion { serde_json::from_value(value).unwrap() };
        let recorded = [record(&[]), record(&[("cache-control", "no-cache")])];
        let first = assertion(json!({"type": "headerAbsent", "path": "Cache-Control"}));
        assert!(check_header_absent(&recorded, &first).is_ok());
        for spelling in ["Cache-Control", "CACHE-CONTROL", "cache-control"] {
            let second = assertion(json!({"type": "headerAbsent", "path": spelling, "index": 1}));
            assert!(
                check_header_absent(&recorded, &second).is_err(),
                "{spelling}"
            );
        }
        let missing =
            assertion(json!({"type": "headerAbsent", "path": "Cache-Control", "index": 2}));
        assert!(check_header_absent(&recorded, &missing).is_err());
        for blank in ["", "  "] {
            let nameless = assertion(json!({"type": "headerAbsent", "path": blank, "index": 1}));
            assert!(
                check_header_absent(&recorded, &nameless).is_err(),
                "{blank:?}"
            );
        }
    }

    fn case() -> TestCase {
        serde_json::from_value(json!({"name": "t", "operation": "UpdateBoard", "assertions": []}))
            .unwrap()
    }

    fn run<'a>(
        case: &'a TestCase,
        outcome: &'a Result<Outcome, SdkError>,
        recorded: &'a [RequestRecord],
    ) -> Run<'a> {
        Run {
            case,
            outcome,
            recorded,
            foreign_origin: &[],
            refused_requests: 0,
            wrong_pages: 0,
            base_url: "http://127.0.0.1",
        }
    }

    fn sent(body: &Value) -> RequestRecord {
        RequestRecord {
            time: std::time::Instant::now(),
            served_at: std::time::Instant::now(),
            method: "PATCH".into(),
            path: "/999/boards/1".into(),
            query: Vec::new(),
            body: bytes::Bytes::from(body.to_string()),
            headers: HeaderMap::new(),
        }
    }

    /// With a `value`, the field must hold exactly that JSON: `false` is not `true`, `null`,
    /// `"false"` or absent. Without one, presence is enough, as before. `"value": null` is a
    /// value to check, not a missing one.
    #[test]
    fn request_body_field_compares_a_value_as_json() {
        let case = case();
        let outcome = Ok(Outcome::Client);
        let assertion = |value: Value| -> Assertion { serde_json::from_value(value).unwrap() };
        let wants_false = assertion(
            json!({"type": "requestBodyField", "expected": "all_access", "value": false}),
        );
        let present = assertion(json!({"type": "requestBodyField", "expected": "all_access"}));
        let wants_null =
            assertion(json!({"type": "requestBodyField", "expected": "all_access", "value": null}));
        assert_eq!(present.value, None);
        assert_eq!(wants_null.value, Some(Value::Null));
        let check = |body: Value, assertion: &Assertion| {
            let recorded = [sent(&body)];
            check_request_body_field(&run(&case, &outcome, &recorded), assertion)
        };
        assert!(check(json!({"all_access": false}), &wants_false).is_ok());
        for wrong in [
            json!({"all_access": true}),
            json!({"all_access": null}),
            json!({"all_access": "false"}),
            json!({"all_access": 0}),
            json!({"name": "B"}),
        ] {
            assert!(check(wrong.clone(), &wants_false).is_err(), "{wrong}");
        }
        assert!(check(json!({"all_access": true}), &present).is_ok());
        assert!(check(json!({"name": "B"}), &present).is_err());
        assert!(check(json!({"all_access": null}), &wants_null).is_ok());
        assert!(check(json!({"all_access": false}), &wants_null).is_err());
    }

    /// No `path` and `expected: null` passes only on an SDK that returned no value: not on a
    /// decoded `null`, a raw response, or an error. Any other check fails on no value.
    #[test]
    fn response_body_null_without_a_path_wants_no_value() {
        let case = case();
        let assertion = |value: Value| -> Assertion { serde_json::from_value(value).unwrap() };
        let none = assertion(json!({"type": "responseBody", "expected": null}));
        let named = assertion(json!({"type": "responseBody", "path": "name", "expected": "B"}));
        let whole = assertion(json!({"type": "responseBody", "expected": {"name": "B"}}));
        let check = |outcome: Result<Outcome, SdkError>, assertion: &Assertion| {
            check_response_body(&run(&case, &outcome, &[]), assertion)
        };
        assert!(check(Ok(Outcome::Absent), &none).is_ok());
        assert!(check(Ok(Outcome::Decoded(Value::Null)), &none).is_err());
        assert!(check(Ok(Outcome::Decoded(json!({"name": "B"}))), &none).is_err());
        assert!(
            check(
                Ok(Outcome::Response {
                    status: 204,
                    headers: HeaderMap::new(),
                    body: Value::Null,
                }),
                &none
            )
            .is_err()
        );
        assert!(check(Err(SdkError::usage("x")), &none).is_err());
        assert!(check(Ok(Outcome::Absent), &named).is_err());
        assert!(check(Ok(Outcome::Absent), &whole).is_err());
        assert!(check(Ok(Outcome::Decoded(json!({"name": "B"}))), &named).is_ok());
        assert!(check(Ok(Outcome::Decoded(json!({"name": "B"}))), &whole).is_ok());
        assert!(check(Ok(Outcome::Decoded(json!({"name": "C"}))), &whole).is_err());
    }

    #[test]
    fn same_origin_ignores_case_and_default_ports() {
        let a = Url::parse("https://Fizzy.do/x").unwrap();
        let b = Url::parse("https://fizzy.do:443/y").unwrap();
        let c = Url::parse("http://fizzy.do/y").unwrap();
        assert!(same_origin(&a, &b));
        assert!(!same_origin(&a, &c));
    }
}
