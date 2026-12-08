//! The `ETag` response cache: a trait, an in-memory implementation and a file-backed one.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use bytes::Bytes;
use sha2::{Digest, Sha256};

/// A response the cache holds for a URL: the validator Fizzy sent with it, the body it
/// validates, and the pagination headers that came with that body. All of it is one entry,
/// stored and read together, so a 304 rebuilt from it never pairs one response's body with
/// another's continuation.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CachedResponse {
    /// The `ETag` the server sent.
    pub etag: String,
    /// The body it validates.
    pub body: Bytes,
    /// The response's `Link` header, when it carried one: a 304 that omits it is answered
    /// with this, so a page read still knows its next page.
    pub link: Option<String>,
    /// The response's `X-Total-Count` header, when it carried one, kept for the same reason.
    pub total_count: Option<String>,
}

impl CachedResponse {
    /// An entry with no pagination headers: what a [`ResponseCache`] that keeps only the
    /// validator and the body rebuilds. Set `link` and `total_count` on it to keep those
    /// too, so a 304 that omits them still answers a page read with its next page.
    pub fn new(etag: impl Into<String>, body: impl Into<Bytes>) -> CachedResponse {
        CachedResponse {
            etag: etag.into(),
            body: body.into(),
            link: None,
            total_count: None,
        }
    }
}

/// What `FileCache` keeps beside a body: the headers, and the validator they were stored
/// with, so headers left from another writer's entry are never paired with a newer body.
#[derive(Debug, serde::Serialize, serde::Deserialize)]
struct StoredHeaders {
    etag: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    link: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    total_count: Option<String>,
}

/// Stores JSON responses by `ETag` so a repeated read can be answered from a 304.
pub trait ResponseCache: Send + Sync {
    /// What is held for the key.
    fn get(&self, key: &str) -> Option<CachedResponse>;
    /// Holds a response under the key.
    fn set(&self, key: &str, response: CachedResponse);
    /// Holds `response` under the key only while the key still holds `expected`, checked
    /// and written as one step; returns whether it did. A 304 stores its merge of the entry
    /// it revalidated through this, so a newer response another request stored meanwhile
    /// keeps its place rather than being rolled back to the older body and continuation.
    ///
    /// The default stores nothing and returns `false`: a check made by `get` and then a
    /// `set` could still replace an entry stored between the two, which is the rollback
    /// this exists to prevent. A cache that does not override it still answers every 304
    /// from the entry the request revalidated; only a 304's new `ETag`, `Link` or
    /// `X-Total-Count` is not kept for the next one.
    fn set_if_unchanged(
        &self,
        key: &str,
        expected: &CachedResponse,
        response: CachedResponse,
    ) -> bool {
        let _ = (key, expected, response);
        false
    }
    /// Forgets the key.
    fn invalidate(&self, key: &str);
    /// Forgets everything.
    fn clear(&self);
}

/// Keeps cached responses for the life of the process.
#[derive(Debug, Default)]
pub struct InMemoryCache {
    entries: Mutex<HashMap<String, CachedResponse>>,
}

impl InMemoryCache {
    /// An empty cache.
    pub fn new() -> InMemoryCache {
        InMemoryCache::default()
    }
}

impl ResponseCache for InMemoryCache {
    fn get(&self, key: &str) -> Option<CachedResponse> {
        self.entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .get(key)
            .cloned()
    }

    fn set(&self, key: &str, response: CachedResponse) {
        self.entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .insert(key.to_string(), response);
    }

    fn set_if_unchanged(
        &self,
        key: &str,
        expected: &CachedResponse,
        response: CachedResponse,
    ) -> bool {
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let unchanged = entries.get(key) == Some(expected);
        if unchanged {
            entries.insert(key.to_string(), response);
        }
        unchanged
    }

    fn invalidate(&self, key: &str) {
        self.entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(key);
    }

    fn clear(&self) {
        self.entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clear();
    }
}

/// Keeps cached responses on disk, the same layout the Go SDK uses: `etags.json` maps
/// keys to validators and `responses/<key>.body` holds the bodies. The pagination headers
/// go in `responses/<key>.headers`, beside the body, with the validator they belong to;
/// headers whose validator is not the entry's are ignored. Anything that goes wrong on disk
/// is treated as a miss.
#[derive(Debug)]
pub struct FileCache {
    directory: PathBuf,
    lock: Mutex<()>,
}

impl FileCache {
    /// A cache over a directory, created on first write.
    pub fn new(directory: impl Into<PathBuf>) -> FileCache {
        FileCache {
            directory: directory.into(),
            lock: Mutex::new(()),
        }
    }

    fn etags(&self) -> HashMap<String, String> {
        fs::read(self.directory.join("etags.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default()
    }

    fn write_etags(&self, etags: &HashMap<String, String>) {
        if let Ok(json) = serde_json::to_vec_pretty(etags) {
            write_private(&self.directory.join("etags.json"), &json);
        }
    }

    fn body_path(&self, key: &str) -> PathBuf {
        self.directory.join("responses").join(format!("{key}.body"))
    }

    fn headers_path(&self, key: &str) -> PathBuf {
        self.directory
            .join("responses")
            .join(format!("{key}.headers"))
    }

    fn stored_headers(&self, key: &str, etag: &str) -> (Option<String>, Option<String>) {
        fs::read(self.headers_path(key))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<StoredHeaders>(&bytes).ok())
            .filter(|stored| stored.etag == etag)
            .map_or((None, None), |stored| (stored.link, stored.total_count))
    }

    /// Writes an entry; the caller holds the lock.
    fn write(&self, key: &str, response: CachedResponse) {
        if !write_private(&self.body_path(key), &response.body) {
            // The old body may still be on disk: recording the new validator would let a
            // 304 answer it as current, so the entry is dropped and the next read goes
            // out unconditionally.
            let mut etags = self.etags();
            if etags.remove(key).is_some() {
                self.write_etags(&etags);
            }
            return;
        }
        if response.link.is_none() && response.total_count.is_none() {
            let _ = fs::remove_file(self.headers_path(key));
        } else if let Ok(json) = serde_json::to_vec(&StoredHeaders {
            etag: response.etag.clone(),
            link: response.link,
            total_count: response.total_count,
        }) {
            write_private(&self.headers_path(key), &json);
        }
        // Read just before publishing, as before: another client sharing the directory
        // may have recorded other keys while this body was written.
        let mut etags = self.etags();
        etags.insert(key.to_string(), response.etag);
        self.write_etags(&etags);
    }
}

impl ResponseCache for FileCache {
    fn get(&self, key: &str) -> Option<CachedResponse> {
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let etag = self.etags().get(key).cloned()?;
        let body = fs::read(self.body_path(key)).ok()?;
        let (link, total_count) = self.stored_headers(key, &etag);
        Some(CachedResponse {
            etag,
            body: Bytes::from(body),
            link,
            total_count,
        })
    }

    fn set(&self, key: &str, response: CachedResponse) {
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        self.write(key, response);
    }

    /// Compares the validator and the headers stored with it, as `get` pairs them, and
    /// not the body, which the validator stands for; within this process, since another
    /// writer sharing the directory takes no part in the lock.
    fn set_if_unchanged(
        &self,
        key: &str,
        expected: &CachedResponse,
        response: CachedResponse,
    ) -> bool {
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let unchanged = self.etags().get(key) == Some(&expected.etag)
            && self.stored_headers(key, &expected.etag)
                == (expected.link.clone(), expected.total_count.clone());
        if unchanged {
            self.write(key, response);
        }
        unchanged
    }

    fn invalidate(&self, key: &str) {
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let _ = fs::remove_file(self.body_path(key));
        let _ = fs::remove_file(self.headers_path(key));
        let mut etags = self.etags();
        etags.remove(key);
        self.write_etags(&etags);
    }

    /// Throws away what the cache put in the directory and nothing else. The directory is
    /// shared with the Fizzy CLI, which keeps its credentials and its own state alongside, so
    /// only `responses/` and `etags.json` go.
    fn clear(&self) {
        let _guard = self
            .lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let _ = fs::remove_dir_all(self.directory.join("responses"));
        let _ = fs::remove_file(self.directory.join("etags.json"));
    }
}

/// Writes `bytes` to `path` through a temporary file, reporting whether `path` now holds them.
fn write_private(path: &Path, bytes: &[u8]) -> bool {
    // A temporary name of its own per write: a body and its headers file share a stem, and
    // other clients may write the same directory without this process's lock.
    static WRITES: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let Some(parent) = path.parent() else {
        return false;
    };
    if create_private_dir_all(parent).is_err() {
        return false;
    }
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return false;
    };
    // The file is created owner-only, so no other user can open it in the window between
    // its creation and the write, as they could when it was restricted after the write. A
    // name already taken (a crashed writer's leftover under a reused pid) is not ours to
    // remove: take the next one.
    for _ in 0..8 {
        let temporary = path.with_file_name(format!(
            "{name}.{}.{}.tmp",
            std::process::id(),
            WRITES.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        match create_new_private(&temporary) {
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(_) => return false,
            Ok(mut file) => {
                use std::io::Write;
                let written = file.write_all(bytes).is_ok();
                drop(file);
                if written {
                    restrict_directory(parent);
                    if fs::rename(&temporary, path).is_ok() {
                        return true;
                    }
                }
                let _ = fs::remove_file(&temporary);
                return false;
            }
        }
    }
    false
}

/// Creates `directory` and any missing parents owner-only (0700 on Unix) from the start.
#[cfg(unix)]
fn create_private_dir_all(directory: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(directory)
}

#[cfg(not(unix))]
fn create_private_dir_all(directory: &Path) -> std::io::Result<()> {
    fs::create_dir_all(directory)
}

/// Creates `path`, which must not exist yet, owner-only (0600 on Unix). The mode is set
/// again on the open file, since a umask such as 0400 masks the creation mode below what
/// the owner needs to read the entry back.
#[cfg(unix)]
fn create_new_private(path: &Path) -> std::io::Result<fs::File> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    let file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)?;
    if let Err(error) = file.set_permissions(fs::Permissions::from_mode(0o600)) {
        drop(file);
        let _ = fs::remove_file(path);
        return Err(error);
    }
    Ok(file)
}

#[cfg(not(unix))]
fn create_new_private(path: &Path) -> std::io::Result<fs::File> {
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)
}

/// Narrows a directory that already existed, perhaps made by an older version, to owner-only.
#[cfg(unix)]
fn restrict_directory(directory: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let _ = fs::set_permissions(directory, fs::Permissions::from_mode(0o700));
}

#[cfg(not(unix))]
fn restrict_directory(_directory: &Path) {}

/// The key a URL is cached under. The credentials are folded in so one person's cached
/// reads are never answered to another.
pub fn cache_key(url: &str, credential: &str) -> String {
    let mut credential_hash = String::new();
    if !credential.is_empty() {
        credential_hash = hex(&Sha256::digest(credential.as_bytes())[..8]);
    }
    hex(&Sha256::digest(
        format!("{url}:{credential_hash}").as_bytes(),
    ))
}

fn hex(bytes: &[u8]) -> String {
    use std::fmt::Write;
    bytes.iter().fold(String::new(), |mut out, byte| {
        let _ = write!(out, "{byte:02x}");
        out
    })
}
