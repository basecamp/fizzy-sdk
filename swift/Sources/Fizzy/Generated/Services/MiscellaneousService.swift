// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

/// The `MiscellaneousService` surface as a protocol, for injecting a test double.
///
/// Depend on `any MiscellaneousServiceProtocol` where code should be testable without
/// HTTP; `FizzyClient.miscellaneous` satisfies it. A fake conforms to
/// `FizzyFake` as well and implements only what its test calls; every other
/// method throws `NotFakedError`.
public protocol MiscellaneousServiceProtocol: Sendable {
    func createAccessToken(req: CreateAccessTokenRequest, requestOptions: RequestOptions) async throws -> AccessToken
    func createAccountExport(accountId: String, requestOptions: RequestOptions) async throws -> AccountExport
    func createPushSubscription(accountId: String, userId: String, req: CreatePushSubscriptionRequest, requestOptions: RequestOptions) async throws
    func deleteAccessToken(accessTokenId: String, requestOptions: RequestOptions) async throws
    func deletePushSubscription(accountId: String, userId: String, pushSubscriptionId: String, requestOptions: RequestOptions) async throws
    func deleteUserAvatar(accountId: String, userId: String, requestOptions: RequestOptions) async throws
    func accountExport(accountId: String, exportId: String, requestOptions: RequestOptions) async throws -> AccountExport
    func accountSettings(accountId: String, requestOptions: RequestOptions) async throws -> AccountSettings
    func joinCode(accountId: String, requestOptions: RequestOptions) async throws -> JoinCode
    func notificationSettings(accountId: String, requestOptions: RequestOptions) async throws -> NotificationSettings
    func listAccessTokens(requestOptions: RequestOptions) async throws -> [AccessToken]
    func markCardRead(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func markCardUnread(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws
    func moveColumnLeft(accountId: String, columnId: String, requestOptions: RequestOptions) async throws
    func moveColumnRight(accountId: String, columnId: String, requestOptions: RequestOptions) async throws
    func resetJoinCode(accountId: String, requestOptions: RequestOptions) async throws
    func updateAccountEntropy(accountId: String, req: UpdateAccountEntropyRequest, requestOptions: RequestOptions) async throws -> AccountSettings
    func updateAccountSettings(accountId: String, req: UpdateAccountSettingsRequest, requestOptions: RequestOptions) async throws
    func updateBoardEntropy(accountId: String, boardId: String, req: UpdateBoardEntropyRequest, requestOptions: RequestOptions) async throws -> Board
    func updateBoardInvolvement(accountId: String, boardId: String, req: UpdateBoardInvolvementRequest, requestOptions: RequestOptions) async throws
    func updateJoinCode(accountId: String, req: UpdateJoinCodeRequest, requestOptions: RequestOptions) async throws
    func updateNotificationSettings(accountId: String, req: UpdateNotificationSettingsRequest, requestOptions: RequestOptions) async throws
    func updateUserRole(accountId: String, userId: String, req: UpdateUserRoleRequest, requestOptions: RequestOptions) async throws
}

extension MiscellaneousServiceProtocol {
    public func createAccessToken(req: CreateAccessTokenRequest) async throws -> AccessToken {
        return try await createAccessToken(req: req, requestOptions: .init())
    }
    public func createAccountExport(accountId: String) async throws -> AccountExport {
        return try await createAccountExport(accountId: accountId, requestOptions: .init())
    }
    public func createPushSubscription(accountId: String, userId: String, req: CreatePushSubscriptionRequest) async throws {
        try await createPushSubscription(accountId: accountId, userId: userId, req: req, requestOptions: .init())
    }
    public func deleteAccessToken(accessTokenId: String) async throws {
        try await deleteAccessToken(accessTokenId: accessTokenId, requestOptions: .init())
    }
    public func deletePushSubscription(accountId: String, userId: String, pushSubscriptionId: String) async throws {
        try await deletePushSubscription(accountId: accountId, userId: userId, pushSubscriptionId: pushSubscriptionId, requestOptions: .init())
    }
    public func deleteUserAvatar(accountId: String, userId: String) async throws {
        try await deleteUserAvatar(accountId: accountId, userId: userId, requestOptions: .init())
    }
    public func accountExport(accountId: String, exportId: String) async throws -> AccountExport {
        return try await accountExport(accountId: accountId, exportId: exportId, requestOptions: .init())
    }
    public func accountSettings(accountId: String) async throws -> AccountSettings {
        return try await accountSettings(accountId: accountId, requestOptions: .init())
    }
    public func joinCode(accountId: String) async throws -> JoinCode {
        return try await joinCode(accountId: accountId, requestOptions: .init())
    }
    public func notificationSettings(accountId: String) async throws -> NotificationSettings {
        return try await notificationSettings(accountId: accountId, requestOptions: .init())
    }
    public func listAccessTokens() async throws -> [AccessToken] {
        return try await listAccessTokens(requestOptions: .init())
    }
    public func markCardRead(accountId: String, cardNumber: Int) async throws {
        try await markCardRead(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func markCardUnread(accountId: String, cardNumber: Int) async throws {
        try await markCardUnread(accountId: accountId, cardNumber: cardNumber, requestOptions: .init())
    }
    public func moveColumnLeft(accountId: String, columnId: String) async throws {
        try await moveColumnLeft(accountId: accountId, columnId: columnId, requestOptions: .init())
    }
    public func moveColumnRight(accountId: String, columnId: String) async throws {
        try await moveColumnRight(accountId: accountId, columnId: columnId, requestOptions: .init())
    }
    public func resetJoinCode(accountId: String) async throws {
        try await resetJoinCode(accountId: accountId, requestOptions: .init())
    }
    public func updateAccountEntropy(accountId: String, req: UpdateAccountEntropyRequest) async throws -> AccountSettings {
        return try await updateAccountEntropy(accountId: accountId, req: req, requestOptions: .init())
    }
    public func updateAccountSettings(accountId: String, req: UpdateAccountSettingsRequest) async throws {
        try await updateAccountSettings(accountId: accountId, req: req, requestOptions: .init())
    }
    public func updateBoardEntropy(accountId: String, boardId: String, req: UpdateBoardEntropyRequest) async throws -> Board {
        return try await updateBoardEntropy(accountId: accountId, boardId: boardId, req: req, requestOptions: .init())
    }
    public func updateBoardInvolvement(accountId: String, boardId: String, req: UpdateBoardInvolvementRequest) async throws {
        try await updateBoardInvolvement(accountId: accountId, boardId: boardId, req: req, requestOptions: .init())
    }
    public func updateJoinCode(accountId: String, req: UpdateJoinCodeRequest) async throws {
        try await updateJoinCode(accountId: accountId, req: req, requestOptions: .init())
    }
    public func updateNotificationSettings(accountId: String, req: UpdateNotificationSettingsRequest) async throws {
        try await updateNotificationSettings(accountId: accountId, req: req, requestOptions: .init())
    }
    public func updateUserRole(accountId: String, userId: String, req: UpdateUserRoleRequest) async throws {
        try await updateUserRole(accountId: accountId, userId: userId, req: req, requestOptions: .init())
    }
}

extension MiscellaneousServiceProtocol where Self: FizzyFake {
    public func createAccessToken(req: CreateAccessTokenRequest, requestOptions: RequestOptions) async throws -> AccessToken {
        throw NotFakedError(service: "MiscellaneousService", method: "createAccessToken", requirement: "createAccessToken(req:requestOptions:)")
    }
    public func createAccountExport(accountId: String, requestOptions: RequestOptions) async throws -> AccountExport {
        throw NotFakedError(service: "MiscellaneousService", method: "createAccountExport", requirement: "createAccountExport(accountId:requestOptions:)")
    }
    public func createPushSubscription(accountId: String, userId: String, req: CreatePushSubscriptionRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "createPushSubscription", requirement: "createPushSubscription(accountId:userId:req:requestOptions:)")
    }
    public func deleteAccessToken(accessTokenId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "deleteAccessToken", requirement: "deleteAccessToken(accessTokenId:requestOptions:)")
    }
    public func deletePushSubscription(accountId: String, userId: String, pushSubscriptionId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "deletePushSubscription", requirement: "deletePushSubscription(accountId:userId:pushSubscriptionId:requestOptions:)")
    }
    public func deleteUserAvatar(accountId: String, userId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "deleteUserAvatar", requirement: "deleteUserAvatar(accountId:userId:requestOptions:)")
    }
    public func accountExport(accountId: String, exportId: String, requestOptions: RequestOptions) async throws -> AccountExport {
        throw NotFakedError(service: "MiscellaneousService", method: "accountExport", requirement: "accountExport(accountId:exportId:requestOptions:)")
    }
    public func accountSettings(accountId: String, requestOptions: RequestOptions) async throws -> AccountSettings {
        throw NotFakedError(service: "MiscellaneousService", method: "accountSettings", requirement: "accountSettings(accountId:requestOptions:)")
    }
    public func joinCode(accountId: String, requestOptions: RequestOptions) async throws -> JoinCode {
        throw NotFakedError(service: "MiscellaneousService", method: "joinCode", requirement: "joinCode(accountId:requestOptions:)")
    }
    public func notificationSettings(accountId: String, requestOptions: RequestOptions) async throws -> NotificationSettings {
        throw NotFakedError(service: "MiscellaneousService", method: "notificationSettings", requirement: "notificationSettings(accountId:requestOptions:)")
    }
    public func listAccessTokens(requestOptions: RequestOptions) async throws -> [AccessToken] {
        throw NotFakedError(service: "MiscellaneousService", method: "listAccessTokens", requirement: "listAccessTokens(requestOptions:)")
    }
    public func markCardRead(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "markCardRead", requirement: "markCardRead(accountId:cardNumber:requestOptions:)")
    }
    public func markCardUnread(accountId: String, cardNumber: Int, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "markCardUnread", requirement: "markCardUnread(accountId:cardNumber:requestOptions:)")
    }
    public func moveColumnLeft(accountId: String, columnId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "moveColumnLeft", requirement: "moveColumnLeft(accountId:columnId:requestOptions:)")
    }
    public func moveColumnRight(accountId: String, columnId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "moveColumnRight", requirement: "moveColumnRight(accountId:columnId:requestOptions:)")
    }
    public func resetJoinCode(accountId: String, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "resetJoinCode", requirement: "resetJoinCode(accountId:requestOptions:)")
    }
    public func updateAccountEntropy(accountId: String, req: UpdateAccountEntropyRequest, requestOptions: RequestOptions) async throws -> AccountSettings {
        throw NotFakedError(service: "MiscellaneousService", method: "updateAccountEntropy", requirement: "updateAccountEntropy(accountId:req:requestOptions:)")
    }
    public func updateAccountSettings(accountId: String, req: UpdateAccountSettingsRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "updateAccountSettings", requirement: "updateAccountSettings(accountId:req:requestOptions:)")
    }
    public func updateBoardEntropy(accountId: String, boardId: String, req: UpdateBoardEntropyRequest, requestOptions: RequestOptions) async throws -> Board {
        throw NotFakedError(service: "MiscellaneousService", method: "updateBoardEntropy", requirement: "updateBoardEntropy(accountId:boardId:req:requestOptions:)")
    }
    public func updateBoardInvolvement(accountId: String, boardId: String, req: UpdateBoardInvolvementRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "updateBoardInvolvement", requirement: "updateBoardInvolvement(accountId:boardId:req:requestOptions:)")
    }
    public func updateJoinCode(accountId: String, req: UpdateJoinCodeRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "updateJoinCode", requirement: "updateJoinCode(accountId:req:requestOptions:)")
    }
    public func updateNotificationSettings(accountId: String, req: UpdateNotificationSettingsRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "updateNotificationSettings", requirement: "updateNotificationSettings(accountId:req:requestOptions:)")
    }
    public func updateUserRole(accountId: String, userId: String, req: UpdateUserRoleRequest, requestOptions: RequestOptions) async throws {
        throw NotFakedError(service: "MiscellaneousService", method: "updateUserRole", requirement: "updateUserRole(accountId:userId:req:requestOptions:)")
    }
}

public final class MiscellaneousService: BaseService, @unchecked Sendable {
    public func createAccessToken(req: CreateAccessTokenRequest, requestOptions: RequestOptions = .init()) async throws -> AccessToken {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "CreateAccessToken", resourceType: "access_token", isMutation: true),
            method: "POST",
            path: "/my/access_tokens.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreateAccessToken"),
            requestOptions: requestOptions
        )
    }

    public func createAccountExport(accountId: String, requestOptions: RequestOptions = .init()) async throws -> AccountExport {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "CreateAccountExport", resourceType: "account_export", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/account/exports.json",
            retryConfig: Metadata.retryConfig(for: "CreateAccountExport"),
            requestOptions: requestOptions
        )
    }

    public func createPushSubscription(accountId: String, userId: String, req: CreatePushSubscriptionRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "CreatePushSubscription", resourceType: "push_subscription", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/push_subscriptions.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "CreatePushSubscription"),
            requestOptions: requestOptions
        )
    }

    public func deleteAccessToken(accessTokenId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "DeleteAccessToken", resourceType: "access_token", isMutation: true),
            method: "DELETE",
            path: "/my/access_tokens/\(pathParam(accessTokenId))",
            retryConfig: Metadata.retryConfig(for: "DeleteAccessToken"),
            requestOptions: requestOptions
        )
    }

    public func deletePushSubscription(accountId: String, userId: String, pushSubscriptionId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "DeletePushSubscription", resourceType: "push_subscription", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/push_subscriptions/\(pathParam(pushSubscriptionId))",
            retryConfig: Metadata.retryConfig(for: "DeletePushSubscription"),
            requestOptions: requestOptions
        )
    }

    public func deleteUserAvatar(accountId: String, userId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "DeleteUserAvatar", resourceType: "user_avatar", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/avatar",
            retryConfig: Metadata.retryConfig(for: "DeleteUserAvatar"),
            requestOptions: requestOptions
        )
    }

    public func accountExport(accountId: String, exportId: String, requestOptions: RequestOptions = .init()) async throws -> AccountExport {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "GetAccountExport", resourceType: "account_export", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/account/exports/\(pathParam(exportId))",
            retryConfig: Metadata.retryConfig(for: "GetAccountExport"),
            requestOptions: requestOptions
        )
    }

    public func accountSettings(accountId: String, requestOptions: RequestOptions = .init()) async throws -> AccountSettings {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "GetAccountSettings", resourceType: "account_setting", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/account/settings.json",
            retryConfig: Metadata.retryConfig(for: "GetAccountSettings"),
            requestOptions: requestOptions
        )
    }

    public func joinCode(accountId: String, requestOptions: RequestOptions = .init()) async throws -> JoinCode {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "GetJoinCode", resourceType: "join_code", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/account/join_code.json",
            retryConfig: Metadata.retryConfig(for: "GetJoinCode"),
            requestOptions: requestOptions
        )
    }

    public func notificationSettings(accountId: String, requestOptions: RequestOptions = .init()) async throws -> NotificationSettings {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "GetNotificationSettings", resourceType: "notification_setting", isMutation: false),
            method: "GET",
            path: "/\(pathParam(accountId))/notifications/settings.json",
            retryConfig: Metadata.retryConfig(for: "GetNotificationSettings"),
            requestOptions: requestOptions
        )
    }

    public func listAccessTokens(requestOptions: RequestOptions = .init()) async throws -> [AccessToken] {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "ListAccessTokens", resourceType: "access_token", isMutation: false),
            method: "GET",
            path: "/my/access_tokens.json",
            retryConfig: Metadata.retryConfig(for: "ListAccessTokens"),
            requestOptions: requestOptions
        )
    }

    public func markCardRead(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "MarkCardRead", resourceType: "resource", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/reading.json",
            retryConfig: Metadata.retryConfig(for: "MarkCardRead"),
            requestOptions: requestOptions
        )
    }

    public func markCardUnread(accountId: String, cardNumber: Int, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "MarkCardUnread", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/cards/\(pathParam(cardNumber))/reading.json",
            retryConfig: Metadata.retryConfig(for: "MarkCardUnread"),
            requestOptions: requestOptions
        )
    }

    public func moveColumnLeft(accountId: String, columnId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "MoveColumnLeft", resourceType: "column_left", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/columns/\(pathParam(columnId))/left_position.json",
            retryConfig: Metadata.retryConfig(for: "MoveColumnLeft"),
            requestOptions: requestOptions
        )
    }

    public func moveColumnRight(accountId: String, columnId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "MoveColumnRight", resourceType: "column_right", isMutation: true),
            method: "POST",
            path: "/\(pathParam(accountId))/columns/\(pathParam(columnId))/right_position.json",
            retryConfig: Metadata.retryConfig(for: "MoveColumnRight"),
            requestOptions: requestOptions
        )
    }

    public func resetJoinCode(accountId: String, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "ResetJoinCode", resourceType: "resource", isMutation: true),
            method: "DELETE",
            path: "/\(pathParam(accountId))/account/join_code.json",
            retryConfig: Metadata.retryConfig(for: "ResetJoinCode"),
            requestOptions: requestOptions
        )
    }

    public func updateAccountEntropy(accountId: String, req: UpdateAccountEntropyRequest, requestOptions: RequestOptions = .init()) async throws -> AccountSettings {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "UpdateAccountEntropy", resourceType: "account_entropy", isMutation: true),
            method: "PUT",
            path: "/\(pathParam(accountId))/account/entropy.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateAccountEntropy"),
            requestOptions: requestOptions
        )
    }

    public func updateAccountSettings(accountId: String, req: UpdateAccountSettingsRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "UpdateAccountSettings", resourceType: "account_setting", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/account/settings.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateAccountSettings"),
            requestOptions: requestOptions
        )
    }

    public func updateBoardEntropy(accountId: String, boardId: String, req: UpdateBoardEntropyRequest, requestOptions: RequestOptions = .init()) async throws -> Board {
        return try await request(
            OperationInfo(service: "Miscellaneous", operation: "UpdateBoardEntropy", resourceType: "board_entropy", isMutation: true),
            method: "PUT",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/entropy.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateBoardEntropy"),
            requestOptions: requestOptions
        )
    }

    public func updateBoardInvolvement(accountId: String, boardId: String, req: UpdateBoardInvolvementRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "UpdateBoardInvolvement", resourceType: "board_involvement", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/boards/\(pathParam(boardId))/involvement.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateBoardInvolvement"),
            requestOptions: requestOptions
        )
    }

    public func updateJoinCode(accountId: String, req: UpdateJoinCodeRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "UpdateJoinCode", resourceType: "join_code", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/account/join_code.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateJoinCode"),
            requestOptions: requestOptions
        )
    }

    public func updateNotificationSettings(accountId: String, req: UpdateNotificationSettingsRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "UpdateNotificationSettings", resourceType: "notification_setting", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/notifications/settings.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateNotificationSettings"),
            requestOptions: requestOptions
        )
    }

    public func updateUserRole(accountId: String, userId: String, req: UpdateUserRoleRequest, requestOptions: RequestOptions = .init()) async throws {
        try await requestVoid(
            OperationInfo(service: "Miscellaneous", operation: "UpdateUserRole", resourceType: "user_role", isMutation: true),
            method: "PATCH",
            path: "/\(pathParam(accountId))/users/\(pathParam(userId))/role.json",
            body: req,
            retryConfig: Metadata.retryConfig(for: "UpdateUserRole"),
            requestOptions: requestOptions
        )
    }
}

extension MiscellaneousService: MiscellaneousServiceProtocol {}
