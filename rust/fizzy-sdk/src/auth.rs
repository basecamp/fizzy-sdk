//! How credentials go on a request. Fizzy takes a bearer token (`Authorization: Bearer`)
//! for API access tokens, or a session cookie (`Cookie: session_token=`) for a session
//! signed in through a magic link. There is no OAuth and no refresh: a 401 is final.

use async_trait::async_trait;
use bytes::Bytes;
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};

use crate::error::Error;
use crate::http::header::{AUTHORIZATION, COOKIE};
use crate::http::{HeaderValue, Request};
use crate::types::SensitiveString;

/// The cookie a signed-in session is carried in.
pub const SESSION_COOKIE: &str = "session_token";

/// What Rack's cookie parser decodes: a `%XX` escape, and `+` as a space. A token is sent
/// with everything outside the unreserved set escaped, so a `+` or a `/` in a signed
/// token reaches Rails as itself — the way Rails' own `cookies[]=` writes it out.
const COOKIE_VALUE: &AsciiSet = &NON_ALPHANUMERIC
    .remove(b'-')
    .remove(b'_')
    .remove(b'.')
    .remove(b'~');

/// A `Cookie` header value carrying one cookie, escaped for Rack, marked sensitive so the
/// `http` crate's `Debug` prints it as such.
pub(crate) fn cookie_header(name: &str, value: &str) -> Result<HeaderValue, Error> {
    let encoded = utf8_percent_encode(value, COOKIE_VALUE);
    let mut header = HeaderValue::from_str(&format!("{name}={encoded}"))
        .map_err(|_| refused(format!("{name} is not a valid cookie value")))?;
    header.set_sensitive(true);
    Ok(header)
}

/// A credential refused before it was sent: `auth_required`, naming no value, and with no
/// HTTP status, since nothing was sent and there is no 401 to take it for.
fn refused(message: impl Into<String>) -> Error {
    Error::new(crate::ErrorCode::AuthRequired, message)
}

/// Supplies the token each request goes out with.
#[async_trait]
pub trait TokenProvider: Send + Sync {
    /// The token to send now.
    async fn access_token(&self) -> Result<String, Error>;
}

/// A fixed token, from an environment variable say. It prints as `[REDACTED]`, so a `{:?}`
/// of the provider — or of anything holding one — cannot put the token in a log.
#[derive(Debug, Clone)]
pub struct StaticTokenProvider {
    /// The token.
    pub token: SensitiveString,
}

impl StaticTokenProvider {
    /// Wraps a token.
    pub fn new(token: impl Into<SensitiveString>) -> StaticTokenProvider {
        StaticTokenProvider {
            token: token.into(),
        }
    }
}

#[async_trait]
impl TokenProvider for StaticTokenProvider {
    async fn access_token(&self) -> Result<String, Error> {
        if self.token.is_empty() {
            Err(Error::auth("no token configured"))
        } else {
            Ok(self.token.expose().to_string())
        }
    }
}

/// Puts credentials on a request. [`BearerAuth`] and [`CookieAuth`] are the two Fizzy
/// takes; anything else can plug in here.
#[async_trait]
pub trait AuthStrategy: Send + Sync {
    /// Adds whatever the request needs to be recognized.
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error>;
}

/// `Authorization: Bearer <token>`, for API access tokens.
pub struct BearerAuth<P: TokenProvider> {
    provider: P,
}

impl<P: TokenProvider> BearerAuth<P> {
    /// Bearer auth over a provider.
    pub fn new(provider: P) -> BearerAuth<P> {
        BearerAuth { provider }
    }
}

#[async_trait]
impl<P: TokenProvider> AuthStrategy for BearerAuth<P> {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        let token = self.provider.access_token().await?;
        let mut value = HeaderValue::from_str(&format!("Bearer {token}"))
            .map_err(|_| refused("access token is not a valid header value"))?;
        value.set_sensitive(true);
        request.headers_mut().insert(AUTHORIZATION, value);
        Ok(())
    }
}

/// `Cookie: session_token=<token>`, for a session signed in through a magic link.
pub struct CookieAuth<P: TokenProvider> {
    provider: P,
}

impl<P: TokenProvider> CookieAuth<P> {
    /// Cookie auth over a provider.
    pub fn new(provider: P) -> CookieAuth<P> {
        CookieAuth { provider }
    }
}

#[async_trait]
impl<P: TokenProvider> AuthStrategy for CookieAuth<P> {
    async fn authenticate(&self, request: &mut Request<Bytes>) -> Result<(), Error> {
        let token = self.provider.access_token().await?;
        request
            .headers_mut()
            .insert(COOKIE, cookie_header(SESSION_COOKIE, &token)?);
        Ok(())
    }
}

/// No credentials at all, for the calls that come before there are any: creating a session
/// and redeeming its magic link.
#[derive(Debug, Clone, Copy, Default)]
pub struct NoAuth;

#[async_trait]
impl AuthStrategy for NoAuth {
    async fn authenticate(&self, _request: &mut Request<Bytes>) -> Result<(), Error> {
        Ok(())
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    #[test]
    fn a_cookie_value_is_escaped_outside_the_unreserved_set() {
        // The vector the Kotlin SDK's CookieAuth pins too: `;`, `=`, a space, `+`, `/` and a
        // non-ASCII letter escaped as UTF-8, uppercase hex; `-._~` kept.
        let header = cookie_header(SESSION_COOKIE, "ab;c=d e+/\u{e9}~._-").unwrap();
        assert_eq!(header, "session_token=ab%3Bc%3Dd%20e%2B%2F%C3%A9~._-");
        assert!(header.is_sensitive());
    }
}
