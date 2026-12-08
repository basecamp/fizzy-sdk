//! The transport the runner hands the SDK: the shipped reqwest client, wrapped so a request
//! bound anywhere but the mock server's two origins is refused before it leaves the machine
//! and counted.
//! The SDK therefore sees every `Link` exactly as the fixture wrote it — a foreign host, a
//! downgraded scheme — and a wrong decision to follow one is observed, not enabled.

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
    foreign: Arc<Mutex<usize>>,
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
            foreign: foreign.clone(),
        };
        Ok((intercept, foreign))
    }
}

#[async_trait]
impl HttpClient for Intercept {
    async fn send(&self, request: Request<Bytes>) -> Result<Response<Body>, Error> {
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
