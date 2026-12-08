//! Resolving Fizzy URLs to the modeled reads they address (spec/url-resolution.md).
//!
//! [`AccountClient::resolve_url`] answers one question about a Fizzy URL from outside the
//! program (a pasted card link, a notification's target, a `url` in a response): which
//! modeled read does it address? It is offline and never guesses. The paths it knows come
//! from the generated route table (`resource_routes.rs`, emitted from the spec's
//! `@fizzyResourceRoute` traits); this module is only the matching algorithm. It sends
//! nothing, reads nothing and calls no hook.

use std::collections::HashSet;

use url::Url;

use crate::client::AccountClient;
use crate::error::Error;
use crate::resource_routes::{RESOURCE_ORIGIN_FAMILIES, RESOURCE_ROUTES};
use crate::security::is_localhost;

pub use crate::resource_routes::ResourceKind;

/// What a URL turned out to be. Every outcome is a value; only a malformed `origins`
/// argument to [`AccountClient::resolve_url`] is an error.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResolvedUrl {
    /// The URL addresses a modeled read.
    Resource(ResourceRef),
    /// An address in an account other than this client's. A multi-account tool routes it
    /// to that account's client.
    OtherAccount {
        /// The account the path names, in decimal with no leading zeros.
        account_id: String,
    },
    /// This client's Fizzy, but no modeled read: open it in a web view.
    Unrecognized {
        /// The account, when the path named this client's.
        account_id: Option<String>,
    },
    /// Not one of this client's Fizzy origins.
    Foreign,
    /// Not a URL the resolver will read.
    Invalid,
}

/// A modeled read and the ids it takes. It is the address the URL spells, not a promise
/// that the record exists: the read finds out.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct ResourceRef {
    /// The resource the read returns.
    pub kind: ResourceKind,
    /// The generated operation id, e.g. `"GetCard"`.
    pub operation: &'static str,
    /// The account the path names, in decimal with no leading zeros: this client's.
    pub account_id: String,
    /// The operation's path labels other than `accountId`, in the operation's order, named
    /// as the operation names them (`cardNumber`, `commentId`).
    pub params: Vec<ResourceParam>,
    /// The comment a card page was opened scrolled to (`#comment_<id>`): an unverified
    /// comment id, which the comments service's `get` reads with the card's number.
    pub anchor: Option<String>,
}

impl ResourceRef {
    /// The value of the label `name`, when the reference has it.
    pub fn param(&self, name: &str) -> Option<&ParamValue> {
        self.params
            .iter()
            .find(|p| p.name == name)
            .map(|p| &p.value)
    }
}

/// One label of a [`ResourceRef`].
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub struct ResourceParam {
    /// The label's name, as the operation names it.
    pub name: &'static str,
    /// The label's value, typed as the generated service method takes it.
    pub value: ParamValue,
}

/// A label's value, in the type the generated service method takes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParamValue {
    /// An `int32` label.
    Int32(i32),
    /// Any other integer label, such as a card number.
    Int64(i64),
    /// A Fizzy record id: 25 characters of `[0-9a-z]`.
    Id(String),
}

impl ParamValue {
    /// The value of an `int32` label.
    pub fn as_i32(&self) -> Option<i32> {
        match self {
            ParamValue::Int32(n) => Some(*n),
            _ => None,
        }
    }

    /// The value of an integer label of either width.
    pub fn as_i64(&self) -> Option<i64> {
        match self {
            ParamValue::Int32(n) => Some(i64::from(*n)),
            ParamValue::Int64(n) => Some(*n),
            ParamValue::Id(_) => None,
        }
    }

    /// The value of an id label.
    pub fn as_id(&self) -> Option<&str> {
        match self {
            ParamValue::Id(id) => Some(id),
            _ => None,
        }
    }
}

/// A label of a route in the generated table.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Label {
    /// A Fizzy id.
    Id(&'static str),
    /// An `int32` integer, 1 to 2^31 - 1. No route has one today.
    #[allow(dead_code)]
    Int32(&'static str),
    /// Any other integer, 1 to the bound: a card number's is 2^63 - 1.
    Int64(&'static str, i64),
}

impl Label {
    fn name(self) -> &'static str {
        match self {
            Label::Id(name) | Label::Int32(name) | Label::Int64(name, _) => name,
        }
    }

    /// The label's value, when the segment holds one of its type.
    fn read(self, segment: &str) -> Option<ParamValue> {
        match self {
            Label::Id(_) => is_fizzy_id(segment).then(|| ParamValue::Id(segment.to_owned())),
            Label::Int32(_) => resolved_int(segment, i64::from(i32::MAX))
                .and_then(|n| i32::try_from(n).ok())
                .map(ParamValue::Int32),
            Label::Int64(_, max) => resolved_int(segment, max).map(ParamValue::Int64),
        }
    }
}

/// A read a URL can address, in the generated table.
#[derive(Debug)]
pub(crate) struct Route {
    pub(crate) kind: ResourceKind,
    pub(crate) operation: &'static str,
    pub(crate) labels: &'static [Label],
    pub(crate) paths: &'static [&'static str],
}

/// The length of every id Fizzy writes: a UUID in base 36, padded to 25
/// (`lib/rails_ext/active_record_uuid_type.rb` `BASE36_LENGTH`).
const FIZZY_ID_LENGTH: usize = 25;

/// An origin with its scheme and host lowercased and its port always written.
type Origin = (String, String, u16);

impl AccountClient {
    /// Resolves `url` to the modeled read it addresses, by spec/url-resolution.md's
    /// algorithm. Pure and synchronous: it sends nothing.
    ///
    /// `origins` adds origins whose URLs count as this client's Fizzy, beyond the base
    /// URL's origin family: a development or staging Fizzy, say. Each must be a scheme and
    /// an authority with no path, and use HTTPS unless its host is localhost. The error is
    /// a usage error, and only for a malformed origin; every URL resolves to a value.
    ///
    /// ```
    /// use fizzy_sdk::{Client, Config, ResolvedUrl, ResourceKind};
    ///
    /// # fn main() -> Result<(), fizzy_sdk::Error> {
    /// # let client = Client::builder(Config::default()).access_token("t").build()?;
    /// let account = client.for_account("1234567")?;
    /// let url = "https://app.fizzy.do/1234567/cards/42";
    /// if let ResolvedUrl::Resource(card) = account.resolve_url(url, &[])? {
    ///     assert_eq!(card.kind, ResourceKind::Card);
    ///     assert_eq!(card.param("cardNumber").and_then(|v| v.as_i64()), Some(42));
    /// }
    /// # Ok(())
    /// # }
    /// ```
    pub fn resolve_url(&self, url: &str, origins: &[&str]) -> Result<ResolvedUrl, Error> {
        let accepted = accepted_origins(&self.client().shared.base_url, origins)?;
        Ok(resolve_raw(url, &accepted, self.account_id()))
    }
}

/// The algorithm's acceptedOrigins: the base URL's origin, its origin family, and the
/// caller's origins, each validated.
fn accepted_origins(base_url: &Url, extra: &[&str]) -> Result<HashSet<Origin>, Error> {
    let mut accepted = HashSet::new();
    if let (Some(host), Some(port)) = (base_url.host_str(), base_url.port_or_known_default()) {
        let origin = origin_key(base_url.scheme(), host, port);
        for family in RESOURCE_ORIGIN_FAMILIES {
            let members: Vec<Origin> = family.iter().filter_map(|m| parse_origin(m)).collect();
            if members.contains(&origin) {
                accepted.extend(members);
            }
        }
        accepted.insert(origin);
    }
    for raw in extra {
        let Some((scheme, host, port, rest)) = split_authority(raw)
            .filter(|(.., rest)| (rest.is_empty() || *rest == "/") && !has_forbidden_byte(raw))
        else {
            return Err(Error::usage(
                "resolver origin refused: it is not a scheme and authority with no path",
            ));
        };
        let _ = rest;
        if scheme != "https" && !is_written_localhost(raw, host) {
            return Err(Error::usage(
                "resolver origin refused: plain http is allowed only for localhost",
            ));
        }
        accepted.insert(origin_key(
            scheme,
            host,
            port.unwrap_or_else(|| default_port(scheme)),
        ));
    }
    Ok(accepted)
}

/// Whether an origin names this machine, by the predicate the base URL is held to. The
/// `url` crate rewrites IPv4 spellings (`127.1` and `0x7f.1` become `127.0.0.1`), so
/// a host it rewrote is not taken for localhost: the resolver compares hosts as written.
fn is_written_localhost(raw: &str, host: &str) -> bool {
    Url::parse(raw).is_ok_and(|url| {
        url.host_str()
            .is_some_and(|parsed| parsed.eq_ignore_ascii_case(host))
            && is_localhost(&url)
    })
}

/// A family member's origin; the generated table holds only well-formed ones.
fn parse_origin(member: &str) -> Option<Origin> {
    let (scheme, host, port, _) = split_authority(member)?;
    Some(origin_key(
        scheme,
        host,
        port.unwrap_or_else(|| default_port(scheme)),
    ))
}

fn origin_key(scheme: &str, host: &str, port: u16) -> Origin {
    (scheme.to_ascii_lowercase(), host.to_ascii_lowercase(), port)
}

fn default_port(scheme: &str) -> u16 {
    if scheme == "https" { 443 } else { 80 }
}

fn has_forbidden_byte(s: &str) -> bool {
    s.bytes().any(|b| b <= 0x20 || b >= 0x7f || b == b'\\')
}

/// Step 1b: the scheme (lowercased), the host and optional port of a string as written,
/// and what follows the authority.
fn split_authority(s: &str) -> Option<(&'static str, &str, Option<u16>, &str)> {
    let (scheme, rest) = if starts_with_ignore_case(s, "https://") {
        ("https", &s["https://".len()..])
    } else if starts_with_ignore_case(s, "http://") {
        ("http", &s["http://".len()..])
    } else {
        return None;
    };
    let (authority, rest) = match rest.find(['/', '?', '#']) {
        Some(i) => rest.split_at(i),
        None => (rest, ""),
    };
    let (host, port) = match authority.split_once(':') {
        Some((host, port)) => (host, Some(valid_port(port)?)),
        None => (authority, None),
    };
    valid_host(host).then_some((scheme, host, port, rest))
}

fn starts_with_ignore_case(s: &str, prefix: &str) -> bool {
    s.get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

fn valid_port(p: &str) -> Option<u16> {
    if p.is_empty() || p.len() > 5 || !is_digits(p) {
        return None;
    }
    p.parse::<u16>().ok().filter(|&n| n >= 1)
}

fn valid_host(h: &str) -> bool {
    !h.is_empty()
        && h.split('.').all(|label| {
            !label.is_empty()
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'-')
        })
}

fn is_digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|c| c.is_ascii_digit())
}

/// Steps 1 to 8.
fn resolve_raw(raw: &str, accepted: &HashSet<Origin>, account_id: &str) -> ResolvedUrl {
    // Step 1.
    if has_forbidden_byte(raw) {
        return ResolvedUrl::Invalid;
    }
    let Some((scheme, host, port, rest)) = split_authority(raw) else {
        return ResolvedUrl::Invalid;
    };
    let (path, fragment) = rest.split_once('#').unwrap_or((rest, ""));
    let path = path.split_once('?').map_or(path, |(path, _)| path);
    let bytes = path.as_bytes();
    for (i, &b) in bytes.iter().enumerate() {
        if b == b'%'
            && !(i + 2 < bytes.len()
                && bytes[i + 1].is_ascii_hexdigit()
                && bytes[i + 2].is_ascii_hexdigit())
        {
            return ResolvedUrl::Invalid;
        }
    }

    // Step 2.
    let origin = origin_key(scheme, host, port.unwrap_or_else(|| default_port(scheme)));
    if !accepted.contains(&origin) {
        return ResolvedUrl::Foreign;
    }

    // Step 3.
    if path.is_empty() || path == "/" {
        return ResolvedUrl::Unrecognized { account_id: None };
    }
    let path = path.strip_suffix('/').unwrap_or(path);
    let segments: Vec<&str> = path[1..].split('/').collect();
    for segment in &segments {
        let lower = segment.to_ascii_lowercase();
        let dots = lower.replace("%2e", ".");
        if segment.is_empty()
            || dots == "."
            || dots == ".."
            || lower.contains("%2f")
            || lower.contains("%5c")
        {
            return ResolvedUrl::Invalid;
        }
    }

    // Step 4: Fizzy's AccountSlug reads any digit run and writes it with to_s. Compared
    // as decimal strings, never parsed: a slug may be longer than any integer type.
    let slug = segments[0];
    if !is_digits(slug) {
        return ResolvedUrl::Unrecognized { account_id: None };
    }
    let account = slug.trim_start_matches('0');
    if account.is_empty() {
        return ResolvedUrl::Unrecognized { account_id: None };
    }
    if !is_digits(account_id) || account != account_id.trim_start_matches('0') {
        return ResolvedUrl::OtherAccount {
            account_id: account.to_owned(),
        };
    }

    // Step 5.
    let mut rest: Vec<&str> = segments[1..].to_vec();
    if let Some(last) = rest.last_mut() {
        *last = last.strip_suffix(".json").unwrap_or(last);
    }

    // Step 6. The table is unambiguous, so the first match is the only one.
    for route in RESOURCE_ROUTES {
        for pattern in route.paths {
            let Some(params) = match_path(pattern, &rest, route.labels) else {
                continue;
            };
            // Step 7.
            let anchor = fragment
                .strip_prefix("comment_")
                .filter(|id| is_fizzy_id(id))
                .map(str::to_owned);
            return ResolvedUrl::Resource(ResourceRef {
                kind: route.kind,
                operation: route.operation,
                account_id: account.to_owned(),
                params,
                anchor,
            });
        }
    }
    ResolvedUrl::Unrecognized {
        account_id: Some(account.to_owned()),
    }
}

/// Matches segments against one table path (step 6), returning the labels' values in the
/// operation's order.
fn match_path(pattern: &str, segments: &[&str], labels: &[Label]) -> Option<Vec<ResourceParam>> {
    let parts: Vec<&str> = pattern.split('/').collect();
    if parts.len() != segments.len() {
        return None;
    }
    let mut values: Vec<(&str, ParamValue)> = Vec::with_capacity(labels.len());
    for (part, segment) in parts.iter().zip(segments) {
        match part.strip_prefix('{').and_then(|p| p.strip_suffix('}')) {
            None if part == segment => {}
            None => return None,
            Some(name) => {
                let label = labels.iter().find(|l| l.name() == name)?;
                values.push((name, label.read(segment)?));
            }
        }
    }
    labels
        .iter()
        .map(|label| {
            let (_, value) = values.iter().find(|(name, _)| *name == label.name())?;
            Some(ResourceParam {
                name: label.name(),
                value: value.clone(),
            })
        })
        .collect()
}

/// Reads an integer label: ASCII digits, no leading zero, 1 to `max`.
fn resolved_int(s: &str, max: i64) -> Option<i64> {
    if s.is_empty() || s.len() > 19 || s.starts_with('0') || !is_digits(s) {
        return None;
    }
    s.parse::<i64>().ok().filter(|&n| n <= max)
}

/// Reads an id label: exactly 25 characters of `[0-9a-z]`.
fn is_fizzy_id(s: &str) -> bool {
    s.len() == FIZZY_ID_LENGTH
        && s.bytes()
            .all(|c| c.is_ascii_digit() || c.is_ascii_lowercase())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_kind_names_a_generated_route() {
        assert!(!RESOURCE_ROUTES.is_empty());
        for route in RESOURCE_ROUTES {
            assert!(
                crate::generated::routes::ROUTES
                    .iter()
                    .any(|r| r.id == route.operation),
                "{} names {}, which no route serves",
                route.kind.as_str(),
                route.operation
            );
        }
    }

    #[test]
    fn a_rewritten_ipv4_spelling_is_not_localhost() {
        let base = Url::parse("https://app.fizzy.do").unwrap_or_else(|_| unreachable!());
        assert!(accepted_origins(&base, &["http://127.0.0.1:3000"]).is_ok());
        assert!(accepted_origins(&base, &["http://127.1:3000"]).is_err());
        assert!(accepted_origins(&base, &["http://app.localhost"]).is_ok());
    }
}
