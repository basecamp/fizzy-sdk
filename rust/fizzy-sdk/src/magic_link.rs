//! Signing in without a password. Fizzy sends a code to an email address and, once the
//! person types it back, hands out a session token for [`crate::CookieAuth`].
//!
//! The two steps are one exchange as far as Fizzy is concerned: creating the session sets
//! a `pending_authentication_token` cookie naming the address the code went to, and
//! redeeming the code has to send that cookie back or the code is refused. The flow keeps
//! the token between the calls, and hands it out for a caller that has to finish in
//! another process — a CLI that prompts for the code on its next run.
//!
//! ```no_run
//! use fizzy_sdk::{Client, Config, MagicLinkFlow};
//!
//! # async fn run(code: &str) -> Result<(), fizzy_sdk::Error> {
//! let flow = MagicLinkFlow::new(Config::default())?;
//! flow.create_session("jane@example.com").await?;
//! // ... the person reads the code out of their email ...
//! let session = flow.redeem(code).await?;
//! let client = Client::builder(Config::default())
//!     .session_token(session.session_token.clone())
//!     .build()?;
//! # let _ = client;
//! # Ok(())
//! # }
//! ```
//!
//! # What the flow adds to the generated operations
//!
//! The model documents the cookie but cannot send it: the generated
//! [`crate::services::sessions::SessionsService::redeem_magic_link`] sends the code alone, so
//! it completes a sign-in only on a client that already carries the pending cookie. The flow
//! sends the generated `RedeemMagicLinkRequestContent` with the cookie set from the token it
//! kept.

use std::sync::{Arc, Mutex};

use crate::auth::NoAuth;
use crate::client::{Client, ClientBuilder};
use crate::config::Config;
use crate::error::Error;
use crate::generated::routes;
use crate::generated::types::{
    CreateSessionRequestContent, PendingAuthentication, RedeemMagicLinkRequestContent,
    SessionAuthorization,
};
use crate::http::header::COOKIE;
use crate::request_options::RequestOptions;
use crate::types::SensitiveString;

/// The cookie a pending sign-in is carried in between creating the session and redeeming
/// the code.
pub const PENDING_COOKIE: &str = "pending_authentication_token";

/// A sign-in in progress.
pub struct MagicLinkFlow {
    client: Client,
    /// Shared with every copy [`MagicLinkFlow::with_request_options`] makes, so a session
    /// created through one is redeemed through another.
    pending: Arc<Mutex<Option<SensitiveString>>>,
}

impl MagicLinkFlow {
    /// A flow against the configured origin, sending no credentials: there are none yet.
    pub fn new(config: Config) -> Result<MagicLinkFlow, Error> {
        MagicLinkFlow::from_builder(Client::builder(config))
    }

    /// A flow over a builder of the caller's own — a custom HTTP client, hooks, a request
    /// executor, [development HTTP hosts](ClientBuilder::development_http_hosts) for a Fizzy
    /// on the LAN — whose credentials are replaced with none. Every request the flow makes sets
    /// [`crate::ExecutorRequest::skip_auth`], so an executor wrapping a signed-in client's
    /// [`crate::DefaultExecutor`] adds none of that client's credentials either.
    pub fn from_builder(builder: ClientBuilder) -> Result<MagicLinkFlow, Error> {
        Ok(MagicLinkFlow {
            client: builder.auth_strategy(NoAuth).build()?,
            pending: Arc::new(Mutex::new(None)),
        })
    }

    /// A flow that picks up where another left off, with the pending token that one
    /// handed out through [`MagicLinkFlow::pending_token`].
    pub fn resume(
        config: Config,
        pending_token: impl Into<SensitiveString>,
    ) -> Result<MagicLinkFlow, Error> {
        MagicLinkFlow::resume_from_builder(Client::builder(config), pending_token)
    }

    /// [`MagicLinkFlow::resume`] over a builder of the caller's own, as
    /// [`MagicLinkFlow::from_builder`] is to [`MagicLinkFlow::new`]: a sign-in that finishes
    /// after a restart keeps its custom HTTP client, hooks or request executor. Under an
    /// executor, the redeem's `ExecutorRequest` carries the pending cookie from the token
    /// given here.
    pub fn resume_from_builder(
        builder: ClientBuilder,
        pending_token: impl Into<SensitiveString>,
    ) -> Result<MagicLinkFlow, Error> {
        let flow = MagicLinkFlow::from_builder(builder)?;
        *flow
            .pending
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(pending_token.into());
        Ok(flow)
    }

    /// The client the flow sends through.
    pub fn client(&self) -> &Client {
        &self.client
    }

    /// A copy of the flow whose calls carry `options`: both `CreateSession` and
    /// `RedeemMagicLink` go through [`Client::with_request_options`]. The copy shares this
    /// flow's pending sign-in, so either may create the session and either redeem it. A
    /// caller `Cookie` header is refused like any owned header: the flow sends the pending
    /// cookie itself.
    #[must_use]
    pub fn with_request_options(&self, options: RequestOptions) -> MagicLinkFlow {
        MagicLinkFlow {
            client: self.client.with_request_options(options),
            pending: self.pending.clone(),
        }
    }

    /// Asks Fizzy to email a sign-in code to the address, and keeps the pending token the
    /// answer carries for [`MagicLinkFlow::redeem`].
    pub async fn create_session(
        &self,
        email_address: &str,
    ) -> Result<PendingAuthentication, Error> {
        let mut operation = self.client.operation(&routes::CREATE_SESSION, &[])?;
        operation.operation_name("MagicLinkCreateSession");
        operation.skip_auth();
        operation.json(&CreateSessionRequestContent {
            email_address: SensitiveString::new(email_address),
        })?;
        let pending: PendingAuthentication = self.client.send(operation).await?;
        *self
            .pending
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) =
            Some(pending.pending_authentication_token.clone());
        Ok(pending)
    }

    /// The token a pending sign-in is waiting on, for a caller that finishes the flow in
    /// another process.
    pub fn pending_token(&self) -> Option<SensitiveString> {
        self.pending
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone()
    }

    /// Sends the code back with the pending token, and answers the session Fizzy signed
    /// in. Without a pending token — no [`MagicLinkFlow::create_session`] before it, and
    /// nothing given to [`MagicLinkFlow::resume`] — there is nothing to redeem against.
    pub async fn redeem(&self, code: &str) -> Result<SessionAuthorization, Error> {
        let pending = self.pending_token().ok_or_else(|| {
            Error::usage_with_hint(
                "no sign-in is pending",
                "call create_session first, or resume with the pending token",
            )
        })?;
        let cookie = crate::auth::cookie_header(PENDING_COOKIE, pending.expose())?;
        let mut operation = self.client.operation(&routes::REDEEM_MAGIC_LINK, &[])?;
        operation.operation_name("MagicLinkRedeem");
        operation.skip_auth();
        operation.header(COOKIE, cookie);
        operation.json(&RedeemMagicLinkRequestContent {
            code: SensitiveString::from(code),
        })?;
        let session: SessionAuthorization = self.client.send(operation).await?;
        // The sign-in redeemed is consumed; one a create_session started meanwhile is not.
        let mut current = self
            .pending
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if current.as_ref().map(SensitiveString::expose) == Some(pending.expose()) {
            *current = None;
        }
        Ok(session)
    }
}
