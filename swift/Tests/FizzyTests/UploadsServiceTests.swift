import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import Fizzy
@testable import FizzySDKCore

/// CreateDirectUpload's wire contract, from Rails' DirectUploadsController: the
/// file's fields go under `blob` (`params.expect(blob: [...])`), and the
/// response carries `signed_id`, `attachable_sgid` and the storage service's
/// upload headers keyed by HTTP header name, every one of which the PUT to
/// storage must send.
@Suite("Uploads Service Tests")
struct UploadsServiceTests {
    static let directUpload = #"{"id":"blob-1","key":"k1","filename":"a.png","content_type":"image/png","byte_size":3,"checksum":"rL0Y20zC+Fzt72VPzMSk2A==","direct_upload":{"url":"https://storage.example.com/upload","headers":{"Content-Type":"image/png","Content-MD5":"rL0Y20zC+Fzt72VPzMSk2A==","Content-Disposition":"inline; filename=\"a.png\"","x-amz-meta-custom_key":"v1"}},"signed_id":"signed-123","attachable_sgid":"sgid-456"}"#

    final class AnsweringTransport: Transport, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [URLRequest] = []
        let status: Int
        let body: String

        init(status: Int, body: String) {
            self.status = status
            self.body = body
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.withLock { requests.append(request) }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(body.utf8), response)
        }
    }

    private func client(_ transport: AnsweringTransport) -> FizzyClient {
        FizzyClient(
            tokenProvider: StaticTokenProvider("token"),
            userAgent: "test/1.0",
            config: FizzyConfig(baseURL: "https://fizzy.do", enableRetry: false),
            transport: transport
        )
    }

    private let request = CreateDirectUploadRequest(blob: DirectUploadBlob(
        byteSize: 3, checksum: "rL0Y20zC+Fzt72VPzMSk2A==", contentType: "image/png", filename: "a.png"))

    @Test("createDirect sends the file under blob and keeps every upload header verbatim")
    func sendsBlobAndKeepsHeaders() async throws {
        let transport = AnsweringTransport(status: 200, body: Self.directUpload)

        let upload = try await client(transport).uploads.createDirect(accountId: "999", req: request)

        let sent = try #require(transport.requests.last)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.path == "/999/rails/active_storage/direct_uploads")
        let body = try #require(JSONSerialization.jsonObject(with: sent.httpBody ?? Data()) as? NSDictionary)
        #expect(body == [
            "blob": [
                "filename": "a.png",
                "content_type": "image/png",
                "byte_size": 3,
                "checksum": "rL0Y20zC+Fzt72VPzMSk2A==",
            ],
        ] as NSDictionary)

        #expect(upload.signedId == "signed-123")
        #expect(upload.attachableSgid == "sgid-456")
        // The decoder's snake-case key strategy must leave a dictionary's keys alone.
        #expect(upload.directUpload.headers == [
            "Content-Type": "image/png",
            "Content-MD5": "rL0Y20zC+Fzt72VPzMSk2A==",
            "Content-Disposition": "inline; filename=\"a.png\"",
            "x-amz-meta-custom_key": "v1",
        ])
    }

    @Test("createDirect surfaces a validation error")
    func validationError() async throws {
        let transport = AnsweringTransport(status: 422, body: #"{"error":"Validation failed"}"#)

        await #expect(throws: FizzyError.self) {
            _ = try await client(transport).uploads.createDirect(accountId: "999", req: request)
        }
    }
}
