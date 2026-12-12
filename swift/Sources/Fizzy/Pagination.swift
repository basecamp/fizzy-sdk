import Foundation

/// Metadata about a paginated list response.
public struct ListMeta: Sendable, Equatable {
    /// True when results were truncated (by `maxItems` or page safety cap).
    public let truncated: Bool

    public init(truncated: Bool = false) {
        self.truncated = truncated
    }
}

/// Options for controlling pagination behavior.
public struct PaginationOptions: Sendable {
    /// Maximum number of items to return across all pages.
    /// When nil or 0, all pages are fetched.
    public let maxItems: Int?

    public init(maxItems: Int? = nil) {
        self.maxItems = maxItems
    }
}

/// A paginated list result that conforms to `RandomAccessCollection`.
///
/// Acts like a Swift `Array` -- supports `for-in`, `.count`, subscripting,
/// `.map()`, `.filter()`, and all other collection operations. The `.meta`
/// property provides pagination metadata.
///
/// ```swift
/// let cards = try await client.cards.list(boardId: 1)
/// print("Showing \(cards.count) cards")
/// for card in cards { print(card.title) }
/// let titles = cards.map(\.title)
/// ```
public struct ListResult<Element: Sendable>: Sendable {
    /// The underlying items.
    public let items: [Element]
    /// Pagination metadata.
    public let meta: ListMeta

    /// Creates a new list result.
    public init(_ items: [Element], meta: ListMeta) {
        self.items = items
        self.meta = meta
    }

    /// Creates an empty list result.
    public init() {
        self.items = []
        self.meta = ListMeta()
    }
}

// MARK: - RandomAccessCollection

extension ListResult: RandomAccessCollection {
    public typealias Index = Int

    public var startIndex: Int { items.startIndex }
    public var endIndex: Int { items.endIndex }

    public subscript(position: Int) -> Element {
        items[position]
    }
}

// MARK: - Single-Page Reads

/// One page of a link-paginated list, read with a page sibling such as
/// `boards.listPage(accountId:)` ("Single-page reads" in the README).
///
/// A page read sends exactly one request and returns that page's items with a
/// continuation for the page after it. The continuation is a plain string: a
/// caller can persist it (a cache, a scroll position) and pass the same string
/// back to the same page sibling later. Treat it as opaque; its form may change.
///
/// `Page` is an immutable value and a `RandomAccessCollection` over its
/// items, so it supports `for-in`, `.count`, subscripting and `.map()` like
/// `ListResult`.
///
/// ```swift
/// let first = try await client.boards.listPage(accountId: "12345")
/// let saved: String? = first.next            // persist as a plain string
/// let second = try await client.boards.listPage(accountId: "12345", continuation: saved)
/// ```
public struct Page<Item: Sendable>: Sendable {
    /// This page's items, decoded exactly as the walking method decodes them.
    public let items: [Item]
    /// The continuation for the page after this one: the absolute URL of the
    /// response's `Link: rel="next"` target. Nil on the last page.
    public let next: String?
    /// The `X-Total-Count` header, or nil when the response did not carry one
    /// (Fizzy sends none today).
    public let totalCount: Int?

    /// True when a further page exists (`next` is not nil).
    public var hasNext: Bool { next != nil }

    /// Creates a page.
    public init(_ items: [Item], next: String?, totalCount: Int?) {
        self.items = items
        self.next = next
        self.totalCount = totalCount
    }
}

extension Page: RandomAccessCollection {
    public typealias Index = Int

    public var startIndex: Int { items.startIndex }
    public var endIndex: Int { items.endIndex }

    public subscript(position: Int) -> Item {
        items[position]
    }
}

extension Page: Equatable where Item: Equatable {}

// MARK: - Pagination Utilities

/// Parses the `X-Total-Count` header for a page read: a non-negative decimal
/// integer (surrounding whitespace ignored), or nil when the header is absent
/// or anything else (a sign, a fraction, a value past `Int.max`).
func parseTotalCountIfPresent(_ value: String?) -> Int? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty,
          trimmed.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) })
    else { return nil }
    return Int(trimmed)
}

/// Parses the next URL from a Link header.
///
/// Looks for `rel="next"` in the header value.
///
/// - Parameter linkHeader: The Link header value.
/// - Returns: The URL for the next page, or nil if not found.
func parseNextLink(_ linkHeader: String?) -> String? {
    guard let linkHeader, !linkHeader.isEmpty else { return nil }

    for part in linkHeader.split(separator: ",") {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        if trimmed.contains("rel=\"next\"") {
            guard let start = trimmed.firstIndex(of: "<"),
                  let end = trimmed.firstIndex(of: ">"),
                  start < end
            else { continue }
            return String(trimmed[trimmed.index(after: start)..<end])
        }
    }
    return nil
}

/// Resolves a possibly-relative URL against a base URL.
///
/// If target is already absolute, it is returned unchanged.
func resolveURL(base: String, target: String) -> String {
    guard let baseURL = URL(string: base) else { return target }
    guard let resolved = URL(string: target, relativeTo: baseURL) else { return target }
    return resolved.absoluteString
}

/// Checks whether two absolute URLs share the same origin (scheme + host + port).
package func isSameOrigin(_ a: String, _ b: String) -> Bool {
    guard let urlA = URLComponents(string: a),
          let urlB = URLComponents(string: b)
    else { return false }

    // Scheme and host compare case-insensitively (RFC 3986 §6.2.2.1).
    return urlA.scheme?.lowercased() == urlB.scheme?.lowercased()
        && urlA.host?.lowercased() == urlB.host?.lowercased()
        && (urlA.port ?? defaultPort(for: urlA.scheme)) == (urlB.port ?? defaultPort(for: urlB.scheme))
}

/// Whether a URL names a user or password, which a redirect must never carry.
package func carriesUserinfo(_ url: String) -> Bool {
    let components = URLComponents(string: url)
    return components?.user != nil || components?.password != nil
}

private func defaultPort(for scheme: String?) -> Int? {
    switch scheme?.lowercased() {
    case "https": 443
    case "http": 80
    default: nil
    }
}
