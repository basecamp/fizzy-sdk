import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Crypto
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// The one-call upload: a hand-written composite over the generated
// CreateDirectUpload, ported from basecamp-sdk's attachments.upload (#1159,
// #1187) onto Fizzy's plain Active Storage direct uploads. Where it departs
// from basecamp's:
//
// - There is no API route for the PUT, so the composite follows the create's
//   direct_upload.url (basecamp never follows it; bc3 has an sgid route on the
//   API origin, Fizzy has none). That URL is a presigned S3 URL on another
//   origin (Fizzy SaaS), or the Disk service's on the API's own origin
//   (self-hosted). Either way it authenticates the PUT itself, so the PUT (the
//   "storage hop") carries no client credential, rides no executor and fires
//   no hooks: see sendToStorage.
// - Active Storage requires the checksum at create, so every source is hashed
//   first. A stream that can't be read twice is a usage error before any
//   request, never buffered.
// - No 24-hour window, no 507 hint, no authorize() on prepared uploads: the PUT
//   carries no client credential to refresh.
// - The result is UploadedFile, and its tag is <action-text-attachment>.
//
// A create whose PUT fails leaves an unattached blob, which Active Storage
// purges on its own; nothing here deletes it.

/// A file uploaded to Fizzy, ready to embed in rich text or to set as a card's
/// image.
public struct UploadedFile: Sendable, Equatable, Codable {
    /// What a card's image takes.
    public let signedId: String
    /// What rich text embeds: ``richTextTag`` writes it into a tag for you.
    public let attachableSgid: String
    public let filename: String
    public let contentType: String
    public let byteSize: Int64

    public init(signedId: String, attachableSgid: String, filename: String, contentType: String, byteSize: Int64) {
        self.signedId = signedId
        self.attachableSgid = attachableSgid
        self.filename = filename
        self.contentType = contentType
        self.byteSize = byteSize
    }

    /// `<action-text-attachment sgid="…"></action-text-attachment>`, for any rich-text field.
    public var richTextTag: String { richTextTag(caption: nil) }

    /// `<action-text-attachment sgid="…" caption="…"></action-text-attachment>`;
    /// no caption attribute when `caption` is nil. Attribute values are escaped.
    public func richTextTag(caption: String?) -> String {
        let captionAttribute = caption.map { " caption=\"\(Self.escapeAttribute($0))\"" } ?? ""
        return "<action-text-attachment sgid=\"\(Self.escapeAttribute(attachableSgid))\"\(captionAttribute)></action-text-attachment>"
    }

    static func escapeAttribute(_ value: String) -> String {
        // By scalar, not Character: a quote followed by a combining mark is
        // one Character, and would slip past a Character match unescaped.
        var out = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

/// An upload whose file hasn't been sent: the blob exists, and its PUT is for
/// the app to send, now (``UploadsService/sendPreparedUpload(_:progress:)``) or from a
/// background `URLSession` (``urlRequest`` with
/// `uploadTask(with:fromFile:)`).
///
/// **It carries a credential.** ``url`` is the storage service's signed URL: a
/// write capability for this blob until it expires (when is the server's
/// setting, not the SDK's). Store a serialized one as you would a token, and
/// once the storage service refuses it start again with
/// ``UploadsService/prepareUpload(accountId:file:filename:contentType:requestOptions:)``: a
/// relaunch after expiry cannot finish it. It carries no client credential:
/// the PUT needs none. `description` and `dump` render only the URL's origin.
///
/// What the SDK guarantees for its own sends (``UploadsService/sendPreparedUpload(_:progress:)``)
/// does not hold for a send from your session:
///
/// - **Redirects.** A background session follows redirects without asking its
///   delegate, so the file may already have gone where a redirect pointed.
///   ``decode(response:request:)`` rejects that answer after the transfer; it
///   cannot unsend the bytes. Only a foreground session that installs
///   ``DirectUploadRedirects`` in its delegate refuses the redirect itself.
/// - **The bytes.** The SDK's send hands over exactly the length prepared
///   and fails a file that ends short of it; your session sends whatever
///   ``fileURL`` holds. Either way the storage service checks the bytes
///   against the checksum prepared (`Content-MD5` on S3, the checksum signed
///   into the Disk service's URL) and refuses a file that changed since.
///
/// ``signedId`` and ``attachableSgid`` exist before the bytes are sent. Don't
/// change ``fileURL`` until the send has finished, and don't send a prepared
/// upload again once it has succeeded: a resend replaces the stored file, and
/// one the storage service refuses can leave the blob without it.
///
/// ```swift
/// let upload = try await client.uploads.prepareUpload(accountId: account, file: url)
/// let task = backgroundSession.uploadTask(with: upload.urlRequest, fromFile: upload.fileURL)
/// task.taskDescription = try upload.serialized()   // holds the signed URL
/// task.resume()
/// // urlSession(_:task:didCompleteWithError:), after any relaunch, once error is nil:
/// let file = try PreparedUpload(serialized: task.taskDescription!)
///     .decode(response: task.response, request: task.originalRequest)
/// ```
public struct PreparedUpload: Sendable, Equatable, Codable {
    /// The serialized form's version.
    /// 2 added ``contentMD5``; a format-1 upload must be prepared again.
    public static let formatVersion = 2

    public let formatVersion: Int
    /// The storage service's signed URL for the PUT. A credential: see above.
    public let url: URL
    /// Every header the PUT sends: the create's `direct_upload.headers` as given
    /// (`Content-Type`, `Content-MD5`, and on S3 `Content-Disposition`), an
    /// exact `Content-Length` and the SDK's `User-Agent`.
    public let headers: [String: String]
    /// The file to send.
    public let fileURL: URL
    public let byteSize: Int64
    public let contentType: String
    public let filename: String
    public let signedId: String
    public let attachableSgid: String
    /// The base64 MD5 of the file as `prepareUpload` hashed it, the checksum
    /// the create was made for and the storage service checks the PUT
    /// against. Kept here because ``headers`` need not carry it: the Disk
    /// service signs the checksum into its URL's token and answers no
    /// `Content-MD5` header.
    public let contentMD5: String

    init(
        url: URL, headers: [String: String], fileURL: URL, byteSize: Int64, contentType: String,
        filename: String, signedId: String, attachableSgid: String, contentMD5: String
    ) {
        self.formatVersion = Self.formatVersion
        self.url = url
        self.headers = headers
        self.fileURL = fileURL
        self.byteSize = byteSize
        self.contentType = contentType
        self.filename = filename
        self.signedId = signedId
        self.attachableSgid = attachableSgid
        self.contentMD5 = contentMD5
    }

    /// The PUT, unsent, for `uploadTask(with:fromFile:)` with ``fileURL``. It carries
    /// no client credential and must be sent from a session that adds none:
    /// not one with your API `Authorization` in `httpAdditionalHeaders`, or
    /// whose cookie storage holds your session cookie.
    public var urlRequest: URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    /// The file, as it will be once the PUT has succeeded.
    public var uploadedFile: UploadedFile {
        UploadedFile(
            signedId: signedId, attachableSgid: attachableSgid, filename: filename,
            contentType: contentType, byteSize: byteSize)
    }

    /// JSON for a task description or a store. It holds the signed URL: store
    /// it as a credential.
    public func serialized() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    /// Reads back what ``serialized()`` wrote.
    public init(serialized: String) throws {
        struct Version: Decodable { let formatVersion: Int }
        // The version first: an older format may lack a field this one needs.
        if let version = try? JSONDecoder().decode(Version.self, from: Data(serialized.utf8)),
           version.formatVersion != Self.formatVersion {
            throw FizzyError.usage(
                message: "PreparedUpload format \(version.formatVersion) is not \(Self.formatVersion)",
                hint: "Prepare the upload again with this SDK version")
        }
        let decoded: PreparedUpload
        do {
            decoded = try JSONDecoder().decode(PreparedUpload.self, from: Data(serialized.utf8))
        } catch {
            throw FizzyError.usage(message: "Not a serialized PreparedUpload", hint: nil)
        }
        guard decoded.formatVersion == Self.formatVersion else {
            throw FizzyError.usage(
                message: "PreparedUpload format \(decoded.formatVersion) is not \(Self.formatVersion)",
                hint: "Prepare the upload again with this SDK version")
        }
        self = decoded
    }

    /// Reads the answer a `URLSessionTask` got for this upload's PUT: pass the
    /// task's `response` and `originalRequest`. A 2xx is ``uploadedFile``;
    /// anything else the `FizzyError` its status maps to, with the upload's
    /// hints. A task that finished with an error has no answer; handle that
    /// first.
    ///
    /// It refuses a request that isn't this upload's PUT (`usage`), and an
    /// answer from any URL but this upload's (`api`): a background session
    /// follows redirects itself, and a 2xx from where a redirect pointed is
    /// not this upload's. That can't stop the bytes being sent; only a session
    /// that asks its delegate (``DirectUploadRedirects``) can.
    public func decode(response: URLResponse?, request: URLRequest?) throws -> UploadedFile {
        guard request?.httpMethod?.uppercased() == "PUT", let sent = request?.url,
              UploadsService.isSameResource(sent, url)
        else {
            throw FizzyError.usage(
                message: "The request is not this upload's PUT",
                hint: "Pass the originalRequest of the task that sent this upload")
        }
        guard let response = response as? HTTPURLResponse else {
            throw FizzyError.usage(
                message: "The upload finished without an HTTP response",
                hint: "Check the task's error before decoding its response")
        }
        try UploadsService.checkStorageAnswer(response, sentTo: url)
        return uploadedFile
    }
}

extension PreparedUpload: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Names only the URL's origin: its path and query are the credential.
    public var description: String {
        "PreparedUpload(filename: \(filename), byteSize: \(byteSize), contentType: \(contentType), "
            + "url: \(UploadsService.displayOrigin(url)), signedId: \(signedId))"
    }

    public var debugDescription: String { description }

    /// What `dump` and a debugger show: the URL as its origin, the headers
    /// by name only.
    public var customMirror: Mirror {
        Mirror(self, children: [
            "formatVersion": formatVersion,
            "url": UploadsService.displayOrigin(url),
            "headers": headers.keys.sorted(),
            "fileURL": fileURL,
            "byteSize": byteSize,
            "contentType": contentType,
            "filename": filename,
            "signedId": signedId,
            "attachableSgid": attachableSgid,
            "contentMD5": contentMD5,
        ])
    }
}

/// The redirect rule for an upload's PUT: never followed. The storage host
/// answers its own URL (2xx, 403, 404, 422), so a 3xx comes from something in
/// between, and following it would send the file, and with a 307 or 308 its
/// headers, somewhere the upload was not addressed.
///
/// The SDK's own storage transport applies it to every PUT it sends. An app
/// sending a ``PreparedUpload`` from its own `URLSession` installs it in its task
/// delegate:
///
/// ```swift
/// func urlSession(_ session: URLSession, task: URLSessionTask,
///                 willPerformHTTPRedirection response: HTTPURLResponse,
///                 newRequest request: URLRequest,
///                 completionHandler: @escaping (URLRequest?) -> Void) {
///     completionHandler(DirectUploadRedirects.request(request, redirectedFrom: task.originalRequest))
/// }
/// ```
///
/// URLSession calls that method only for tasks in default and ephemeral
/// sessions. A background session follows redirects without asking, so the
/// rule can't hold there: ``PreparedUpload/decode(response:request:)`` rejects
/// the redirected answer after the bytes have gone.
///
/// A Fizzy upload URL has no fixed shape (a presigned S3 URL, or the Disk
/// service's path), so the rule refuses a redirect of every PUT: a delegate
/// sees only the task, often after a relaunch, and a PUT of the app's own that
/// isn't an upload loses nothing but a redirect.
public enum DirectUploadRedirects {
    /// `newRequest` when the redirect may be followed; nil, so the 3xx is the
    /// task's answer, when `originalRequest` is a PUT.
    public static func request(_ newRequest: URLRequest, redirectedFrom originalRequest: URLRequest?) -> URLRequest? {
        refusesRedirect(of: originalRequest) ? nil : newRequest
    }

    /// Whether a redirect of `originalRequest` is refused: it is a PUT.
    public static func refusesRedirect(of originalRequest: URLRequest?) -> Bool {
        originalRequest?.httpMethod?.uppercased() == "PUT"
    }
}

extension UploadsService {
    /// The source of a one-call upload. Each can be read more than once: the
    /// SDK reads it first for its `Content-MD5` (which the create requires), then
    /// again for each send, from byte zero.
    public enum UploadSource: Sendable {
        /// Bytes in memory.
        case data(Data)
        /// A local file, streamed from disk as it is hashed and as it is sent.
        case file(URL)
        /// A stream of a known length. `open` is called once to hash it, once
        /// more before the create to check it can be read again, then once per
        /// send, and must return a fresh, unopened stream over the same bytes
        /// each time. A closure that hands back a stream it already returned (a
        /// one-shot stream) is refused before any request.
        case stream(length: Int64, open: @Sendable () throws -> InputStream)
    }

    /// Uploads a local file in one call and returns it, ready to embed with
    /// ``UploadedFile/richTextTag`` or to set as a card's image: the file is hashed,
    /// a direct upload created (the generated `createDirect`, with
    /// `requestOptions` and hooks as any generated call), and its bytes PUT to
    /// the storage URL the create answered.
    ///
    /// The PUT (the storage hop) carries no client credential, even when the
    /// storage URL is on the API's own origin: no `Authorization`, no cookie, none
    /// of `requestOptions`. It rides `Transport/storageTransport`, never the
    /// request executor, fires no hooks and follows no redirect. It is resent
    /// from byte zero with the same headers on a network error or 429, 502, 503
    /// or 504, under the client's retry setting. Each send reads the source
    /// from byte zero and sends exactly the length hashed; the storage
    /// service checks those bytes against the checksum and length the create
    /// was made for, and refuses others (a 422 or 400). A source that ends
    /// short of that length, or can't be read, fails the upload with a usage
    /// error and is not resent. No error renders more of the URL than its
    /// origin. A failed PUT leaves an unattached blob, which Active Storage
    /// purges itself.
    ///
    /// The PUT is bounded wherever no bytes move, never as a whole, so a large
    /// file on a slow link still goes: 40 seconds to connect (TCP, TLS and a
    /// proxy's CONNECT together: URLSession reports none apart; an empty file
    /// reports no progress, so it has the stall bound for that), and two
    /// minutes in which the transport takes no byte of the file, the storage
    /// service doesn't answer once the file is sent, or its answer delivers no
    /// byte. A stall, or any of those bounds lapsing, fails the attempt as a
    /// retryable `FizzyError/network` naming the phase (a `URLError(.timedOut)`
    /// its cause, never a `CancellationError`: the caller cancelled nothing),
    /// resent like any network error. A stall in the answer's body, once its
    /// status has come, ends the read and the status stands. Time spent
    /// reading the source is not counted. `FizzyConfig/timeoutInterval`
    /// bounds API requests, not this PUT. A `Transport/storageTransport` of
    /// your own reports no sends, so its PUT is timed from the handover (from
    /// its last read of a streamed body) to its answer.
    ///
    /// - Parameters:
    ///   - accountId: The account to upload into.
    ///   - file: A local file. Streamed, never read into memory.
    ///   - filename: Defaults to the file's name.
    ///   - contentType: Defaults to the type its extension names, else
    ///     `application/octet-stream`. An empty string is unset.
    ///   - progress: Bytes sent of the total, during the PUT; back to 0 when
    ///     the PUT is resent.
    ///   - requestOptions: For the create only.
    public func upload(
        accountId: String, file: URL, filename: String? = nil, contentType: String? = nil,
        progress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws -> UploadedFile {
        try await upload(
            accountId: accountId, .file(file), filename: filename ?? file.lastPathComponent,
            contentType: contentType, progress: progress, requestOptions: requestOptions)
    }

    /// Uploads bytes, a file or a stream of known length under `filename`. See
    /// ``upload(accountId:file:filename:contentType:progress:requestOptions:)``.
    public func upload(
        accountId: String, _ source: UploadSource, filename: String, contentType: String? = nil,
        progress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws -> UploadedFile {
        let staged = try await stage(
            accountId: accountId, source, filename: filename, contentType: contentType, requestOptions: requestOptions)
        try await sendToStorage(staged.hop, body: staged.body, progress: progress)
        return staged.file
    }

    /// Hashes a local file and creates its direct upload, returning the PUT
    /// unsent: for a background `URLSession` (see ``PreparedUpload``) or a later
    /// ``sendPreparedUpload(_:progress:)``. One request; no bytes sent. The PUT's
    /// URL expires when the server's direct-upload expiry says.
    public func prepareUpload(
        accountId: String, file: URL, filename: String? = nil, contentType: String? = nil,
        requestOptions: RequestOptions = .init()
    ) async throws -> PreparedUpload {
        let staged = try await stage(
            accountId: accountId, .file(file), filename: filename ?? file.lastPathComponent,
            contentType: contentType, requestOptions: requestOptions)
        return PreparedUpload(
            url: staged.hop.url, headers: staged.hop.headers, fileURL: file, byteSize: staged.body.length,
            contentType: staged.file.contentType, filename: staged.file.filename,
            signedId: staged.file.signedId, attachableSgid: staged.file.attachableSgid,
            contentMD5: staged.body.contentMD5)
    }

    /// Sends a prepared upload's file in this process, under the same rules as
    /// ``upload(accountId:file:filename:contentType:progress:requestOptions:)``'s PUT. The
    /// URL is checked again against this client's plain-HTTP policy, and the
    /// file must still be the size it was prepared at; the storage service
    /// refuses bytes other than the ones prepared. An expired URL answers
    /// 403: prepare the upload again. Don't send it again once it has
    /// succeeded (see ``PreparedUpload``).
    public func sendPreparedUpload(
        _ upload: PreparedUpload,
        progress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)? = nil
    ) async throws -> UploadedFile {
        let url = try Self.checkStorageURL(upload.url.absoluteString, config: accountClient.client.config)
        let body = try Self.fileBody(upload.fileURL, hashing: false)
        guard body.length == upload.byteSize else {
            throw FizzyError.usage(
                message: "The upload file is \(body.length) bytes, but the upload was prepared for \(upload.byteSize)",
                hint: "Prepare a new upload for the file as it is now")
        }
        let hop = StorageHop(
            url: url,
            headers: Self.storageHeaders(upload.headers, length: upload.byteSize, userAgent: accountClient.client.config.userAgent))
        try await sendToStorage(hop, body: body, progress: progress)
        return upload.uploadedFile
    }
}

// MARK: - Internals

/// Where the PUT goes and every header it sends.
struct StorageHop: Sendable {
    let url: URL
    let headers: [String: String]
}

/// A validated source: its length, its Content-MD5 (empty when not hashed),
/// and how each send reads it.
struct UploadBody: Sendable {
    enum Kind: Sendable {
        case data(Data)
        case file(URL)
        case stream(StreamOpener)
    }

    let length: Int64
    let contentMD5: String
    let kind: Kind
}

/// Opens a caller's `.stream` source, refusing a stream it has already handed
/// out or one that isn't fresh: a one-shot stream can be read only once, and
/// the SDK reads every source at least twice (the hash, then the PUT).
final class StreamOpener: @unchecked Sendable {
    private let open: @Sendable () throws -> InputStream
    private let lock = NSLock()
    // Guarded by lock: every stream handed out, held so an identity can't be
    // reused by a new object while it is compared.
    private var issued: [InputStream] = []

    init(_ open: @escaping @Sendable () throws -> InputStream) { self.open = open }

    func fresh() throws -> InputStream {
        let stream: InputStream
        do {
            stream = try open()
        } catch let error as FizzyError {
            throw error
        } catch {
            throw FizzyError.usage(message: "Cannot open the upload stream: \(error.localizedDescription)", hint: nil)
        }
        let reused = lock.withLock { () -> Bool in
            let seen = issued.contains { $0 === stream }
            issued.append(stream)
            return seen
        }
        guard !reused, stream.streamStatus == .notOpen else {
            throw FizzyError.usage(
                message: "The upload stream can't be read twice: open returned a stream it had already returned, or one already opened",
                hint: "Return a new stream from the start on every call to open, or upload .data or .file")
        }
        return stream
    }
}

extension UploadsService {
    struct Staged: Sendable {
        let hop: StorageHop
        let body: UploadBody
        let file: UploadedFile
    }

    /// Validate, hash, create, validate the answer: everything before the PUT.
    func stage(
        accountId: String, _ source: UploadSource, filename: String, contentType: String?,
        requestOptions: RequestOptions
    ) async throws -> Staged {
        try Self.checkFilename(filename)
        let type = contentType.flatMap { $0.isEmpty ? nil : $0 } ?? Self.contentType(forFilename: filename)
        let body = try Self.uploadBody(source)
        let created: DirectUpload
        do {
            created = try await createDirect(
                accountId: accountId,
                req: CreateDirectUploadRequest(blob: DirectUploadBlob(
                    byteSize: Int(body.length), checksum: body.contentMD5, contentType: type, filename: filename)),
                requestOptions: requestOptions)
        } catch let error as FizzyError {
            // The API's own answer, mapped as for any generated call.
            throw error
        } catch {
            if HTTPClient.isCancellation(error) { throw CancellationError() }
            // An answer the SDK couldn't read (a decoding error): fixed text
            // only, since a 2xx create's body carries the signed URL.
            throw FizzyError.api(
                message: "The direct upload's answer could not be read", httpStatus: 200, hint: nil, requestId: nil)
        }
        let config = accountClient.client.config
        guard !created.signedId.isEmpty else { throw Self.unusableAnswer("signed_id") }
        guard !created.attachableSgid.isEmpty else { throw Self.unusableAnswer("attachable_sgid") }
        guard !created.directUpload.url.isEmpty else { throw Self.unusableAnswer("direct_upload.url") }
        let url = try Self.checkStorageURL(created.directUpload.url, config: config)
        let hop = StorageHop(
            url: url, headers: Self.storageHeaders(created.directUpload.headers, length: body.length, userAgent: config.userAgent))
        let file = UploadedFile(
            signedId: created.signedId, attachableSgid: created.attachableSgid,
            filename: created.filename.isEmpty ? filename : created.filename,
            contentType: created.contentType.isEmpty ? type : created.contentType,
            byteSize: Int64(created.byteSize))
        return Staged(hop: hop, body: body, file: file)
    }

    static func unusableAnswer(_ field: String) -> FizzyError {
        .api(message: "The direct upload's answer has no \(field)", httpStatus: 200, hint: nil, requestId: nil)
    }

    static func checkFilename(_ filename: String) throws {
        guard !filename.isEmpty, filename != "/" else {
            throw FizzyError.usage(message: "An upload needs a filename", hint: nil)
        }
    }

    /// The source checked, measured and hashed, before anything is sent.
    static func uploadBody(_ source: UploadSource) throws -> UploadBody {
        switch source {
        case .data(let data):
            var hasher = ContentMD5()
            hasher.update(data)
            return UploadBody(length: Int64(data.count), contentMD5: hasher.finalize(), kind: .data(data))
        case .file(let url):
            return try fileBody(url, hashing: true)
        case .stream(let length, let open):
            guard length >= 0 else {
                throw FizzyError.usage(message: "An upload stream's length must not be negative", hint: nil)
            }
            let opener = StreamOpener(open)
            let digest = try hash(opener.fresh(), length: length, what: "The upload stream")
            // A second fresh stream now, before the create: a one-shot stream
            // is refused before anything is staged, never buffered.
            _ = try opener.fresh()
            return UploadBody(length: length, contentMD5: digest, kind: .stream(opener))
        }
    }

    static func fileBody(_ url: URL, hashing: Bool) throws -> UploadBody {
        var isDirectory: ObjCBool = false
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            throw FizzyError.usage(message: "Not a file to upload: \(url.lastPathComponent)", hint: nil)
        }
        guard let length = fileSize(url) else {
            throw FizzyError.usage(message: "Cannot read the upload file's size: \(url.lastPathComponent)", hint: nil)
        }
        guard hashing else { return UploadBody(length: length, contentMD5: "", kind: .file(url)) }
        guard let stream = InputStream(url: url) else {
            throw FizzyError.usage(message: "Cannot read the upload file: \(url.lastPathComponent)", hint: nil)
        }
        let digest = try hash(stream, length: length, what: "The upload file \(url.lastPathComponent)")
        return UploadBody(length: length, contentMD5: digest, kind: .file(url))
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// The Content-MD5 of a stream's bytes, read in chunks, never whole. One
    /// that reads short of, or past, `length` is refused: the PUT would not send
    /// the bytes the digest names.
    static func hash(_ stream: InputStream, length: Int64, what: String) throws -> String {
        var hasher = ContentMD5()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total: Int64 = 0
        while true {
            // A large file stays cancellable while it is read.
            try Task.checkCancellation()
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 {
                // An error, not the end: a prefix's digest would name other bytes.
                throw FizzyError.usage(
                    message: "\(what) could not be read: \(stream.streamError?.localizedDescription ?? "read failed")",
                    hint: nil)
            }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            total += Int64(count)
        }
        guard total == length else {
            throw FizzyError.usage(message: "\(what) gave \(total) bytes, not the \(length) it is uploaded as", hint: nil)
        }
        return hasher.finalize()
    }

    /// The create's direct_upload.url, checked before anything is sent to it:
    /// absolute, no userinfo, and https, or plain http only where the client's
    /// own plain-HTTP policy for its base URL allows that host
    /// (`HTTPClient.requireSecureTransport`: loopback, a listed
    /// `developmentHTTPHosts` host, or `allowInsecure`). A
    /// refusal names at most the URL's origin.
    static func checkStorageURL(_ string: String, config: FizzyConfig) throws -> URL {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty
        else {
            throw FizzyError.usage(message: "The direct upload's direct_upload.url is not an absolute URL", hint: nil)
        }
        if carriesUserinfo(string) {
            throw FizzyError.usage(
                message: "Refusing to send the upload to direct_upload.url on \(displayOrigin(url)): it carries credentials (userinfo)",
                hint: nil)
        }
        switch scheme {
        case "https":
            return url
        case "http":
            do {
                try HTTPClient.requireSecureTransport(
                    url, allowInsecure: config.allowInsecure, developmentHosts: config.developmentHTTPHosts)
            } catch {
                throw FizzyError.usage(
                    message: "Refusing to send the upload over plain HTTP to direct_upload.url on \(displayOrigin(url))",
                    hint: "Only an https storage URL is used, or plain http where the base URL's own policy allows it")
            }
            return url
        default:
            throw FizzyError.usage(
                message: "Refusing to send the upload to direct_upload.url: \(scheme) is not https", hint: nil)
        }
    }

    /// The URL's scheme, host and port: all of it any message, hint or
    /// description renders. Its path and query can be the credential.
    static func displayOrigin(_ url: URL) -> String { HTTPClient.origin(of: url) }

    /// Headers the PUT never takes from the answer: the transport frames the
    /// request itself, and Content-Length is set from the bytes sent.
    static let framingHeaders: Set<String> = ["host", "content-length", "transfer-encoding", "connection", "user-agent"]

    /// Every direct_upload header exactly as given, but the framing ones, then
    /// an exact Content-Length and the SDK's User-Agent.
    static func storageHeaders(_ given: [String: String], length: Int64, userAgent: String) -> [String: String] {
        var headers = given.filter { !framingHeaders.contains(asciiLowercased($0.key)) }
        headers["Content-Length"] = String(length)
        headers["User-Agent"] = userAgent
        return headers
    }

    /// ASCII folding only: `lowercased()` folds some non-ASCII names (the
    /// Kelvin sign) onto ASCII ones.
    static func asciiLowercased(_ name: String) -> String {
        String(decoding: name.utf8.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }, as: UTF8.self)
    }

    /// Whether two URLs name the same resource: the same origin (scheme and
    /// host without case, the default port filled in) and the same
    /// percent-encoded path and query, byte for byte. Decoded accessors would
    /// equate `a%2Fb` with `a/b`, which a storage service need not.
    static func isSameResource(_ a: URL, _ b: URL) -> Bool {
        guard let ca = URLComponents(url: a, resolvingAgainstBaseURL: true),
              let cb = URLComponents(url: b, resolvingAgainstBaseURL: true)
        else { return false }
        return HTTPClient.origin(of: a) == HTTPClient.origin(of: b)
            && ca.percentEncodedPath == cb.percentEncodedPath
            && ca.percentEncodedQuery == cb.percentEncodedQuery
    }

    // MARK: The storage hop

    /// How a storage PUT attempt timed out, as an error message's tail, when
    /// it did: the watchdog's stall, or URLSession's own timer (its idle
    /// backstop) lapsing in `phase`. Nil for any other failure.
    static func storageTimeout(_ error: any Error, phase: StorageWatchdog.Phase) -> String? {
        if let stall = error as? StorageStall {
            return "stalled: no bytes moved for \(describe(stall.after)) while \(stall.phase)"
        }
        if (error as? URLError)?.code == .timedOut { return "timed out while \(phase)" }
        return nil
    }

    /// A bound as an error message says it: whole seconds, else milliseconds.
    static func describe(_ seconds: TimeInterval) -> String {
        if seconds >= 1, seconds.rounded() == seconds { return "\(Int(seconds)) seconds" }
        return "\(Int((seconds * 1000).rounded())) ms"
    }

    /// Statuses the PUT is resent on, besides a network error.
    static let storageRetryStatuses: Set<Int> = [429, 502, 503, 504]

    static let storageHints: [Int: String] = [
        403: "The storage service refused the upload: its URL has expired, or the request didn't match the size, type or checksum it was made for. Start a new upload.",
        404: "The upload's URL has expired or was never valid. Start a new upload.",
        422: "The file sent didn't match the size, type or checksum its upload was created with.",
    ]

    /// The PUT of the bytes to storage. Never through the request executor or
    /// the auth strategy: it rides the client's storage transport alone, with
    /// exactly the hop's headers, so no Authorization, cookie, caller header
    /// or ETag validator goes with it, on the API's own origin too. No hooks
    /// fire. No redirect is followed (a 3xx is an api error). Resent from byte
    /// zero with the same headers on a network error or 429/502/503/504, up to
    /// the client's attempt cap (one when retries are off), honouring
    /// Retry-After.
    func sendToStorage(
        _ hop: StorageHop, body: UploadBody,
        progress: (@Sendable (_ sent: Int64, _ total: Int64) -> Void)?
    ) async throws {
        let config = accountClient.client.config
        let transport = accountClient.httpClient.storageTransport
        let policy = RetryConfig.default
        let maxAttempts = config.enableRetry ? max(policy.maxAttempts, 1) : 1
        let total = body.length
        let reporter = progress.map { StorageProgress($0, total: total) }
        let stallLimit = accountClient.httpClient.storageStallLimit

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            if attempt > 1 { reporter?.restart(attempt: attempt) }
            var request = URLRequest(url: hop.url)
            request.httpMethod = "PUT"
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalCacheData
            for (name, value) in hop.headers { request.setValue(value, forHTTPHeaderField: name) }
            var reopen: (@Sendable () -> InputStream?)?
            // Every streamed send hands over exactly the length hashed, from
            // byte zero; the storage service checks those bytes. A source that
            // ends short or can't be read is recorded here, for this attempt
            // alone. In-memory data is the bytes hashed.
            let failure = SourceFailure()
            // Bounds this attempt wherever no bytes move (README "Uploads").
            // The SDK's own transport reports its sends and the answer's
            // arrival; another transport is timed from the handover, re-armed
            // by its reads of a streamed body.
            let own = transport as? StorageTransport
            // Where the SDK's own session can't tell its task delegate the
            // answer apart from the task's end (corelibs), it is timed as an
            // app's transport is, by its reads of a streamed body. An
            // in-memory body stays `httpBody` there (corelibs gives a body
            // stream no length, and libcurl then sends it chunked on
            // HTTP/1.1, which a storage service can refuse), and the SDK sees
            // none of its progress: no watchdog times it, which could only
            // cap it as a whole. URLSession's idle timer, re-armed by the
            // task's own activity, is its bound.
            let delegated = own?.delegatesAnswer == true
            let streamed = total > 0 && { if case .data = body.kind { false } else { true } }()
            let idleTimed = own != nil && !delegated && !streamed
            // URLSession's idle timer: the bound where it alone times the
            // attempt, else a backstop past the stall bound. Never
            // config.timeoutInterval: that bounds API requests.
            // corelibs reads the interval in whole seconds, so a shortened
            // (test) bound is rounded up rather than down to none.
            request.timeoutInterval = idleTimed ? stallLimit.rounded(.up) : stallLimit + StorageBounds.idleBackstop
            let watchdog = StorageWatchdog(
                limit: stallLimit, connectLimit: total > 0 ? StorageBounds.connect : nil, expected: total,
                observesSends: delegated,
                phase: delegated ? .connecting : (streamed ? .sending : .awaiting))
            defer { watchdog.stop() }
            let exact: @Sendable (InputStream) -> InputStream = { source in
                ExactLengthInputStream(source: source, length: total, failure: failure, watchdog: watchdog)
            }
            if total == 0 {
                request.httpBody = Data()
            } else {
                switch body.kind {
                case .data(let data):
                    request.httpBody = data
                case .file(let url):
                    // Sent under the length it was hashed at: a file that has
                    // changed size since would be sent short or long.
                    guard Self.fileSize(url) == total, let stream = InputStream(url: url) else {
                        throw FizzyError.usage(
                            message: "The upload file \(url.lastPathComponent) changed while it was being uploaded",
                            hint: "Start a new upload")
                    }
                    request.httpBodyStream = exact(stream)
                    reopen = { Self.fileSize(url) == total ? InputStream(url: url).map(exact) : nil }
                case .stream(let opener):
                    request.httpBodyStream = exact(try opener.fresh())
                    reopen = { (try? opener.fresh()).map(exact) }
                }
            }

            let data: Data
            let response: URLResponse
            do {
                if let own {
                    // URLSession can deliver a send's last progress after its
                    // answer: one from an earlier attempt is dropped.
                    let onSent: (@Sendable (Int64) -> Void)?
                    if let reporter { onSent = { bytes in reporter.sent(bytes, attempt: attempt) } } else { onSent = nil }
                    if delegated {
                        (data, response) = try await own.sendWatched(request, watchdog: watchdog, onSent: onSent, reopen: reopen)
                    } else if idleTimed {
                        (data, response) = try await own.send(request, onSent: onSent, reopen: nil)
                    } else {
                        // A fresh body stream is made with the clock stopped,
                        // as `WatchedStorageDelegate` makes one.
                        let reopen = reopen.map { reopen in { @Sendable in watchdog.excluding(reopen) } }
                        let sending = request
                        (data, response) = try await sendWatched(watchdog: watchdog) {
                            try await own.send(sending, onSent: onSent, reopen: reopen)
                        }
                    }
                } else {
                    (data, response) = try await sendWatched(request, over: transport, watchdog: watchdog)
                }
            } catch {
                // A source failure is the cause, whatever the transport made
                // of it (URLSession wraps a body stream error as a network
                // one): never resent.
                if let sourceError = failure.error { throw sourceError }
                // The caller's cancellation is the caller's, even one that
                // lands as the watchdog lapses: a stall never stands in for it.
                if Task.isCancelled { throw CancellationError() }
                // A stall, or URLSession's own timer lapsing, before the
                // cancellation check: the watchdog ends a stalled attempt by
                // cancelling its task, which is no cancellation of the
                // caller's. Resent like any network failure.
                if let timeout = Self.storageTimeout(error, phase: watchdog.current) {
                    if attempt < maxAttempts {
                        try await Self.sleep(Self.backoff(attempt: attempt, policy: policy))
                        continue
                    }
                    throw FizzyError.network(
                        message: "The upload to storage on \(Self.displayOrigin(hop.url)) \(timeout)",
                        cause: Self.projectedStorageError(URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: hop.url])))
                }
                if HTTPClient.isCancellation(error) { throw CancellationError() }
                // Whatever the transport threw (a URLError, its own
                // FizzyError) can render the URL: the error is rebuilt from
                // fixed text, the origin and a projected cause.
                if attempt < maxAttempts {
                    try await Self.sleep(Self.backoff(attempt: attempt, policy: policy))
                    continue
                }
                throw FizzyError.network(
                    message: "The upload to storage on \(Self.displayOrigin(hop.url)) failed",
                    cause: Self.projectedStorageError(error))
            }
            _ = data  // The storage host's body is never read: it can echo the URL.
            guard let http = response as? HTTPURLResponse else {
                throw FizzyError.network(message: "Invalid response type", cause: nil)
            }
            // A 2xx is success. Any other answer to a send whose source failed
            // is that failure, never resent.
            if !(200..<300).contains(http.statusCode), let sourceError = failure.error { throw sourceError }
            if Self.storageRetryStatuses.contains(http.statusCode), attempt < maxAttempts,
               http.url.map({ Self.isSameResource($0, hop.url) }) ?? true {
                let retryAfter = Self.retryAfterSeconds(http.value(forHTTPHeaderField: "Retry-After"))
                // A Retry-After past the ceiling is not waited out: the
                // answer goes back as the storage error it is.
                if (retryAfter ?? 0) <= FizzyError.maxRetryAfterWaitSeconds {
                    try await Self.sleep(retryAfter.map(TimeInterval.init) ?? Self.backoff(attempt: attempt, policy: policy))
                    continue
                }
            }
            try Self.checkStorageAnswer(http, sentTo: hop.url)
            reporter?.finish()
            return
        }
    }

    /// The storage host's answer to the PUT: a 2xx from the URL it was sent
    /// to is success. An answer from any other URL (a redirect followed below
    /// the SDK) and a 3xx are api errors; anything else is the error its status
    /// maps to, with the upload's hint. Never the body, which is the storage
    /// host's text, nor more of a URL than its origin.
    static func checkStorageAnswer(_ response: HTTPURLResponse, sentTo url: URL) throws {
        let status = response.statusCode
        if let answered = response.url, !isSameResource(answered, url) {
            throw FizzyError.api(
                message: "The upload was answered at another URL, on \(displayOrigin(answered)), not direct_upload.url",
                httpStatus: status, hint: "Start a new upload", requestId: nil)
        }
        if (200..<300).contains(status) { return }
        if (300..<400).contains(status) {
            throw FizzyError.api(
                message: "The storage service answered the upload with a redirect (HTTP \(status)), which is not followed",
                httpStatus: status, hint: "Start a new upload", requestId: nil)
        }
        // Fixed text and the status only: no body, and no header but
        // Retry-After's number.
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After").map { ["Retry-After": $0] } ?? [:]
        let mapped = FizzyError.fromHTTPResponse(status: status, data: nil, headers: retryAfter, requestId: nil)
        throw hinted(mapped, storage: true)
    }

    /// The error with the upload's hint for its status when it carries none,
    /// and a message saying the storage service answered.
    static func hinted(_ error: FizzyError, storage: Bool) -> FizzyError {
        let blank = error.hint?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        let prefix = storage ? "The storage service answered the upload: " : ""
        switch error {
        case .forbidden(let message, let hint, let requestId):
            return .forbidden(message: prefix + message, hint: blank ? storageHints[403] : hint, requestId: requestId)
        case .notFound(let message, let hint, let requestId):
            return .notFound(message: prefix + message, hint: blank ? storageHints[404] : hint, requestId: requestId)
        case .validation(let message, let status, let hint, let requestId, let body):
            return .validation(
                message: prefix + message, httpStatus: status,
                hint: blank && status == 422 ? storageHints[422] : hint, requestId: requestId, body: body)
        case .auth(let message, let hint, let requestId):
            return .auth(message: prefix + message, hint: hint, requestId: requestId)
        case .rateLimit(let message, let retryAfter, let hint, let requestId):
            return .rateLimit(message: prefix + message, retryAfterSeconds: retryAfter, hint: hint, requestId: requestId)
        case .api(let message, let status, let hint, let requestId):
            return .api(message: prefix + message, httpStatus: status, hint: hint, requestId: requestId)
        default:
            return error
        }
    }

    /// A transport failure of the storage hop, projected before anything
    /// renders it: a URLError keeps its code and only the failing URL's
    /// origin (the Disk service's token is in its path, S3's signature in its
    /// query); a .network keeps its message with its cause projected; any
    /// other error keeps only its domain and code.
    static func projectedStorageError(_ error: any Error) -> any Error & Sendable {
        if let urlError = error as? URLError {
            var userInfo: [String: Any] = [:]
            let failing = urlError.failingURL ?? (urlError.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
            if let failing, let origin = URL(string: displayOrigin(failing)) {
                userInfo[NSURLErrorFailingURLErrorKey] = origin
                userInfo[NSURLErrorFailingURLStringErrorKey] = origin.absoluteString
            }
            return URLError(urlError.code, userInfo: userInfo)
        }
        if let fizzyError = error as? FizzyError {
            // Its message is the transport's text: only the class is kept.
            if case .network(_, let cause) = fizzyError {
                return FizzyError.network(message: "The storage transport reported a network error", cause: cause.map(projectedStorageError))
            }
            return NSError(domain: "FizzyError", code: fizzyError.exitCode)
        }
        if error is CancellationError { return CancellationError() }
        let nsError = error as NSError
        return NSError(domain: nsError.domain, code: nsError.code)
    }

    /// Retry-After as seconds: delta-seconds (0 included, so a resend can be
    /// immediate) or an HTTP date, saturated at
    /// ``FizzyError/maxRetryAfterSeconds``.
    static func retryAfterSeconds(_ value: String?) -> Int? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return FizzyError.retryAfterDelta(value) ?? FizzyError.parseRetryAfter(value)
    }

    /// The client's backoff for a resend: exponential from the default base,
    /// with jitter.
    static func backoff(attempt: Int, policy: RetryConfig) -> TimeInterval {
        let base: UInt64 = switch policy.backoff {
        case .exponential: policy.baseDelayMs * (1 << UInt64(attempt - 1))
        case .linear: policy.baseDelayMs * UInt64(attempt)
        case .constant: policy.baseDelayMs
        }
        return TimeInterval(base + UInt64.random(in: 0...100)) / 1000.0
    }

    static func sleep(_ seconds: TimeInterval) async throws {
        if seconds > 0 { try await Task.sleep(nanoseconds: HTTPClient.sleepNanoseconds(seconds)) }
        try Task.checkCancellation()
    }

    // MARK: Content types

    /// The content type a filename's extension names, else
    /// `application/octet-stream`.
    static func contentType(forFilename filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        #if canImport(UniformTypeIdentifiers)
        if !ext.isEmpty, let type = UTType(filenameExtension: ext)?.preferredMIMEType {
            return type
        }
        #endif
        return commonTypes[ext] ?? "application/octet-stream"
    }

    private static let commonTypes: [String: String] = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
        "webp": "image/webp", "heic": "image/heic", "svg": "image/svg+xml",
        "pdf": "application/pdf", "txt": "text/plain", "csv": "text/csv", "json": "application/json",
        "zip": "application/zip", "mp4": "video/mp4", "mov": "video/quicktime", "mp3": "audio/mpeg",
        "doc": "application/msword",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xls": "application/vnd.ms-excel",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "ppt": "application/vnd.ms-powerpoint",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ]
}

/// Progress for one upload's PUT: what the transport reports, back to 0 on a
/// resend, and the whole length once the PUT succeeds if the last report fell
/// short (a transport of the app's own reports nothing). A report from an
/// attempt other than the current one is dropped, as is any report after the
/// upload finished, and reports go out one at a time, so the callback never
/// sees an earlier send's bytes after a restart, or fewer bytes after the total.
final class StorageProgress: @unchecked Sendable {
    private let callback: @Sendable (_ sent: Int64, _ total: Int64) -> Void
    private let total: Int64
    private let lock = NSLock()
    // Guarded by `lock`.
    private var last: Int64 = -1
    private var attempt = 1
    private var finished = false

    init(_ callback: @escaping @Sendable (_ sent: Int64, _ total: Int64) -> Void, total: Int64) {
        self.callback = callback
        self.total = total
    }

    func sent(_ bytes: Int64, attempt: Int) {
        lock.withLock {
            guard attempt == self.attempt, !finished else { return }
            report(min(bytes, total))
        }
    }

    /// The resend that is attempt `attempt` starts: back to 0.
    func restart(attempt: Int) {
        lock.withLock {
            self.attempt = attempt
            report(0)
        }
    }

    func finish() {
        lock.withLock {
            finished = true
            if last != total { report(total) }
        }
    }

    // Called with `lock` held.
    private func report(_ value: Int64) {
        last = value
        callback(value, total)
    }
}

/// Content-MD5 (RFC 1864): the base64 of a body's 16-byte MD5 (RFC 1321), fed
/// in pieces. The platform's MD5 on every platform: swift-crypto's
/// `Insecure.MD5` (CryptoKit on Apple platforms, BoringSSL elsewhere), which the
/// SDK already depends on, so no fallback implementation is needed.
struct ContentMD5 {
    private var hasher = Insecure.MD5()

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        hasher.update(bufferPointer: bytes)
    }

    mutating func update(_ data: Data) {
        hasher.update(data: data)
    }

    /// The base64 of the 16-byte digest, with padding.
    func finalize() -> String {
        Data(hasher.finalize()).base64EncodedString()
    }
}

/// What went wrong with one attempt's source while it was sent, if anything:
/// it ended short of the length hashed, or a read failed. Each attempt has its
/// own, read only when the attempt failed.
final class SourceFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: FizzyError?

    var error: FizzyError? { lock.withLock { stored } }

    func record(_ error: FizzyError) {
        lock.withLock { if stored == nil { stored = error } }
    }
}

/// A body stream that hands over exactly `length` bytes of its source: never
/// more (a longer source is cut at `length`, and the storage service checks
/// those bytes), and fails the body, recording why, when the source ends
/// short of it or a read fails.
final class ExactLengthInputStream: InputStream, @unchecked Sendable {
    private let source: InputStream
    private let length: Int64
    private let failure: SourceFailure
    /// The attempt's watchdog: its clock stops while the source is read.
    private let watchdog: StorageWatchdog?
    private var delivered: Int64 = 0
    private var status: Stream.Status = .notOpen
    private var streamFailure: (any Error)?
    private weak var assignedDelegate: (any StreamDelegate)?

    init(source: InputStream, length: Int64, failure: SourceFailure, watchdog: StorageWatchdog? = nil) {
        self.source = source
        self.length = length
        self.failure = failure
        self.watchdog = watchdog
        super.init(data: Data())
    }

    override func open() {
        guard status == .notOpen else { return }
        // Opening the source (a file on a network mount, say) is the
        // source's time, not the network's: the watchdog's clock stops for it.
        if let watchdog { watchdog.excluding { source.open() } } else { source.open() }
        status = .open
    }

    override func close() {
        source.close()
        status = .closed
    }

    override var streamStatus: Stream.Status { status }
    override var streamError: (any Error)? { streamFailure }
    override var hasBytesAvailable: Bool { status == .open }

    override var delegate: (any StreamDelegate)? {
        get { assignedDelegate }
        set { assignedDelegate = newValue }
    }

    // swift-corelibs-foundation types a stream property as AnyObject, where
    // Darwin's Foundation has Any.
    #if canImport(FoundationNetworking)
    override func property(forKey key: Stream.PropertyKey) -> AnyObject? { nil }
    override func setProperty(_ property: AnyObject?, forKey key: Stream.PropertyKey) -> Bool { false }
    #else
    override func property(forKey key: Stream.PropertyKey) -> Any? { nil }
    override func setProperty(_ property: Any?, forKey key: Stream.PropertyKey) -> Bool { false }
    #endif
    override func schedule(in aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}
    override func remove(from aRunLoop: RunLoop, forMode mode: RunLoop.Mode) {}

    override func getBuffer(
        _ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, length len: UnsafeMutablePointer<Int>
    ) -> Bool { false }

    override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
        switch status {
        case .open: break
        case .atEnd: return 0
        default: return -1
        }
        if delivered == length {
            status = .atEnd
            watchdog?.bodyEnded()
            return 0
        }
        let want = Int(min(Int64(len), length - delivered))
        var got = 0
        var sawEnd = false
        var failed = false
        // The caller's source is read with the watchdog's clock stopped: a
        // slow source is not a stalled network. Bytes handed over restart it.
        watchdog?.pause()
        while got < want {
            let count = source.read(buffer + got, maxLength: want - got)
            if count < 0 {
                failed = true
                break
            }
            if count == 0 {
                sawEnd = true
                break
            }
            got += count
        }
        watchdog?.resume(yielded: got > 0 && !failed)
        if failed {
            return fail(.usage(
                message: "The upload source could not be read: \(source.streamError?.localizedDescription ?? "read failed")",
                hint: nil))
        }
        // Ending under the length would send a short body under a full
        // Content-Length: the body fails instead. The failure is recorded as
        // soon as the end is seen, even when this read still hands over the
        // bytes it got: a transport that stops reading here and answers (or
        // throws) must still find the source failure, not resend.
        if sawEnd && delivered + Int64(got) < length {
            let short = FizzyError.usage(
                message: "The upload source changed after it was hashed: it ended at \(delivered + Int64(got)) of \(length) bytes",
                hint: "Start a new upload with the file as it is now")
            if got == 0 { return fail(short) }
            failure.record(short)
        }
        delivered += Int64(got)
        if delivered == length { watchdog?.bodyEnded() }
        return got
    }

    private func fail(_ error: FizzyError) -> Int {
        failure.record(error)
        status = .error
        streamFailure = NSError(domain: "FizzyUploadBody", code: 1)
        return -1
    }
}
