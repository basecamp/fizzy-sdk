//! HTTPS enforcement, origin comparison and header redaction.

use url::Url;

use crate::error::Error;
use crate::http::{HeaderMap, HeaderValue};

const SENSITIVE_HEADERS: &[&str] = &[
    "authorization",
    "proxy-authorization",
    "cookie",
    "set-cookie",
    "x-csrf-token",
];

/// Refuses an endpoint that would carry credentials over plain HTTP, unless it is on this
/// machine. A client's development hosts
/// ([`ClientBuilder::development_http_hosts`](crate::ClientBuilder::development_http_hosts))
/// are not consulted here: this takes no client configuration.
pub fn require_secure_endpoint(url: &Url) -> Result<(), Error> {
    require_secure_endpoint_allowing(url, &[])
}

/// [`require_secure_endpoint`] for a client that lists development hosts: plain HTTP is
/// also accepted on one of those, which must already be normalized by
/// [`development_host`].
pub(crate) fn require_secure_endpoint_allowing(
    url: &Url,
    development_hosts: &[String],
) -> Result<(), Error> {
    if url.scheme() == "https" || permits_cleartext(url, development_hosts) {
        Ok(())
    } else {
        // Only the origin is named: a pasted URL may carry credentials or a query.
        Err(Error::usage(format!(
            "{} must use HTTPS",
            url.origin().ascii_serialization()
        )))
    }
}

/// Whether `url` may be spoken to over plain `http`: it is `http`, and its host is on this
/// machine ([`is_localhost`]) or is exactly one of `development_hosts` — the hosts a client
/// was built with through
/// [`ClientBuilder::development_http_hosts`](crate::ClientBuilder::development_http_hosts),
/// already normalized. The match is exact and case-insensitive, on the host the URL parser
/// (the one the transport dials with) reads, at any port: no wildcard, no suffix rule.
///
/// This is an exemption from HTTPS only. It says nothing about origin: every same-origin
/// check still applies to a listed host as to any other.
pub(crate) fn permits_cleartext(url: &Url, development_hosts: &[String]) -> bool {
    url.scheme() == "http" && (is_localhost(url) || is_development_host(url, development_hosts))
}

/// Whether the URL's host is exactly one of the (normalized) development hosts.
fn is_development_host(url: &Url, development_hosts: &[String]) -> bool {
    match url.host() {
        Some(url::Host::Domain(_) | url::Host::Ipv4(_)) => url.host_str().is_some_and(|host| {
            let host = host.to_ascii_lowercase();
            development_hosts.contains(&host)
        }),
        _ => false,
    }
}

/// One development-host entry as the client keeps it, or a `usage` error naming it. An entry
/// is a bare host — a name or an IPv4 literal — with no scheme, port, path, userinfo or
/// wildcard, and not empty. It is kept as the URL parser reads it, lowercased, so it compares
/// like with like against a parsed URL's host.
pub(crate) fn development_host(entry: &str) -> Result<String, Error> {
    let refuse = || {
        Error::usage(format!(
            "development HTTP host {entry:?} must be a bare host name or IPv4 address: no scheme, port, path, userinfo or wildcard"
        ))
    };
    // Textually first: a parse alone would fold `a.test:80` (the default port) away.
    if entry.is_empty()
        || entry.chars().any(|c| {
            c.is_whitespace()
                || c.is_control()
                || matches!(
                    c,
                    ':' | '/' | '\\' | '@' | '*' | '?' | '#' | '[' | ']' | '%'
                )
        })
    {
        return Err(refuse());
    }
    let parsed = Url::parse(&format!("http://{entry}/")).map_err(|_| refuse())?;
    match (parsed.host(), parsed.host_str()) {
        (Some(url::Host::Domain(_) | url::Host::Ipv4(_)), Some(host))
            if !host.is_empty()
                && parsed.port().is_none()
                && parsed.username().is_empty()
                && parsed.password().is_none()
                && parsed.path() == "/" =>
        {
            Ok(host.to_ascii_lowercase())
        }
        _ => Err(refuse()),
    }
}

/// Whether the URL names this machine.
pub fn is_localhost(url: &Url) -> bool {
    match url.host_str() {
        Some(host) => {
            let host = host
                .trim_start_matches('[')
                .trim_end_matches(']')
                .to_ascii_lowercase();
            host == "localhost"
                || host == "127.0.0.1"
                || host == "::1"
                || host.ends_with(".localhost")
        }
        None => false,
    }
}

/// Whether two URLs share a scheme, host and port, with default ports treated as equal to
/// their explicit form.
pub fn is_same_origin(a: &Url, b: &Url) -> bool {
    a.scheme().eq_ignore_ascii_case(b.scheme())
        && a.host_str()
            .unwrap_or_default()
            .eq_ignore_ascii_case(b.host_str().unwrap_or_default())
        && a.port_or_known_default() == b.port_or_known_default()
}

/// A copy of the headers with credentials replaced, for logging.
pub fn redact_headers(headers: &HeaderMap) -> HeaderMap {
    let mut redacted = headers.clone();
    for name in SENSITIVE_HEADERS {
        if redacted.contains_key(*name) {
            redacted.insert(*name, HeaderValue::from_static("[REDACTED]"));
        }
    }
    redacted
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    #[test]
    fn localhost_may_use_plain_http() {
        assert!(require_secure_endpoint(&Url::parse("http://localhost:3000").unwrap()).is_ok());
        assert!(require_secure_endpoint(&Url::parse("http://127.0.0.1:8080/x").unwrap()).is_ok());
        assert!(require_secure_endpoint(&Url::parse("http://app.localhost").unwrap()).is_ok());
        assert!(require_secure_endpoint(&Url::parse("https://fizzy.do").unwrap()).is_ok());
        assert!(require_secure_endpoint(&Url::parse("http://evil.example.com").unwrap()).is_err());
        let error = require_secure_endpoint(
            &Url::parse("http://user:s3cret@evil.example.com/x?t=s3cret").unwrap(),
        )
        .unwrap_err();
        assert!(!error.to_string().contains("s3cret"), "{error}");
    }

    fn hosts(entries: &[&str]) -> Vec<String> {
        entries
            .iter()
            .map(|e| development_host(e).unwrap())
            .collect()
    }

    #[test]
    fn a_listed_development_host_may_use_plain_http_at_any_port() {
        let listed = hosts(&["fizzy.10.0.1.1.nip.io", "192.168.1.5", "Dev.TEST"]);
        for url in [
            "http://fizzy.10.0.1.1.nip.io:3006",
            "http://fizzy.10.0.1.1.nip.io",
            "http://FIZZY.10.0.1.1.nip.io:8080/x",
            "http://192.168.1.5:3000",
            "http://dev.test",
        ] {
            let url = Url::parse(url).unwrap();
            assert!(permits_cleartext(&url, &listed), "{url}");
            assert!(
                require_secure_endpoint_allowing(&url, &listed).is_ok(),
                "{url}"
            );
            // The standalone check takes no list, and stays on the localhost rule.
            assert!(require_secure_endpoint(&url).is_err(), "{url}");
        }
        // Localhost keeps its own exemption with or without a list.
        assert!(permits_cleartext(
            &Url::parse("http://localhost:3000").unwrap(),
            &listed
        ));
    }

    #[test]
    fn only_the_exact_listed_host_is_exempt() {
        let listed = hosts(&["a.test"]);
        for url in [
            "http://x.a.test",
            "http://b.test",
            "http://a.test.evil.example",
            "http://a.test@evil.example/",
            "http://evil.example.com",
        ] {
            let url = Url::parse(url).unwrap();
            assert!(!permits_cleartext(&url, &listed), "{url}");
            assert!(
                require_secure_endpoint_allowing(&url, &listed).is_err(),
                "{url}"
            );
        }
        // HTTPS needs no exemption, and the exemption is for http alone.
        assert!(!permits_cleartext(
            &Url::parse("https://a.test").unwrap(),
            &listed
        ));
        assert!(!permits_cleartext(
            &Url::parse("ftp://a.test").unwrap(),
            &listed
        ));
        assert!(
            require_secure_endpoint_allowing(&Url::parse("ftp://a.test").unwrap(), &listed)
                .is_err()
        );
    }

    #[test]
    fn a_development_host_entry_is_a_bare_host() {
        assert_eq!(development_host("Dev.Test").unwrap(), "dev.test");
        assert_eq!(development_host("10.0.1.1").unwrap(), "10.0.1.1");
        for entry in [
            "",
            " ",
            "http://a.test",
            "a.test:3006",
            "a.test:80",
            "a.test/path",
            "a.test/",
            "user@a.test",
            "*",
            "*.a.test",
            "a.test?x",
            "a.test#x",
            "[::1]",
            "::1",
            "a test",
        ] {
            let error = development_host(entry).unwrap_err();
            assert_eq!(error.code(), crate::ErrorCode::Usage, "{entry:?}");
        }
    }

    #[test]
    fn same_origin_ignores_default_ports_and_case() {
        let a = Url::parse("https://Fizzy.DO/999/boards").unwrap();
        assert!(is_same_origin(
            &a,
            &Url::parse("HTTPS://fizzy.do:443/other").unwrap()
        ));
        assert!(!is_same_origin(
            &a,
            &Url::parse("http://fizzy.do/other").unwrap()
        ));
        assert!(!is_same_origin(
            &a,
            &Url::parse("https://evil.example.com/boards").unwrap()
        ));
    }

    #[test]
    fn credentials_are_redacted() {
        let mut headers = HeaderMap::new();
        headers.insert("Authorization", HeaderValue::from_static("Bearer secret"));
        headers.insert("Cookie", HeaderValue::from_static("session_token=secret"));
        headers.insert(
            "Proxy-Authorization",
            HeaderValue::from_static("Basic secret"),
        );
        headers.insert("Accept", HeaderValue::from_static("application/json"));
        let redacted = redact_headers(&headers);
        assert_eq!(redacted["authorization"], "[REDACTED]");
        assert_eq!(redacted["cookie"], "[REDACTED]");
        assert_eq!(redacted["proxy-authorization"], "[REDACTED]");
        assert_eq!(redacted["accept"], "application/json");
    }
}
