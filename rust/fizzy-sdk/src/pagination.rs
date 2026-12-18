//! Pages, the cursors between them, and the walks that read them all.

use std::ops::Deref;

use futures_util::Stream;
use futures_util::stream::{self, StreamExt};
use serde::de::DeserializeOwned;
use serde_json::Value;
use url::Url;

use crate::client::{Client, Response};
use crate::error::Error;
use crate::http::Method;
use crate::observability::OperationInfo;
use crate::operation::{Operation, RetryPolicy};
use crate::request_options::{Carried, RequestOptions};
use crate::security::is_same_origin;

/// One page of a paginated read, with the cursor Fizzy handed out for the next one.
///
/// The page derefs to its value, so `page.iter()` on a page of boards reads the same as it
/// would on the `Vec<Board>` itself.
#[derive(Debug, Clone)]
pub struct Page<T> {
    value: T,
    next_url: Option<Url>,
    next_cursor: Option<String>,
    total_count: Option<u64>,
    /// What the read that produced this page announced itself as, so the reads that walk
    /// on from it can say the same.
    info: OperationInfo,
    /// The retry policy the first page was read under, so every page after it is too.
    retry: Option<RetryPolicy>,
    /// The request options of the read that fetched it, which every page after it carries,
    /// whichever client reads that page.
    options: Carried,
}

/// What it takes to read the page after one already handed out: where it is, what the
/// read announces itself as, and the policy it goes under. Taken off a page so the page
/// itself can be yielded before the next is fetched.
#[derive(Debug, Clone)]
struct Cursor {
    next_url: Option<Url>,
    info: OperationInfo,
    retry: Option<RetryPolicy>,
    options: Carried,
}

impl<T> Page<T> {
    pub(crate) fn new(
        value: T,
        response: &Response,
        info: OperationInfo,
        retry: Option<RetryPolicy>,
    ) -> Page<T> {
        let next_url = next_target(response).and_then(Result::ok);
        Page::with_next(value, next_url, response, info, retry)
    }

    /// A page whose next URL has already been read off the response, and checked.
    fn with_next(
        value: T,
        next_url: Option<Url>,
        response: &Response,
        info: OperationInfo,
        retry: Option<RetryPolicy>,
    ) -> Page<T> {
        let next_cursor = next_url.as_ref().and_then(|url| {
            url.query_pairs()
                .find(|(name, _)| name == "page")
                .map(|(_, value)| value.into_owned())
        });
        let total_count = response
            .headers
            .get("x-total-count")
            .and_then(|value| value.to_str().ok())
            .and_then(total_count_of);
        Page {
            value,
            next_url,
            next_cursor,
            total_count,
            info,
            retry,
            options: Carried::default(),
        }
    }

    /// The page, carrying the request options of the read that fetched it.
    pub(crate) fn carrying(mut self, options: Carried) -> Page<T> {
        self.options = options;
        self
    }

    /// The request options the read that fetched this page carried, which the page after
    /// it carries too.
    pub fn request_options(&self) -> Option<&RequestOptions> {
        self.options.get()
    }

    fn cursor(&self) -> Cursor {
        Cursor {
            next_url: self.next_url.clone(),
            info: self.info.clone(),
            retry: self.retry.clone(),
            options: self.options.clone(),
        }
    }

    /// The page's contents, owned.
    pub fn into_inner(self) -> T {
        self.value
    }

    /// The page's contents.
    pub fn value(&self) -> &T {
        &self.value
    }

    /// The opaque cursor for the page after this one, to pass as `page` on the same read.
    pub fn next_page(&self) -> Option<&str> {
        self.next_cursor.as_deref()
    }

    /// The continuation for the page after this one: the absolute URL Fizzy's `Link`
    /// header named, resolved against the URL that answered, as a plain string. Persist it
    /// as is and hand it back to the page sibling of the read that produced it
    /// (`list_page` for `list`, ...) to read exactly that page. It is opaque: its form may
    /// change, and nothing but that sibling should read it. `None` on the last page.
    ///
    /// On a page from a `*_page` sibling it has already been checked against the origin
    /// the request was sent to; on a page from the walking `list` it has not. Either way,
    /// any continuation is checked again (absolute, on the configured base URL's origin)
    /// when it is passed to a sibling, before anything is sent.
    pub fn next(&self) -> Option<&str> {
        self.next_url.as_ref().map(Url::as_str)
    }

    /// The URL of the page after this one, as Fizzy's `Link` header named it.
    pub fn next_url(&self) -> Option<&Url> {
        self.next_url.as_ref()
    }

    /// Whether Fizzy named a page after this one.
    pub fn has_next(&self) -> bool {
        self.next_url.is_some()
    }

    /// The `X-Total-Count` header, when the read carried one.
    pub fn total_count(&self) -> Option<u64> {
        self.total_count
    }

    /// The same page with its contents transformed.
    pub fn map<U>(self, f: impl FnOnce(T) -> U) -> Page<U> {
        Page {
            value: f(self.value),
            next_url: self.next_url,
            next_cursor: self.next_cursor,
            total_count: self.total_count,
            info: self.info,
            retry: self.retry,
            options: self.options,
        }
    }
}

impl<T> Deref for Page<T> {
    type Target = T;

    fn deref(&self) -> &T {
        &self.value
    }
}

impl Client {
    /// Reads the page after the given one, or `None` when Fizzy named no next page. A
    /// `Link` header pointing off the Fizzy origin is refused rather than followed. The
    /// read announces itself as the operation the first page came from and is sent under
    /// the same retry policy and the same request options, so a whole walk shows up as one
    /// thing and is retried as one. The options are the page's, not this client's: a walk
    /// is one call, whichever client reads its pages.
    pub async fn next_page<T: DeserializeOwned>(
        &self,
        page: &Page<T>,
    ) -> Result<Option<Page<T>>, Error> {
        self.page_after(&page.cursor()).await
    }

    async fn page_after<T: DeserializeOwned>(
        &self,
        cursor: &Cursor,
    ) -> Result<Option<Page<T>>, Error> {
        match &cursor.next_url {
            None => Ok(None),
            Some(next) => {
                require_same_origin_next(next, self.base_url())?;
                let mut operation = Operation::at(Method::GET, next.clone());
                operation.info(cursor.info.clone());
                if let Some(retry) = &cursor.retry {
                    operation.retry(retry.clone());
                }
                operation.options = cursor.options.clone();
                self.send_page(operation).await.map(Some)
            }
        }
    }

    /// Reads every page after the first, up to the client's page limit, calling `visit`
    /// with each one. Stops early when `visit` answers `false`.
    pub async fn each_page<T: DeserializeOwned>(
        &self,
        first: Page<T>,
        mut visit: impl FnMut(&Page<T>) -> bool,
    ) -> Result<(), Error> {
        let mut page = first;
        let mut count = 1;
        while visit(&page) && count < self.max_pages() {
            match self.next_page(&page).await? {
                Some(next) => page = next,
                None => break,
            }
            count += 1;
        }
        Ok(())
    }

    /// The first page and every one after it, read lazily as the stream is polled, up to
    /// the client's page limit. A page in hand is yielded before the next is fetched, so a
    /// consumer that stops early never pays for a page it did not read, and a page that
    /// fails to read ends the stream with its error after the ones before it.
    pub fn pages<'a, T: DeserializeOwned + 'a>(
        &'a self,
        first: Page<T>,
    ) -> impl Stream<Item = Result<Page<T>, Error>> + 'a {
        let max_pages = self.max_pages();
        stream::try_unfold(
            (Some(first), None::<Cursor>, 0usize),
            move |(pending, cursor, read)| async move {
                let page = match (pending, cursor) {
                    (Some(page), _) => page,
                    (None, Some(cursor)) if read < max_pages => {
                        match self.page_after(&cursor).await? {
                            Some(page) => page,
                            None => return Ok(None),
                        }
                    }
                    (None, _) => return Ok(None),
                };
                let cursor = page.cursor();
                Ok(Some((page, (None, Some(cursor), read + 1))))
            },
        )
    }

    /// Every item on every page, read lazily as the stream is polled.
    pub fn items<'a, T: DeserializeOwned + 'a>(
        &'a self,
        first: Page<Vec<T>>,
    ) -> impl Stream<Item = Result<T, Error>> + 'a {
        self.pages(first).flat_map(|page| match page {
            Ok(page) => stream::iter(page.into_inner().into_iter().map(Ok)).left_stream(),
            Err(error) => stream::once(async move { Err(error) }).right_stream(),
        })
    }

    /// Reads a paginated path to its end and hands back the items of every page as one
    /// list. Each page has to decode as a JSON array. Use this for the paths the model
    /// does not cover; a modelled read walks with [`Client::each_page`] or
    /// [`Client::pages`], which keep the records typed.
    pub async fn get_all(&self, path: &str) -> Result<Vec<Value>, Error> {
        self.get_all_with_limit(path, 0).await
    }

    /// Reads a paginated path until `limit` items are in hand, or to its end when `limit`
    /// is zero. The last page is trimmed to land on exactly `limit`.
    pub async fn get_all_with_limit(&self, path: &str, limit: usize) -> Result<Vec<Value>, Error> {
        let operation = self.raw(Method::GET, path)?;
        self.collect_all(operation, limit).await
    }

    pub(crate) async fn collect_all(
        &self,
        mut operation: Operation,
        limit: usize,
    ) -> Result<Vec<Value>, Error> {
        let started_at = self.url_for(&operation)?;
        let retry = operation.retry.clone();
        let options = operation.options.clone();
        let mut collected: Vec<Value> = Vec::new();
        let mut pages = 0;

        loop {
            let response = self.execute(operation).await?;
            collected.extend(response.json::<Vec<Value>>()?);
            pages += 1;

            if limit > 0 && collected.len() >= limit {
                collected.truncate(limit);
                break;
            }
            match Client::next_page_url(&response, &started_at)? {
                Some(next) if pages < self.max_pages() => {
                    operation = Operation::at(Method::GET, next);
                    if let Some(retry) = &retry {
                        operation.retry(retry.clone());
                    }
                    operation.options = options.clone();
                }
                Some(_) => {
                    crate::trace::warn(&format!("pagination capped at {} pages", self.max_pages()));
                    break;
                }
                None => break,
            }
        }
        Ok(collected)
    }

    /// The page after this one, as the `Link` header named it, resolved against the answer
    /// it came in. A target off the origin the walk started on is refused rather than
    /// followed: the header is the server's to write, and following it would carry the
    /// credentials somewhere they were never meant to go. The walk in [`Client::get_all`]
    /// and the page siblings both read the next page here, so they cannot disagree about it.
    fn next_page_url(response: &Response, started_at: &Url) -> Result<Option<Url>, Error> {
        match next_target(response) {
            None => Ok(None),
            Some(next) => {
                let next = next?;
                require_same_origin_next(&next, started_at)?;
                Ok(Some(next))
            }
        }
    }

    /// One page of a `Link`-paginated read, and the continuation for the page after it:
    /// what every generated `*_page` sibling sends through. Exactly one request, never
    /// followed, plus the retries its policy allows.
    ///
    /// With no continuation, or an empty one, it sends `operation`: the first request the
    /// walking method sends. With one, it sends a GET to the continuation verbatim instead,
    /// announced as `operation` and under its retry policy; `operation`'s query is not
    /// carried over, since the continuation holds the query of the read it continues, so a
    /// required query parameter the sibling was not given is refused only on a first page.
    /// A continuation that is not an absolute URL on the configured base URL's origin, or
    /// whose path is not the path of `operation`'s own first request, is refused with a
    /// usage error before anything is sent, and so is a `Link` naming a next page that does
    /// not resolve or resolves off the request's origin.
    pub(crate) async fn read_page<T: DeserializeOwned>(
        &self,
        operation: Operation,
        continuation: Option<&str>,
    ) -> Result<Page<T>, Error> {
        let operation = self.continue_at(operation, continuation)?;
        let requested = self.url_for(&operation)?;
        let info = operation.info.clone();
        let retry = Some(self.policy_for(&operation));
        let options = operation.options.clone();
        let response = self.execute(operation).await?;
        let next_url = Client::next_page_url(&response, &requested)?;
        Ok(
            Page::with_next(response.json::<T>()?, next_url, &response, info, retry)
                .carrying(options),
        )
    }

    /// The request a page read sends: `operation` itself for the first page, or a GET to
    /// the continuation once it has been checked as an absolute URL on the configured origin
    /// whose path is the path of `operation`'s own first request.
    fn continue_at(
        &self,
        operation: Operation,
        continuation: Option<&str>,
    ) -> Result<Operation, Error> {
        match continuation.filter(|continuation| !continuation.is_empty()) {
            None if !operation.missing_query.is_empty() => Err(Error::usage(format!(
                "{} needs {} for its first page; pass a continuation to read a later one",
                operation.id,
                operation.missing_query.join(", ")
            ))),
            None => Ok(operation),
            Some(continuation) => {
                let url = Url::parse(continuation)
                    .ok()
                    .filter(Url::has_host)
                    .ok_or_else(|| Error::usage("page continuation is not an absolute URL"))?;
                if !is_same_origin(&url, self.base_url()) {
                    return Err(Error::usage(format!(
                        "page continuation points to a different origin than the base URL: {}",
                        url.origin().ascii_serialization()
                    )));
                }
                // The first request this call would send, built by the code that sends it: a
                // continuation saved from another operation, another account or another
                // record names another path, and is not read as if it answered this call.
                // The paths compare as the URL parser serializes them, percent-encoding kept.
                // Neither path goes into the message: a continuation is the caller's to keep.
                let first = self.url_for(&operation)?;
                if url.path() != first.path() {
                    return Err(Error::usage(format!(
                        "page continuation is for another path than the one {} builds from these parameters",
                        operation.id
                    )));
                }
                let mut next = Operation::at(Method::GET, url);
                next.info(operation.info.clone());
                next.retry(self.policy_for(&operation));
                next.options = operation.options;
                Ok(next)
            }
        }
    }
}

/// `X-Total-Count` as a count: a non-negative decimal integer once surrounding whitespace is
/// trimmed. Anything else (a sign, a fraction, a value past `u64`) reads as no count.
fn total_count_of(value: &str) -> Option<u64> {
    let value = value.trim();
    if !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit()) {
        value.parse().ok()
    } else {
        None
    }
}

/// The response's `rel="next"` target, resolved against the URL that answered (after any
/// redirect); an error when the target does not resolve. Every reader of a next page
/// starts here.
fn next_target(response: &Response) -> Option<Result<Url, Error>> {
    crate::client::joined(&response.headers, &crate::http::header::LINK)
        .as_deref()
        .and_then(next_link)
        .map(|target| response.url.join(&target).map_err(Error::from))
}

/// A next page off the origin it is checked against (another host, another port, or
/// another scheme) is refused, whether a walk is about to follow it or a page read is about
/// to hand it out. The refusal names the Link's origin only, as a refused redirect does:
/// the server chooses the URL, and its path and query can carry anything.
fn require_same_origin_next(next: &Url, origin: &Url) -> Result<(), Error> {
    if is_same_origin(next, origin) {
        Ok(())
    } else {
        Err(Error::usage(format!(
            "pagination Link header points to a different origin: {}",
            next.origin().ascii_serialization()
        )))
    }
}

/// The target of the `rel="next"` link in an RFC 8288 `Link` header. Targets are read
/// between angle brackets, so commas inside a URL do not split it, and `rel` is a
/// space-separated set matched case-insensitively.
pub fn next_link(header: &str) -> Option<String> {
    let mut remaining = header;
    while let Some(start) = remaining.find('<') {
        let after_start = &remaining[start + 1..];
        let end = after_start.find('>')?;
        let target = &after_start[..end];
        let rest = &after_start[end + 1..];
        let params_end = rest.find('<').unwrap_or(rest.len());
        // The link-values are comma-separated, so the parameters of this one end at the
        // comma before the next `<`, however the header is spaced.
        let params = rest[..params_end].trim().trim_end_matches(',');
        if link_is_next(params) {
            return Some(target.to_string());
        }
        remaining = &rest[params_end..];
    }
    None
}

fn link_is_next(params: &str) -> bool {
    params.split(';').any(|param| {
        let mut parts = param.splitn(2, '=');
        let name = parts.next().unwrap_or_default().trim();
        let value = parts.next().unwrap_or_default().trim().trim_matches('"');
        name.eq_ignore_ascii_case("rel")
            && value
                .split_whitespace()
                .any(|rel| rel.eq_ignore_ascii_case("next"))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_next_link_among_others() {
        let header = r#"<https://fizzy.do/999/boards.json?page=1>; rel="prev", <https://fizzy.do/999/boards.json?page=3>; rel="next""#;
        assert_eq!(
            next_link(header).as_deref(),
            Some("https://fizzy.do/999/boards.json?page=3")
        );
    }

    #[test]
    fn finds_the_next_link_whichever_order_the_relations_come_in() {
        assert_eq!(
            next_link(r#"</p2>; rel="next", </p9>; rel="last""#).as_deref(),
            Some("/p2")
        );
        assert_eq!(
            next_link(r#"</p9>; rel="last",</p2>; rel="next""#).as_deref(),
            Some("/p2")
        );
        assert_eq!(next_link(r#"</p9>; rel="last", </p1>; rel="first""#), None);
    }

    #[test]
    fn total_count_reads_only_plain_decimal_integers() {
        assert_eq!(total_count_of(" 42 "), Some(42));
        assert_eq!(total_count_of("0"), Some(0));
        for value in [
            "",
            "+42",
            "-1",
            "4.2",
            "42abc",
            "0x2a",
            "99999999999999999999999",
        ] {
            assert_eq!(total_count_of(value), None, "{value:?}");
        }
    }

    #[test]
    fn matches_rel_sets_and_case() {
        assert_eq!(
            next_link(r#"</x?page=2>; REL="prev next""#).as_deref(),
            Some("/x?page=2")
        );
        assert_eq!(next_link(r#"</x?page=2>; rel="last""#), None);
        assert_eq!(next_link(""), None);
    }
}
