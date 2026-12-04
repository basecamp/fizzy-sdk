import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Abstraction over URL loading for testability.
///
/// Production code uses `URLSessionTransport`; tests use `MockTransport`.
public protocol Transport: Sendable {
    /// Loads data for the given request.
    ///
    /// - Parameter request: The URL request to execute.
    /// - Returns: A tuple of the response data and URL response.
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// Production transport that delegates to `URLSession`.
public struct URLSessionTransport: Transport, Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        // Not set here: unverified on swift-corelibs-foundation, and no CI runs it.
        // SECURITY.md names the limit.
        try await session.data(for: request)
        #else
        // A task-level delegate refuses a redirect that leaves the request's origin, so
        // the redirect response comes back as the answer and HTTPClient refuses it.
        // URLSession would otherwise follow it stripping only Authorization: a Cookie, or
        // any header an AuthStrategy set, went with it. A task delegate shadows the
        // session delegate only for the callbacks it implements, so the caller's own
        // still handles auth challenges, pinning and metrics.
        try await session.data(for: request, delegate: SameOriginRedirectDelegate())
        #endif
    }
}

#if !canImport(FoundationNetworking)
/// Follows a redirect only while it stays on the origin of the task's first request.
private final class SameOriginRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url?.absoluteString,
              let original = task.originalRequest?.url?.absoluteString,
              isSameOrigin(target, original) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
#endif
