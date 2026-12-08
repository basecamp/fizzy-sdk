//! The one-call upload: [`UploadsService::upload`] puts a file into Fizzy's Active Storage
//! and answers what rich text and a card's image name it by.
//!
//! It makes two requests. The first is the generated `CreateDirectUpload`, sent through the
//! client like any operation: credentials, the caller's request options, hooks, and its own
//! retry policy (it is sent once). The second, the *storage hop*, PUTs the bytes to the
//! `direct_upload.url` that create answered, with exactly the `direct_upload.headers` it
//! answered. That URL authenticates the PUT by itself — a presigned S3 URL on Fizzy SaaS, a
//! signed Disk-service token on a self-hosted Fizzy, which sits on the API's own origin — so
//! the PUT never goes through the client's auth strategy, its executor, its [`HttpClient`],
//! its request options or its hooks, and carries no `Authorization` or `Cookie`, on any
//! origin. The URL is itself a credential until it expires, so nothing the SDK renders
//! (an error, a `Debug`, a log line) names more of it than its origin.
//!
//! Departures from basecamp-sdk's `attachments.upload`, which this ports: Fizzy has no API
//! route for the PUT (there is no `UploadDirectUpload` operation), so the composite follows
//! `direct_upload.url` where basecamp's never does; the checksum is required at create, so
//! every source is hashed before anything is sent; there is no 24-hour window and no 507
//! hint; and the result is an [`UploadedFile`] whose tag is `<action-text-attachment>`.
//!
//! [`HttpClient`]: crate::http::HttpClient

use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

use bytes::Bytes;
use futures_util::{Stream, StreamExt, stream};
use tokio::io::AsyncReadExt;
use url::Url;

pub use crate::generated::services::uploads::UploadsService;

use crate::client::Client;
use crate::error::{Error, ErrorCode, retry_after_seconds};
use crate::executor::ByteStream;
use crate::generated::types::{CreateDirectUploadRequestContent, DirectUpload, DirectUploadBlob};
use crate::http::header::{CONTENT_LENGTH, USER_AGENT};
use crate::http::{Body, HeaderMap, HeaderName, HeaderValue, Method, Request, StatusCode};
use crate::request_options::RequestOptions;
use crate::security::require_secure_endpoint;

/// The hint a 403 from the storage PUT carries.
pub const UPLOAD_REFUSED_HINT: &str = "The storage service refused the upload: its URL has expired, or the request didn't match the size, type or checksum it was made for. Start a new upload.";
/// The hint a 404 from the storage PUT carries.
pub const UPLOAD_EXPIRED_HINT: &str =
    "The upload's URL has expired or was never valid. Start a new upload.";
/// The hint a 422 from the storage PUT carries.
pub const UPLOAD_MISMATCH_HINT: &str =
    "The file sent didn't match the size, type or checksum its upload was created with.";

/// The content type when neither the caller nor the filename's extension names one.
const FALLBACK_CONTENT_TYPE: &str = "application/octet-stream";

/// How big a piece of a source is read at a time, to hash it and to send it.
const CHUNK: usize = 64 * 1024;

/// Headers the storage PUT never takes from `direct_upload.headers`: the transport frames
/// the request itself, and `Content-Length` is the SDK's exact count.
const FRAMING: [&str; 4] = ["host", "content-length", "transfer-encoding", "connection"];

/// The storage answers that are resent. The request names its bytes by `Content-MD5` and
/// the blob's key is fixed at create, so a resend stores the same file.
const RESENT: [u16; 4] = [429, 502, 503, 504];

type Opener = Arc<dyn Fn() -> ByteStream + Send + Sync>;
type Progress = Arc<dyn Fn(u64, u64) + Send + Sync>;

/// Where the bytes of an [`UploadsService::upload`] come from. Each is read at least twice
/// (once to hash it before the create, then once per attempt of the PUT), so a stream that
/// can be read only once is not a source: pass a factory that opens it afresh.
#[derive(Clone)]
pub struct UploadSource(Source);

#[derive(Clone)]
enum Source {
    Bytes(Bytes),
    File(PathBuf),
    Stream { open: Opener, length: Option<u64> },
}

impl UploadSource {
    /// Bytes held in memory. The upload needs a filename for them.
    pub fn bytes(bytes: impl Into<Bytes>) -> UploadSource {
        UploadSource(Source::Bytes(bytes.into()))
    }

    /// A file on disk, read in pieces as it is hashed and sent, never held whole. Its name
    /// is the upload's default filename, and its size when the upload starts the declared
    /// byte size; a file whose size changes before it is hashed is a `usage` error.
    pub fn file(path: impl Into<PathBuf>) -> UploadSource {
        UploadSource(Source::File(path.into()))
    }

    /// A stream the SDK opens with `open`: once to hash it before the create, then once
    /// per attempt of the PUT, so a resend starts again from byte zero. Each opening must
    /// yield the same bytes; `length` is their exact count. A stream given `None`, one that
    /// yields another count when hashed, or one that yields nothing when opened again (a
    /// one-shot stream behind a factory) is a `usage` error before any request; an opening
    /// for the PUT that yields other bytes is a `usage` error before its last byte is sent.
    /// The upload needs a filename for it.
    pub fn stream<F, S>(length: Option<u64>, open: F) -> UploadSource
    where
        F: Fn() -> S + Send + Sync + 'static,
        S: Stream<Item = Result<Bytes, std::io::Error>> + Send + 'static,
    {
        UploadSource(Source::Stream {
            open: Arc::new(move || Box::pin(open()) as ByteStream),
            length,
        })
    }
}

/// Never shows the bytes.
impl fmt::Debug for UploadSource {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.0 {
            Source::Bytes(bytes) => f
                .debug_tuple("UploadSource::Bytes")
                .field(&bytes.len())
                .finish(),
            Source::File(path) => f.debug_tuple("UploadSource::File").field(path).finish(),
            Source::Stream { length, .. } => f
                .debug_struct("UploadSource::Stream")
                .field("length", length)
                .finish_non_exhaustive(),
        }
    }
}

/// The optional parts of an [`UploadsService::upload`].
#[derive(Clone, Default)]
pub struct UploadOptions {
    filename: Option<String>,
    content_type: Option<String>,
    on_progress: Option<Progress>,
}

impl UploadOptions {
    /// No filename, content type or progress callback.
    pub fn new() -> UploadOptions {
        UploadOptions::default()
    }

    /// The file's name. Defaults to a file source's name; required for bytes or a stream.
    /// An empty name counts as none.
    #[must_use]
    pub fn filename(mut self, filename: impl Into<String>) -> UploadOptions {
        self.filename = Some(filename.into());
        self
    }

    /// The file's content type. Defaults to the type the filename's extension names, else
    /// `application/octet-stream`. An empty type counts as none.
    #[must_use]
    pub fn content_type(mut self, content_type: impl Into<String>) -> UploadOptions {
        self.content_type = Some(content_type.into());
        self
    }

    /// Upload progress during the PUT: bytes sent so far, and the total. Reported as the
    /// transport reads each piece of the body, from 0 at the start of each attempt, so a
    /// resent PUT starts again from 0; and once with `(total, total)` when the PUT has
    /// answered, if the reports had not reached the total by then. A callback that panics
    /// is ignored.
    #[must_use]
    pub fn on_progress(
        mut self,
        on_progress: impl Fn(u64, u64) + Send + Sync + 'static,
    ) -> UploadOptions {
        self.on_progress = Some(Arc::new(on_progress));
        self
    }
}

impl fmt::Debug for UploadOptions {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("UploadOptions")
            .field("filename", &self.filename)
            .field("content_type", &self.content_type)
            .field("on_progress", &self.on_progress.is_some())
            .finish()
    }
}

/// A file Fizzy's Active Storage holds: what the create answered, with the filename,
/// content type and size the upload sent where the answer omits them.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[non_exhaustive]
pub struct UploadedFile {
    /// The blob's signed id: what a card's image takes.
    pub signed_id: String,
    /// The sgid rich text embeds the file by; see [`UploadedFile::rich_text_tag`].
    pub attachable_sgid: String,
    /// The file's name.
    pub filename: String,
    /// The file's content type.
    pub content_type: String,
    /// The file's size in bytes.
    pub byte_size: u64,
}

impl UploadedFile {
    /// The `<action-text-attachment>` tag that embeds this file in a rich-text body (a card
    /// description, a comment), with a `caption` attribute when one is given, each value
    /// escaped for an HTML attribute.
    pub fn rich_text_tag(&self, caption: Option<&str>) -> String {
        let caption = caption
            .map(|caption| format!(" caption=\"{}\"", escape_attribute(caption)))
            .unwrap_or_default();
        format!(
            "<action-text-attachment sgid=\"{}\"{caption}></action-text-attachment>",
            escape_attribute(&self.attachable_sgid)
        )
    }
}

fn escape_attribute(value: &str) -> String {
    let mut escaped = String::with_capacity(value.len());
    for character in value.chars() {
        match character {
            '&' => escaped.push_str("&amp;"),
            '<' => escaped.push_str("&lt;"),
            '>' => escaped.push_str("&gt;"),
            '"' => escaped.push_str("&quot;"),
            '\'' => escaped.push_str("&#39;"),
            other => escaped.push(other),
        }
    }
    escaped
}

/// The content type a filename's extension names, from a small table of the types people
/// attach; `None` for anything else. A `match`, so only the table's own entries answer.
fn content_type_for(filename: &str) -> Option<&'static str> {
    let extension = Path::new(filename)
        .extension()?
        .to_str()?
        .to_ascii_lowercase();
    Some(match extension.as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "heic" => "image/heic",
        "heif" => "image/heif",
        "bmp" => "image/bmp",
        "tif" | "tiff" => "image/tiff",
        "ico" => "image/vnd.microsoft.icon",
        "pdf" => "application/pdf",
        "txt" => "text/plain",
        "md" => "text/markdown",
        "csv" => "text/csv",
        "html" | "htm" => "text/html",
        "css" => "text/css",
        "rtf" => "application/rtf",
        "json" => "application/json",
        "xml" => "application/xml",
        "zip" => "application/zip",
        "gz" => "application/gzip",
        "tar" => "application/x-tar",
        "doc" => "application/msword",
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xls" => "application/vnd.ms-excel",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "ppt" => "application/vnd.ms-powerpoint",
        "pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "key" => "application/vnd.apple.keynote",
        "numbers" => "application/vnd.apple.numbers",
        "pages" => "application/vnd.apple.pages",
        "mp3" => "audio/mpeg",
        "m4a" => "audio/mp4",
        "wav" => "audio/wav",
        "mp4" => "video/mp4",
        "m4v" => "video/x-m4v",
        "mov" => "video/quicktime",
        "webm" => "video/webm",
        _ => return None,
    })
}

/// The filename and exact byte size an upload declares, or the `usage` error that stops it
/// before any request.
async fn name_and_size(
    source: &UploadSource,
    filename: Option<String>,
) -> Result<(String, u64), Error> {
    Ok(match &source.0 {
        Source::Bytes(bytes) => (
            filename.ok_or_else(|| Error::usage("an upload of bytes needs a filename"))?,
            bytes.len() as u64,
        ),
        Source::File(path) => {
            let metadata = tokio::fs::metadata(path).await.map_err(|error| {
                Error::usage(format!("{} could not be read: {error}", path.display()))
            })?;
            if !metadata.is_file() {
                return Err(Error::usage(format!(
                    "{} is not a file to upload",
                    path.display()
                )));
            }
            let filename = match filename {
                Some(filename) => filename,
                None => path
                    .file_name()
                    .and_then(|name| name.to_str())
                    .filter(|name| !name.is_empty())
                    .map(ToString::to_string)
                    .ok_or_else(|| {
                        Error::usage(format!("{} names no file to upload", path.display()))
                    })?,
            };
            (filename, metadata.len())
        }
        Source::Stream { length, .. } => (
            filename.ok_or_else(|| Error::usage("an upload of a stream needs a filename"))?,
            length.ok_or_else(|| {
                Error::usage("an upload of a stream needs its exact length in bytes")
            })?,
        ),
    })
}

/// The source's `Content-MD5` (RFC 1864), read once apart from the PUT, so the read
/// reports no progress; and, for a stream, its second opening, already started, for the
/// PUT's first attempt. Reading it is also where the declared size is held to: a file that
/// changed size since it was measured, or a stream that yields another count, is a `usage`
/// error, as is a stream that yields nothing when opened again (one that reads only once),
/// all before any request.
async fn digest(
    source: &UploadSource,
    byte_size: u64,
) -> Result<(String, Option<ByteStream>), Error> {
    let mut md5 = crate::checksum::Md5::new();
    let mut held = None;
    match &source.0 {
        Source::Bytes(bytes) => md5.update(bytes),
        Source::File(path) => {
            let unreadable = |error: std::io::Error| {
                Error::usage(format!("{} could not be read: {error}", path.display()))
            };
            let mut file = tokio::fs::File::open(path).await.map_err(unreadable)?;
            let mut buffer = vec![0; CHUNK];
            let mut read: u64 = 0;
            loop {
                let got = file.read(&mut buffer).await.map_err(unreadable)?;
                if got == 0 {
                    break;
                }
                md5.update(&buffer[..got]);
                read += got as u64;
            }
            if read != byte_size {
                return Err(Error::usage(format!(
                    "{} changed size while it was read for upload: {byte_size} bytes, then {read}",
                    path.display()
                )));
            }
        }
        Source::Stream { open, .. } => {
            let mut stream = open();
            let mut read: u64 = 0;
            while let Some(chunk) = stream.next().await {
                let chunk = chunk.map_err(|error| {
                    Error::usage(format!("the upload's stream could not be read: {error}"))
                })?;
                md5.update(&chunk);
                read += chunk.len() as u64;
            }
            if read != byte_size {
                return Err(Error::usage(format!(
                    "the upload's stream yielded {read} bytes, not the {byte_size} its length declares"
                )));
            }
            if byte_size > 0 {
                held = Some(reopened(open).await?);
            }
        }
    }
    Ok((crate::checksum::content_md5(&md5.finish()), held))
}

/// A stream opened a second time and read up to its first byte, so a factory that hands
/// out a stream it can read only once is refused before the create rather than after it.
/// Answers the stream from that first byte on.
async fn reopened(open: &Opener) -> Result<ByteStream, Error> {
    let mut stream = open();
    loop {
        match stream.next().await {
            None => {
                return Err(Error::usage(
                    "the upload's stream yielded nothing when opened a second time: it is hashed before it is sent, so a stream that can be read only once cannot be uploaded; pass a factory that opens it afresh",
                ));
            }
            Some(Err(error)) => {
                return Err(Error::usage(format!(
                    "the upload's stream could not be opened a second time: {error}"
                )));
            }
            Some(Ok(chunk)) if chunk.is_empty() => {}
            Some(Ok(chunk)) => {
                return Ok(Box::pin(
                    stream::once(async move { Ok(chunk) }).chain(stream),
                ));
            }
        }
    }
}

/// Where the PUT goes, from a create's answer checked before anything is sent to it.
struct StorageTarget {
    url: Url,
    /// The URL's origin: the most of it anything renders.
    origin: String,
    headers: Vec<(HeaderName, HeaderValue)>,
}

/// The origin alone: the URL is a credential.
impl fmt::Debug for StorageTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("StorageTarget")
            .field("origin", &self.origin)
            .finish_non_exhaustive()
    }
}

/// Checks a create's answer before any PUT. A blob without a `signed_id`,
/// `attachable_sgid` or `direct_upload.url` is an `api_error`. A URL that isn't absolute,
/// carries userinfo, or would carry the bytes and its signature in the clear is a `usage`
/// error naming `direct_upload.url` and at most its origin: plain HTTP passes only where
/// the client's own rule for its base URL ([`require_secure_endpoint`]) lets it, so the
/// development hosts that rule admits extend to this too.
fn storage_target(created: &DirectUpload) -> Result<StorageTarget, Error> {
    let missing = |field: &str| {
        Error::new(
            ErrorCode::ApiError,
            format!("the direct upload Fizzy created has no {field}"),
        )
    };
    if created.signed_id.is_empty() {
        return Err(missing("signed_id"));
    }
    if created.attachable_sgid.is_empty() {
        return Err(missing("attachable_sgid"));
    }
    if created.direct_upload.url.is_empty() {
        return Err(missing("direct_upload.url"));
    }
    // The parser's error names what failed, never its input.
    let mut url = Url::parse(&created.direct_upload.url).map_err(|error| {
        Error::usage(format!("direct_upload.url is not an absolute URL: {error}"))
    })?;
    let origin = url.origin().ascii_serialization();
    if !url.username().is_empty() || url.password().is_some() {
        return Err(Error::usage(format!(
            "direct_upload.url carries userinfo; refusing to send the file to {origin}"
        )));
    }
    if require_secure_endpoint(&url).is_err() {
        return Err(Error::usage(format!(
            "direct_upload.url must use HTTPS; refusing to send the file to {origin}"
        )));
    }
    url.set_fragment(None);
    let mut headers = Vec::with_capacity(created.direct_upload.headers.len());
    for (name, value) in &created.direct_upload.headers {
        if FRAMING
            .iter()
            .any(|framing| name.eq_ignore_ascii_case(framing))
        {
            continue;
        }
        let name = HeaderName::from_bytes(name.as_bytes()).map_err(|_| {
            Error::new(
                ErrorCode::ApiError,
                "direct_upload.headers names something that is not a header name",
            )
        })?;
        // The value is never rendered: a storage service may sign one.
        let value = HeaderValue::from_str(value).map_err(|_| {
            Error::new(
                ErrorCode::ApiError,
                "direct_upload.headers gives a header a value that is not a header value",
            )
        })?;
        headers.push((name, value));
    }
    Ok(StorageTarget {
        url,
        origin,
        headers,
    })
}

/// The create's failure as the upload returns it. A create answered 2xx whose body would
/// not decode becomes fixed text, its status and its request id: the decoder's own words can
/// quote a value of the answer, the signed URL among them. Any other failure is the SDK's
/// usual one for the create, which comes before there is a URL.
fn create_failed(error: Error) -> Error {
    match error.http_status() {
        Some(status) if (200..300).contains(&status) => {
            let rebuilt = Error::api(status, "the direct upload Fizzy created could not be read");
            match error.request_id() {
                Some(request_id) => rebuilt.with_request_id(request_id),
                None => rebuilt,
            }
        }
        _ => error,
    }
}

/// Calls the progress callback, ignoring a panic in it.
fn report(on_progress: Option<&Progress>, sent: u64, total: u64) {
    if let Some(on_progress) = on_progress {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            on_progress(sent, total);
        }));
    }
}

/// The error a storage answer other than a 2xx maps to: the SDK's usual mapping of its
/// status, but no part of its body (a storage service's error can quote the signed query it
/// refused), and the hint the status carries. A redirect is never followed: the storage
/// host doesn't choose another destination for the bytes.
fn storage_error(status: StatusCode, headers: &HeaderMap) -> Error {
    let error = match status.as_u16() {
        300..=399 => Error::api(
            status.as_u16(),
            format!("the storage service answered {status}, and an upload follows no redirect"),
        ),
        // The usual mapping reads a refused write as a token short of scope, and the
        // storage hop carries no token.
        403 => Error::forbidden("Access denied"),
        _ => Error::from_response(status, &Method::PUT, headers, &[]),
    };
    let error = match headers
        .get("x-request-id")
        .and_then(|value| value.to_str().ok())
    {
        Some(request_id) if error.request_id().is_none() => error.with_request_id(request_id),
        _ => error,
    };
    match status.as_u16() {
        403 => error.with_hint(UPLOAD_REFUSED_HINT),
        404 => error.with_hint(UPLOAD_EXPIRED_HINT),
        422 => error.with_hint(UPLOAD_MISMATCH_HINT),
        _ => error,
    }
}

/// A storage transport's failure, rebuilt from fixed text, the URL's origin and its
/// classification (timeout, network, status, retryable): the transport's own words may
/// carry the URL it failed on, or the storage's answer, so none of them are kept. The
/// shipped client strips the URL too, but its error's cause chain is not the SDK's to vouch
/// for.
fn projected(error: &Error, origin: &str) -> Error {
    let message = format!("the upload to {origin} failed");
    if error.is_timeout() {
        return Error::network_timeout(format!("{message}: timed out"));
    }
    let rebuilt = if error.code() == ErrorCode::Network {
        Error::new(ErrorCode::Network, "Network error").with_hint(message)
    } else {
        Error::new(error.code(), message)
    };
    let rebuilt = match error.http_status() {
        Some(status) => rebuilt.with_status(status),
        None => rebuilt,
    };
    if error.is_retryable() {
        rebuilt.retryable()
    } else {
        rebuilt
    }
}

/// The PUT's body for one attempt: a stream over the source from its first byte.
async fn opened(source: &Source, held: Option<ByteStream>) -> Result<ByteStream, Error> {
    if let Some(held) = held {
        return Ok(held);
    }
    Ok(match source {
        Source::Bytes(bytes) => {
            let pieces: Vec<Result<Bytes, std::io::Error>> = (0..bytes.len())
                .step_by(CHUNK)
                .map(|start| Ok(bytes.slice(start..bytes.len().min(start + CHUNK))))
                .collect();
            Box::pin(stream::iter(pieces))
        }
        Source::File(path) => {
            let file = tokio::fs::File::open(path).await.map_err(|error| {
                Error::usage(format!("{} could not be read: {error}", path.display()))
            })?;
            Box::pin(stream::try_unfold(file, |mut file| async move {
                let mut buffer = bytes::BytesMut::with_capacity(CHUNK);
                let read = file.read_buf(&mut buffer).await?;
                Ok::<_, std::io::Error>((read > 0).then(|| (buffer.freeze(), file)))
            }))
        }
        Source::Stream { open, .. } => open(),
    })
}

/// The `usage` error of a source that, read for the PUT, yielded other bytes than it did
/// when it was hashed for the create.
const SOURCE_CHANGED: &str = "the upload's source yielded other bytes when it was sent than when it was hashed for the create (a file that changed, or a stream whose openings differ); start a new upload";

/// The `api_error` of a storage service that answered 2xx before the PUT's body was read to
/// its end and checked: such an answer can't vouch for the bytes, so it is no upload.
const EARLY_ANSWER: &str = "the storage service answered before the upload's bytes were all sent and checked; start a new upload";

/// What one attempt's body is held to, and where it reports.
struct Checked {
    byte_size: u64,
    checksum: String,
    sent: Arc<AtomicU64>,
    changed: Arc<AtomicBool>,
    /// Set once the source has ended at the declared size with the declared digest, before
    /// the last piece is handed to the transport: only then can a 2xx be about these bytes.
    verified: Arc<AtomicBool>,
    progress: Option<Progress>,
}

/// The PUT's body for one attempt, held to the bytes the create named. A piece past the
/// declared size, a piece that completes another digest, or an end short of the size fails
/// the body there and sets `changed`. The piece that completes the size is held until the
/// source reports its end, so a source that grew (its old bytes, then more in a later piece)
/// fails too, even against a transport that would stop reading at `Content-Length`: the
/// transport never has the whole body until the source has been read to its end. Counts and
/// reports progress as pieces are handed to the transport.
fn checked(
    body: ByteStream,
    check: Checked,
) -> impl Stream<Item = Result<Bytes, Error>> + Send + 'static {
    struct State {
        body: Option<ByteStream>,
        check: Checked,
        md5: Option<crate::checksum::Md5>,
        read: u64,
        held: Option<Bytes>,
    }

    /// The body's failure; the state, its source dropped, ends the stream after it.
    fn failed(mut state: State) -> (Result<Bytes, Error>, State) {
        state.check.changed.store(true, Ordering::SeqCst);
        state.body = None;
        (
            Err(Error::network(std::io::Error::other(SOURCE_CHANGED))),
            state,
        )
    }

    fn handed(state: State, chunk: Bytes) -> (Result<Bytes, Error>, State) {
        let length = chunk.len() as u64;
        let so_far = state.check.sent.fetch_add(length, Ordering::SeqCst) + length;
        report(state.check.progress.as_ref(), so_far, state.check.byte_size);
        (Ok(chunk), state)
    }

    let state = State {
        body: Some(body),
        check,
        md5: Some(crate::checksum::Md5::new()),
        read: 0,
        held: None,
    };
    stream::unfold(state, |mut state| async move {
        loop {
            let body = state.body.as_mut()?;
            match body.next().await {
                Some(Err(error)) => {
                    state.body = None;
                    return Some((Err(Error::network(error)), state));
                }
                Some(Ok(chunk)) if chunk.is_empty() => {}
                Some(Ok(chunk)) => {
                    let byte_size = state.check.byte_size;
                    state.read += chunk.len() as u64;
                    if state.read > byte_size {
                        return Some(failed(state));
                    }
                    if let Some(digest) = state.md5.as_mut() {
                        digest.update(&chunk);
                    }
                    if state.read < byte_size {
                        return Some(handed(state, chunk));
                    }
                    let digest = state.md5.take().map(crate::checksum::Md5::finish);
                    if digest.is_some_and(|digest| {
                        crate::checksum::content_md5(&digest) != state.check.checksum
                    }) {
                        return Some(failed(state));
                    }
                    // Complete: held until the source says it has nothing more.
                    state.held = Some(chunk);
                }
                None => {
                    state.body = None;
                    if state.read < state.check.byte_size {
                        return Some(failed(state));
                    }
                    // Marked before the last bytes go out, so a 2xx the storage service
                    // sends once it has them all can never be read as unverified.
                    state.check.verified.store(true, Ordering::SeqCst);
                    return state.held.take().map(|chunk| handed(state, chunk));
                }
            }
        }
    })
}

/// The storage hop: the PUT of the source's bytes to `target`, on the storage client alone,
/// resent from byte zero with the same headers on a network failure or 429/502/503/504
/// under the client's retry settings (attempt cap, backoff, `Retry-After` up to its
/// ceiling). One attempt when the client sends everything once.
async fn put(
    client: &Client,
    target: &StorageTarget,
    source: &Source,
    mut held: Option<ByteStream>,
    (byte_size, checksum): (u64, &str),
    on_progress: Option<&Progress>,
) -> Result<(), Error> {
    let http = client.shared.storage.get()?;
    let attempts = client.shared.max_attempts.max(1);
    let max_retry_after = client.shared.max_retry_after;
    let mut delay = client.shared.base_delay;
    let mut attempt = 1;
    let sent = Arc::new(AtomicU64::new(0));
    let changed = Arc::new(AtomicBool::new(false));
    let verified = Arc::new(AtomicBool::new(false));
    loop {
        sent.store(0, Ordering::Relaxed);
        // An empty body has nothing to verify, and a transport may never read it.
        verified.store(byte_size == 0, Ordering::SeqCst);
        report(on_progress, 0, byte_size);
        let body = checked(
            opened(source, held.take()).await?,
            Checked {
                byte_size,
                checksum: checksum.to_string(),
                sent: sent.clone(),
                changed: changed.clone(),
                verified: verified.clone(),
                progress: on_progress.cloned(),
            },
        );
        let request = storage_request(
            client,
            target,
            Body::from_stream(body, Some(byte_size)),
            byte_size,
        )?;
        let answered = http.send_stream(request, &RequestOptions::new()).await;
        // Whatever the transport made of a body that failed its check, or the storage of
        // one it took anyway: other bytes than the create named are never an upload, and a
        // resend would read the same changed source.
        if changed.load(Ordering::SeqCst) {
            return Err(Error::usage(SOURCE_CHANGED));
        }
        let wait = match answered {
            Err(error) => {
                let error = projected(&error, &target.origin);
                if !error.is_retryable() || attempt >= attempts {
                    return Err(error);
                }
                None
            }
            Ok(response) => {
                let status = response.status();
                if status.is_success() {
                    // A 2xx before the body passed its check answers bytes the storage
                    // service can't have had: whatever it took is unproven, and a resend
                    // would race the same way.
                    if !verified.load(Ordering::SeqCst) {
                        return Err(Error::api(status.as_u16(), EARLY_ANSWER));
                    }
                    if byte_size == 0 || sent.load(Ordering::Relaxed) != byte_size {
                        report(on_progress, byte_size, byte_size);
                    }
                    return Ok(());
                }
                // The body is never read: it can quote the signed URL.
                let headers = response.headers().clone();
                drop(response);
                let asked = retry_after_seconds(&headers)
                    .filter(|seconds| *seconds > 0)
                    .map(Duration::from_secs);
                if !RESENT.contains(&status.as_u16())
                    || attempt >= attempts
                    || asked.is_some_and(|wait| wait > max_retry_after)
                {
                    return Err(storage_error(status, &headers));
                }
                asked
            }
        };
        client.wait(wait.unwrap_or(delay)).await;
        delay = client.next_delay(delay);
        attempt += 1;
    }
}

/// One attempt's request: every `direct_upload` header as given, the exact
/// `Content-Length`, and the SDK's `User-Agent` unless the storage service named one.
/// Nothing of the client's own: no credential, no request option, no executor.
fn storage_request(
    client: &Client,
    target: &StorageTarget,
    body: Body,
    byte_size: u64,
) -> Result<Request<Body>, Error> {
    let mut request = Request::builder()
        .method(Method::PUT)
        .uri(target.url.as_str())
        .body(body)
        .map_err(|_| {
            Error::usage(format!(
                "direct_upload.url is not a URL the HTTP stack takes; refusing to send the file to {}",
                target.origin
            ))
        })?;
    let headers = request.headers_mut();
    for (name, value) in &target.headers {
        headers.append(name.clone(), value.clone());
    }
    headers.insert(CONTENT_LENGTH, HeaderValue::from(byte_size));
    if !headers.contains_key(USER_AGENT) {
        let agent = HeaderValue::from_str(&client.shared.user_agent)
            .map_err(|_| Error::usage("the client's User-Agent is not a header value"))?;
        headers.insert(USER_AGENT, agent);
    }
    Ok(request)
}

impl UploadsService<'_> {
    /// Uploads a file into Fizzy's Active Storage: hashes it, creates the direct upload,
    /// then PUTs the bytes to the `direct_upload.url` the create answered. Answers the
    /// [`UploadedFile`], whose `attachable_sgid` rich text embeds
    /// ([`UploadedFile::rich_text_tag`]) and whose `signed_id` a card's image takes.
    ///
    /// The filename defaults to a file source's name and is required for bytes or a
    /// stream; the content type defaults to the type the filename's extension names, else
    /// `application/octet-stream`. The source is read once before the create for its MD5
    /// (Active Storage requires the checksum at create), so a source that can't be read, a
    /// stream without its length, or one that reads only once is a `usage` error before
    /// any request.
    ///
    /// The create is the generated [`UploadsService::create_direct_upload`], carrying this
    /// scope's request options and hooks like any call, and sent once. Its answer is
    /// checked before any PUT: one without a `signed_id`, `attachable_sgid` or
    /// `direct_upload.url` is an `api_error`, and a URL that isn't absolute, carries
    /// userinfo, or is plain HTTP where the client's own base URL could not be is a
    /// `usage` error.
    ///
    /// The PUT carries exactly the create's `direct_upload.headers`, an exact
    /// `Content-Length` and the `User-Agent`; never this client's credentials, request
    /// options, executor or [`HttpClient`](crate::http::HttpClient), on any origin, and it
    /// fires no hooks. It goes out on [`ClientBuilder::storage_http_client`]'s client, else
    /// the shipped one. It follows no redirect (a 3xx is an `api_error` with its status),
    /// and is resent from byte zero on a network failure or 429/502/503/504 under the
    /// client's retry settings. A 403 means the URL expired (Fizzy sets its lifetime) or
    /// the request doesn't match what it was signed for; a 404 that it expired or was never
    /// valid; a 422 that the file didn't match its size, type or checksum.
    /// Each carries a hint. No error renders more of the URL than its origin.
    ///
    /// When the PUT fails, the blob the create made is left unattached, for Active Storage
    /// to purge; start a new upload.
    ///
    /// ```no_run
    /// # async fn example(account: fizzy_sdk::AccountClient) -> Result<(), fizzy_sdk::Error> {
    /// use fizzy_sdk::uploads::{UploadOptions, UploadSource};
    ///
    /// let uploaded = account
    ///     .uploads()
    ///     .upload(UploadSource::file("report.pdf"), UploadOptions::new())
    ///     .await?;
    /// let description = format!("<p>{}</p>", uploaded.rich_text_tag(Some("Q3 report")));
    /// # let _ = description;
    /// # Ok(())
    /// # }
    /// ```
    ///
    /// [`ClientBuilder::storage_http_client`]: crate::ClientBuilder::storage_http_client
    pub async fn upload(
        &self,
        source: UploadSource,
        options: UploadOptions,
    ) -> Result<UploadedFile, Error> {
        let UploadOptions {
            filename,
            content_type,
            on_progress,
        } = options;
        let filename = filename.filter(|filename| !filename.is_empty());
        let (filename, byte_size) = name_and_size(&source, filename).await?;
        let content_type = content_type
            .filter(|content_type| !content_type.is_empty())
            .unwrap_or_else(|| {
                content_type_for(&filename)
                    .unwrap_or(FALLBACK_CONTENT_TYPE)
                    .to_string()
            });
        let declared_size = i64::try_from(byte_size).map_err(|_| {
            Error::usage("an upload's byte size must fit in a signed 64-bit integer")
        })?;
        // Before the create, so a client with nothing to send the PUT on stages nothing.
        self.scope().client().shared.storage.get()?;
        let (checksum, held) = digest(&source, byte_size).await?;

        let created = self
            .create_direct_upload(&CreateDirectUploadRequestContent {
                blob: DirectUploadBlob {
                    filename: filename.clone(),
                    content_type: content_type.clone(),
                    byte_size: declared_size,
                    checksum: checksum.clone(),
                },
            })
            .await
            .map_err(create_failed)?;
        let target = storage_target(&created)?;
        put(
            self.scope().client(),
            &target,
            &source.0,
            held,
            (byte_size, &checksum),
            on_progress.as_ref(),
        )
        .await?;

        Ok(UploadedFile {
            signed_id: created.signed_id,
            attachable_sgid: created.attachable_sgid,
            filename: Some(created.filename)
                .filter(|name| !name.is_empty())
                .unwrap_or(filename),
            content_type: Some(created.content_type)
                .filter(|content_type| !content_type.is_empty())
                .unwrap_or(content_type),
            // The null-as-default decoder reads an absent size as 0, so 0 is the answer
            // only for an empty file.
            byte_size: u64::try_from(created.byte_size)
                .ok()
                .filter(|size| *size > 0)
                .unwrap_or(byte_size),
        })
    }
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used, clippy::expect_used)]

    use super::*;
    use crate::generated::types::DirectUploadMetadata;

    fn answer(url: &str) -> DirectUpload {
        let mut created = DirectUpload {
            signed_id: "signed".into(),
            attachable_sgid: "sgid".into(),
            direct_upload: DirectUploadMetadata::default(),
            ..DirectUpload::default()
        };
        created.direct_upload.url = url.into();
        created
    }

    #[test]
    fn content_types_come_from_a_closed_table() {
        assert_eq!(content_type_for("A.PNG"), Some("image/png"));
        assert_eq!(content_type_for("report.pdf"), Some("application/pdf"));
        assert_eq!(content_type_for("archive.tar.gz"), Some("application/gzip"));
        assert_eq!(content_type_for("noextension"), None);
        assert_eq!(content_type_for("weird.xyz"), None);
        assert_eq!(content_type_for(".png"), None);
    }

    #[test]
    fn the_tag_escapes_every_attribute_character() {
        let file = UploadedFile {
            signed_id: "s".into(),
            attachable_sgid: "a\"&<>'b".into(),
            filename: "f".into(),
            content_type: "t".into(),
            byte_size: 1,
        };
        assert_eq!(
            file.rich_text_tag(Some("")),
            "<action-text-attachment sgid=\"a&quot;&amp;&lt;&gt;&#39;b\" caption=\"\"></action-text-attachment>"
        );
    }

    #[test]
    fn a_target_is_https_or_this_machine_without_userinfo_and_names_its_origin_alone() {
        let signed = "X-Amz-Signature=SIGNED";
        for (url, refused) in [
            (format!("https://s3.example.com/k?{signed}"), false),
            (format!("http://localhost:3000/k?{signed}"), false),
            (format!("http://127.0.0.1:3000/k?{signed}"), false),
            (format!("http://s3.example.com/k?{signed}"), true),
            (format!("https://u:p@s3.example.com/k?{signed}"), true),
            (format!("https://u@s3.example.com/k?{signed}"), true),
            (format!("ftp://s3.example.com/k?{signed}"), true),
            (format!("/k?{signed}"), true),
            (format!("s3.example.com/k?{signed}"), true),
        ] {
            match storage_target(&answer(&url)) {
                Ok(target) => {
                    assert!(!refused, "{url} was accepted");
                    assert!(!format!("{target:?}").contains("SIGNED"));
                }
                Err(error) => {
                    assert!(refused, "{url}: {error}");
                    assert_eq!(error.code(), ErrorCode::Usage, "{url}");
                    assert!(error.to_string().contains("direct_upload.url"), "{error}");
                    for rendered in [error.to_string(), format!("{error:?}")] {
                        assert!(!rendered.contains("SIGNED"), "{rendered}");
                        assert!(!rendered.contains("/k"), "{rendered}");
                        assert!(!rendered.contains("u:p"), "{rendered}");
                    }
                }
            }
        }
    }

    #[test]
    fn a_target_drops_the_fragment_and_the_framing_headers_and_keeps_the_rest() {
        let mut created = answer("https://s3.example.com/k?sig=1#frag");
        for (name, value) in [
            ("Content-Type", "image/png"),
            ("Content-Length", "1"),
            ("HOST", "evil.example.com"),
            ("Transfer-Encoding", "chunked"),
            ("connection", "close"),
            ("x-amz-meta-a", "b"),
        ] {
            created
                .direct_upload
                .headers
                .insert(name.to_string(), value.to_string());
        }
        let target = storage_target(&created).unwrap();
        assert_eq!(target.url.as_str(), "https://s3.example.com/k?sig=1");
        let mut names: Vec<&str> = target
            .headers
            .iter()
            .map(|(name, _)| name.as_str())
            .collect();
        names.sort_unstable();
        assert_eq!(names, ["content-type", "x-amz-meta-a"]);
    }

    #[test]
    fn an_answer_missing_an_id_or_url_is_an_api_error() {
        for missing in ["signed_id", "attachable_sgid", "url"] {
            let mut created = answer("https://s3.example.com/k");
            match missing {
                "signed_id" => created.signed_id.clear(),
                "attachable_sgid" => created.attachable_sgid.clear(),
                _ => created.direct_upload.url.clear(),
            }
            let error = storage_target(&created).unwrap_err();
            assert_eq!(error.code(), ErrorCode::ApiError, "{missing}");
            assert!(error.to_string().contains(missing), "{error}");
        }
        let mut created = answer("https://s3.example.com/k");
        created
            .direct_upload
            .headers
            .insert("x-bad".into(), "line\nbreak SECRET".into());
        let error = storage_target(&created).unwrap_err();
        assert_eq!(error.code(), ErrorCode::ApiError);
        assert!(!format!("{error:?}").contains("SECRET"));
    }

    #[test]
    fn storage_statuses_map_with_their_hints() {
        let headers = HeaderMap::new();
        let cases = [
            (403, ErrorCode::Forbidden, Some(UPLOAD_REFUSED_HINT)),
            (404, ErrorCode::NotFound, Some(UPLOAD_EXPIRED_HINT)),
            (422, ErrorCode::Validation, Some(UPLOAD_MISMATCH_HINT)),
            (307, ErrorCode::ApiError, None),
            (500, ErrorCode::ApiError, None),
        ];
        for (status, code, hint) in cases {
            let error = storage_error(StatusCode::from_u16(status).unwrap(), &headers);
            assert_eq!(error.code(), code, "{status}");
            assert_eq!(error.http_status(), Some(status));
            if let Some(hint) = hint {
                assert_eq!(error.hint(), Some(hint), "{status}");
            }
        }
    }

    #[test]
    fn a_transports_failure_keeps_its_kind_and_drops_its_text() {
        let leaky = Error::network(std::io::Error::other("reset at https://s3/k?sig=SECRET"));
        let rebuilt = projected(&leaky, "https://s3");
        assert_eq!(rebuilt.code(), ErrorCode::Network);
        assert!(rebuilt.is_retryable());
        assert!(!format!("{rebuilt:?}").contains("SECRET"));
        let timeout = projected(
            &Error::network_timeout("timed out at https://s3/k?sig=SECRET"),
            "https://s3",
        );
        assert!(timeout.is_timeout());
        assert!(!format!("{timeout:?}").contains("SECRET"));
    }

    #[cfg(not(feature = "reqwest"))]
    #[test]
    fn without_the_shipped_client_there_is_no_storage_client_until_one_is_named() {
        let Err(error) = crate::client::StorageClient::shipped_for_test().get() else {
            panic!("a storage client without the reqwest feature");
        };
        assert_eq!(error.code(), ErrorCode::Usage);
        assert!(error.to_string().contains("storage_http_client"));
    }
}
