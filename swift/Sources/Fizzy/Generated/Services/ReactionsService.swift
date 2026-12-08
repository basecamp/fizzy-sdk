// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedUser

/// The `ReactionsService` surface as a protocol, for injecting a test double.
///
/// Depend on `any ReactionsServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.reactions` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol ReactionsServiceProtocol: Sendable {
    func createForCard(accountId: String, cardNumber: Int, req: CreateCardReactionRequest, requestOptions: RequestOptions) async throws -> Reaction
    func createForComment(accountId: String, cardNumber: Int, commentId: String, req: CreateCommentReactionRequest, requestOptions: RequestOptions) async throws -> Reaction
    func deleteForCard(accountId: String, cardNumber: Int, reactionId: String, requestOptions: RequestOptions) async throws
    func deleteForComment(accountId: String, cardNumber: Int, commentId: String, reactionId: String, requestOptions: RequestOptions) async throws
    func listForCard(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> [Reaction]
    func listForComment(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions) async throws -> [Reaction]
}

extension ReactionsServiceProtocol {
    public func createForCard(accountId: String, cardNumber: Int, req: CreateCardReactionRequest) async throws -> Reaction {
        return try await createForCard(accountId: accountId, cardNumber: cardNumber, req: req, requestOptions: .init())
    }
    public func createForComment(accountId: String, cardNumber: Int, commentId: String, req: CreateCommentReactionRequest) async throws -> Reaction {
        return try await createForComment(accountId: accountId, cardNumber: cardNumber, commentId: commentId, req: req, requestOptions: .init())
    }
    public func deleteForCard(accountId: String, cardNumber: Int, reactionId: String) async throws {
        try await deleteForCard(accountId: accountId, cardNumber: cardNumber, reactionId: reactionId, requestOptions: .init())
    }
    public func deleteForComment(accountId: String, cardNumber: Int, commentId: String, reactionId: String) async throws {
        try await deleteForComment(accountId: accountId, cardNumber: cardNumber, commentId: commentId, reactionId: reactionId, requestOptions: .init())
    }
    public func listForCard(accountId: String, cardNumber: Int) async throws -> [Reaction] {
        return try await listForCard(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func listForComment(accountId: String, cardNumber: Int, commentId: String) async throws -> [Reaction] {
        return try await listForComment(accountId: accountId, cardNumber: cardNumber, commentId: commentId, requestOptions: .init())
    }
}

extension ReactionsServiceProtocol where Self: FizzyFake {
    public func createForCard(accountId: String, cardNumber: Int, req: CreateCardReactionRequest, requestOptions: RequestOptions) async throws -> Reaction {
        throw NotFakedError(service: "ReactionsService", method: "createForCard", requirement: "createForCard(accountId:cardNumber:req:requestOptions:)")
    }
    public func createForComment(accountId: String, cardNumber: Int, commentId: String, req: CreateCommentReactionRequest, requestOptions: RequestOptions) async throws -> Reaction {
        throw NotFakedError(service: "ReactionsService", method: "createForComment", requirement: "createForComment(accountId:cardNumber:commentId:req:requestOptions:)")
    }
    public func deleteForCard(accountId: String, cardNumber: Int, reactionId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "ReactionsService", method: "deleteForCard", requirement: "deleteForCard(accountId:cardNumber:reactionId:requestOptions:)")
    }
    public func deleteForComment(accountId: String, cardNumber: Int, commentId: String, reactionId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "ReactionsService", method: "deleteForComment", requirement: "deleteForComment(accountId:cardNumber:commentId:reactionId:requestOptions:)")
    }
    public func listForCard(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws -> [Reaction] {
        throw NotFakedError(service: "ReactionsService", method: "listForCard", requirement: "listForCard(accountId:cardNumber:requestOptions:)")
    }
    public func listForComment(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions) async throws -> [Reaction] {
        throw NotFakedError(service: "ReactionsService", method: "listForComment", requirement: "listForComment(accountId:cardNumber:commentId:requestOptions:)")
    }
}

public final class ReactionsService: BaseService, @unchecked Sendable {
    public func createForCard(accountId: String, cardNumber: Int, req: CreateCardReactionRequest, requestOptions: RequestOptions = .init()) async throws -> Reaction {
        return try await request(
            OperationInfo(service: "Reactions", operation: "CreateCardReaction", resourceType: "card_reaction", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/reactions.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateCardReaction"),
            requestOptions: requestOptions
        )
    }

    public func createForComment(accountId: String, cardNumber: Int, commentId: String, req: CreateCommentReactionRequest, requestOptions: RequestOptions = .init()) async throws -> Reaction {
        return try await request(
            OperationInfo(service: "Reactions", operation: "CreateCommentReaction", resourceType: "comment_reaction", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments/\(pathParam(commentId))/reactions.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateCommentReaction"),
            requestOptions: requestOptions
        )
    }

    public func deleteForCard(accountId: String, cardNumber: Int, reactionId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Reactions", operation: "DeleteCardReaction", resourceType: "card_reaction", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/reactions/\(pathParam(reactionId))",
            retryConfig: Metadata.retryConfig(for: "DeleteCardReaction"),
            requestOptions: requestOptions
        )
    }

    public func deleteForComment(accountId: String, cardNumber: Int, commentId: String, reactionId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Reactions", operation: "DeleteCommentReaction", resourceType: "comment_reaction", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments/\(pathParam(commentId))/reactions/\(pathParam(reactionId))",
            retryConfig: Metadata.retryConfig(for: "DeleteCommentReaction"),
            requestOptions: requestOptions
        )
    }

    public func listForCard(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws -> [Reaction] {
        return try await request(
            OperationInfo(service: "Reactions", operation: "ListCardReactions", resourceType: "card_reaction", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/reactions.json",
            retryConfig: Metadata.retryConfig(for: "ListCardReactions"),
            requestOptions: requestOptions
        )
    }

    public func listForComment(accountId: String, cardNumber: Int, commentId: String, requestOptions: RequestOptions = .init()) async throws -> [Reaction] {
        return try await request(
            OperationInfo(service: "Reactions", operation: "ListCommentReactions", resourceType: "comment_reaction", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/comments/\(pathParam(commentId))/reactions.json",
            retryConfig: Metadata.retryConfig(for: "ListCommentReactions"),
            requestOptions: requestOptions
        )
    }
}

extension ReactionsService: ReactionsServiceProtocol {}
