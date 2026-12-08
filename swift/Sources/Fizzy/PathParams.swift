import Foundation

/// RFC 3986's unreserved characters, the only ones a path parameter keeps raw.
private let unreservedCharacters: CharacterSet = {
    var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
    set.insert(charactersIn: "-._~")
    return set
}()

/// Percent-encodes a value as one path segment: everything but RFC 3986's
/// unreserved characters, as UTF-8.
func encodePathSegment(_ value: String) -> String {
    // Every String is valid Unicode, so encoding cannot fail; the fallback
    // only satisfies the optional.
    value.addingPercentEncoding(withAllowedCharacters: unreservedCharacters) ?? value
}

/// One path parameter of a generated operation, escaped as exactly one path
/// segment, so a value carrying "/", "?", "#", "%" or a space stays inside its
/// own segment instead of changing the request target.
///
/// A value that cannot be one segment at all is refused before anything is
/// sent: an empty value collapses its segment, and "." and ".." are dot
/// segments a server or proxy resolves against the rest of the path. Every
/// Fizzy SDK refuses the same three.
///
/// - Throws: ``FizzyError/usage(message:hint:)`` for an empty, "." or ".." value.
package func pathParam(_ value: some CustomStringConvertible) throws -> String {
    let text = value.description
    if text.isEmpty || text == "." || text == ".." {
        throw FizzyError.usage(
            message: "\(String(reflecting: text)) is not a path parameter value",
            hint: "A path parameter must be one non-empty path segment other than \".\" or \"..\"."
        )
    }
    return encodePathSegment(text)
}
