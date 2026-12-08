//! The transport the runner hands the SDK: the shipped reqwest client, wrapped so a request
//! bound anywhere but the mock server's two origins is refused before it leaves the machine
//! and counted.
//! The SDK therefore sees every `Link` exactly as the fixture wrote it — a foreign host, a
//! downgraded scheme — and a wrong decision to follow one is observed, not enabled.
//!
//! A development-host case's client is built on its configured base URL, whose host does
//! not resolve, so the transport routes it: see [`Routing`].

use std::fmt;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use bytes::Bytes;
use fizzy_sdk::http::{Body, HeaderValue, HttpClient, Request, ReqwestClient, Response};
use fizzy_sdk::{Error, RequestOptions};
use url::Url;

/// The runner's own request-option key: an opaque value only this transport reads. The SDK
/// carries it unread; it reaches the wire solely because [`Intercept::send_with_options`]
/// reflects it into `X-Conformance-Probe`, which is how a fixture sees that the value
/// reached the transport on each request.
#[derive(Debug, Clone)]
pub struct Probe(pub String);

pub const PROBE_HEADER: &str = "x-conformance-probe";

/// Cloned to be the client's storage client too (an upload's PUT), sharing the refusal
/// count, so a PUT bound off the mock server's two origins is refused and counted the same.
#[derive(Clone)]
pub struct Intercept {
    inner: ReqwestClient,
    allowed: Vec<Url>,
    routing: Option<Routing>,
    foreign: Arc<Mutex<usize>>,
}

/// Where a development-host case's requests are answered. Its base URL's exact origin
/// (scheme, host and port) goes to the mock's API origin. Every *other* listed host, at any
/// scheme and port, goes there too, sharing its queue and its recording: a `Link` the SDK
/// wrongly followed to one shows up as one more request in `requestCount`, not as a refused
/// request a refusal case could be read as passing on. The base host on another scheme or
/// port is not routed, so it is refused and fails the case: the positive case pins the
/// origin the SDK dialed.
#[derive(Clone)]
pub struct Routing {
    /// The configured base URL.
    pub base: Url,
    /// The listed hosts other than the base URL's own, lowercased.
    pub listed: Vec<String>,
    /// The mock server's API origin, where every routed request goes.
    pub mock: Url,
}

impl Routing {
    pub fn new(base: Url, hosts: &[String], mock: Url) -> Routing {
        let base_host = base.host_str().unwrap_or_default().to_ascii_lowercase();
        let listed = hosts
            .iter()
            .map(|host| host.to_ascii_lowercase())
            .filter(|host| *host != base_host)
            .collect();
        Routing { base, listed, mock }
    }

    /// The URL on the mock a request to `url` is sent to, when it is routed at all.
    fn route(&self, url: &Url) -> Option<Url> {
        let base_origin = url.scheme() == self.base.scheme()
            && url
                .host_str()
                .unwrap_or_default()
                .eq_ignore_ascii_case(self.base.host_str().unwrap_or_default())
            && url.port_or_known_default() == self.base.port_or_known_default();
        let listed = url
            .host_str()
            .is_some_and(|host| self.listed.contains(&host.to_ascii_lowercase()));
        (base_origin || listed).then(|| {
            let mut routed = self.mock.clone();
            routed.set_path(url.path());
            routed.set_query(url.query());
            routed
        })
    }
}

#[derive(Debug)]
struct ForeignOrigin(String);

impl fmt::Display for ForeignOrigin {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "request to {} refused: not the mock server", self.0)
    }
}

impl std::error::Error for ForeignOrigin {}

impl Intercept {
    /// A transport that only reaches the `allowed` origins: the mock server's API origin and
    /// its second, foreign one. With none, nothing gets through: the case expects the client
    /// not to be built at all.
    pub fn new(allowed: &[&str]) -> Result<(Intercept, Arc<Mutex<usize>>), Error> {
        let foreign = Arc::new(Mutex::new(0));
        let intercept = Intercept {
            inner: ReqwestClient::with_timeout(Duration::from_secs(30))?,
            allowed: allowed
                .iter()
                .filter_map(|url| Url::parse(url).ok())
                .collect(),
            routing: None,
            foreign: foreign.clone(),
        };
        Ok((intercept, foreign))
    }

    /// The transport of a development-host case: [`Intercept::new`] plus the [`Routing`].
    pub fn routed(
        allowed: &[&str],
        routing: Routing,
    ) -> Result<(Intercept, Arc<Mutex<usize>>), Error> {
        let (mut intercept, foreign) = Intercept::new(allowed)?;
        intercept.routing = Some(routing);
        Ok((intercept, foreign))
    }
}

#[async_trait]
impl HttpClient for Intercept {
    async fn send(&self, mut request: Request<Bytes>) -> Result<Response<Body>, Error> {
        let routed = self.routing.as_ref().and_then(|routing| {
            Url::parse(&request.uri().to_string())
                .ok()
                .and_then(|url| routing.route(&url))
        });
        if let Some(routed) = routed {
            *request.uri_mut() = routed
                .as_str()
                .parse()
                .map_err(|_| Error::usage(format!("routed URL {routed} is not a URI")))?;
            return self.inner.send(request).await;
        }
        let target = request.uri().to_string();
        let permitted = Url::parse(&target).is_ok_and(|url| {
            self.allowed.iter().any(|allowed| {
                url.scheme() == allowed.scheme()
                    && url.host_str() == allowed.host_str()
                    && url.port_or_known_default() == allowed.port_or_known_default()
            })
        });
        if permitted {
            self.inner.send(request).await
        } else {
            if let Ok(mut count) = self.foreign.lock() {
                *count += 1;
            }
            Err(Error::network(ForeignOrigin(target)))
        }
    }

    /// The probe: the value, read from the options the SDK handed over with this very
    /// request, becomes a header. Nothing else in the runner sets it.
    async fn send_with_options(
        &self,
        mut request: Request<Bytes>,
        options: &RequestOptions,
    ) -> Result<Response<Body>, Error> {
        if let Some(Probe(value)) = options.get::<Probe>() {
            let value = HeaderValue::from_str(value)
                .map_err(|_| Error::usage(format!("probe {value:?} is not a header value")))?;
            request.headers_mut().insert(PROBE_HEADER, value);
        }
        self.send(request).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn routing() -> Routing {
        Routing::new(
            Url::parse("http://fizzy.10.0.1.1.nip.io:3006").unwrap(),
            &[
                "Fizzy.10.0.1.1.nip.io".to_string(),
                "storage.fizzy.10.0.1.1.nip.io".to_string(),
            ],
            Url::parse("http://127.0.0.1:4000").unwrap(),
        )
    }

    fn routed(url: &str) -> Option<String> {
        routing()
            .route(&Url::parse(url).unwrap())
            .map(|url| url.to_string())
    }

    #[test]
    fn routes_the_base_origin_exactly_and_every_other_listed_host_at_any_port() {
        assert_eq!(
            routed("http://FIZZY.10.0.1.1.nip.io:3006/999/boards.json?page=2").as_deref(),
            Some("http://127.0.0.1:4000/999/boards.json?page=2")
        );
        for other in [
            "http://storage.fizzy.10.0.1.1.nip.io:3006/x",
            "http://storage.fizzy.10.0.1.1.nip.io/x",
            "https://storage.fizzy.10.0.1.1.nip.io:9/x",
        ] {
            assert_eq!(
                routed(other).as_deref(),
                Some("http://127.0.0.1:4000/x"),
                "{other}"
            );
        }
        // The base host on another port or scheme is not answered, and nor is any other host.
        for refused in [
            "http://fizzy.10.0.1.1.nip.io:3007/x",
            "http://fizzy.10.0.1.1.nip.io/x",
            "https://fizzy.10.0.1.1.nip.io:3006/x",
            "http://evil.example.com:3006/x",
            "http://x.storage.fizzy.10.0.1.1.nip.io:3006/x",
        ] {
            assert_eq!(routed(refused), None, "{refused}");
        }
    }
}
