import Foundation

/// Opts a test double into a body for every requirement of the generated
/// service protocols (`BoardsServiceProtocol`, `CardsServiceProtocol`, ...),
/// as basecamp-sdk SPEC §18 "Service Test Doubles" describes.
///
/// A fake that conforms to a service protocol and to `FizzyFake` implements
/// only the methods its test reaches; every other method throws
/// `NotFakedError`. Operations the SDK gains later arrive with the same body,
/// so a fake that already compiles needs nothing new for them, unless a
/// new requirement collides with a member the fake declares itself.
///
/// ```swift
/// struct FakeBoards: BoardsServiceProtocol, FizzyFake {
///     let board: Board
///     func get(accountId: String, boardId: String, requestOptions _: RequestOptions) async throws -> Board { board }
/// }
/// ```
///
/// Implement a method by its requirement's full signature, which ends in
/// `requestOptions: RequestOptions` and keeps an `options` parameter where
/// the method has one: `get(accountId:boardId:requestOptions:)`, not
/// `get(accountId:boardId:)`. A fake's own `get(accountId:boardId:)` compiles, but it only shadows the
/// convenience, so a caller holding the protocol type still reaches the
/// requirement and gets a `NotFakedError` that names it. The protocols
/// refine `Sendable`, so a fake that records calls is an `actor` rather
/// than a class with mutable state.
///
/// Production code depends on `any BoardsServiceProtocol` and is handed
/// `client.boards`, which satisfies it. The generated service classes do not
/// conform to `FizzyFake`, so they get none of these bodies: each must
/// implement every requirement itself, and the compiler holds it to that.
public protocol FizzyFake {}

/// Thrown by a `FizzyFake` for a service method the fake did not implement.
public struct NotFakedError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    /// The service class whose method was called, e.g. `"BoardsService"`.
    public let service: String
    /// The method's base name, e.g. `"get"`.
    public let method: String
    /// The requirement's full selector, e.g. `"get(accountId:boardId:requestOptions:)"`,
    /// when the generated body knows it.
    public let requirement: String?

    public init(service: String, method: String, requirement: String? = nil) {
        self.service = service
        self.method = method
        self.requirement = requirement
    }

    public var description: String {
        guard let requirement else {
            return "\(service).\(method) is not faked: implement it in the fake that conforms to FizzyFake"
        }
        var message = "\(service)Protocol.\(requirement) isn't faked."
        let suffix = "requestOptions:)"
        if requirement.hasSuffix(suffix) {
            // "get(accountId:boardId:requestOptions:)" -> "get(accountId:boardId:)"
            message += " If you implemented \(requirement.dropLast(suffix.count))), add requestOptions _: RequestOptions"
        }
        return message
    }

    public var errorDescription: String? { description }
}
