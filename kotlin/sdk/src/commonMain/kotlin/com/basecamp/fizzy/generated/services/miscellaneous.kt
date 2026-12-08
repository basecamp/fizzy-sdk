package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Miscellaneous surface as an interface, for injecting a test double.
 *
 * Depend on [MiscellaneousApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface MiscellaneousApi {
    /**
     * listAccessTokens operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listAccessTokens(requestOptions: RequestOptions = RequestOptions.Default): List<AccessToken> =
        throw NotImplementedError("MiscellaneousApi.listAccessTokens is not faked: override it in your fake")

    /**
     * createAccessToken operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun createAccessToken(body: CreateAccessTokenBody, requestOptions: RequestOptions = RequestOptions.Default): AccessToken =
        throw NotImplementedError("MiscellaneousApi.createAccessToken is not faked: override it in your fake")

    /**
     * deleteAccessToken operation
     * @param accessTokenId The access token ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun deleteAccessToken(accessTokenId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.deleteAccessToken is not faked: override it in your fake")

    /**
     * updateAccountEntropy operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateAccountEntropy(body: UpdateAccountEntropyBody, requestOptions: RequestOptions = RequestOptions.Default): AccountSettings =
        throw NotImplementedError("MiscellaneousApi.updateAccountEntropy is not faked: override it in your fake")

    /**
     * createAccountExport operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun createAccountExport(requestOptions: RequestOptions = RequestOptions.Default): AccountExport =
        throw NotImplementedError("MiscellaneousApi.createAccountExport is not faked: override it in your fake")

    /**
     * accountExport operation
     * @param exportId The export ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun accountExport(exportId: String, requestOptions: RequestOptions = RequestOptions.Default): AccountExport =
        throw NotImplementedError("MiscellaneousApi.accountExport is not faked: override it in your fake")

    /**
     * joinCode operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun joinCode(requestOptions: RequestOptions = RequestOptions.Default): JoinCode =
        throw NotImplementedError("MiscellaneousApi.joinCode is not faked: override it in your fake")

    /**
     * updateJoinCode operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateJoinCode(body: UpdateJoinCodeBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.updateJoinCode is not faked: override it in your fake")

    /**
     * Replaces the join code with a newly generated one and resets its usage count. Each call mints a different code and invalidates the previous one, so a retry invalidates the code the first call issued: not idempotent.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun resetJoinCode(requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.resetJoinCode is not faked: override it in your fake")

    /**
     * accountSettings operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun accountSettings(requestOptions: RequestOptions = RequestOptions.Default): AccountSettings =
        throw NotImplementedError("MiscellaneousApi.accountSettings is not faked: override it in your fake")

    /**
     * updateAccountSettings operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateAccountSettings(body: UpdateAccountSettingsBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.updateAccountSettings is not faked: override it in your fake")

    /**
     * updateBoardEntropy operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateBoardEntropy(boardId: String, body: UpdateBoardEntropyBody, requestOptions: RequestOptions = RequestOptions.Default): Board =
        throw NotImplementedError("MiscellaneousApi.updateBoardEntropy is not faked: override it in your fake")

    /**
     * updateBoardInvolvement operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateBoardInvolvement(boardId: String, body: UpdateBoardInvolvementBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.updateBoardInvolvement is not faked: override it in your fake")

    /**
     * Marks the caller's notification for the card read. When the caller has no notification for the card, the call succeeds without changing anything.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun markCardRead(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.markCardRead is not faked: override it in your fake")

    /**
     * Marks the caller's notification for the card unread. When the caller has no notification for the card, the call succeeds without changing anything.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun markCardUnread(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.markCardUnread is not faked: override it in your fake")

    /**
     * Swaps the column with its left neighbor. Each call moves it again, so it is not idempotent; at the leftmost edge there is no neighbor and the call succeeds without changing anything.
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun moveColumnLeft(columnId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.moveColumnLeft is not faked: override it in your fake")

    /**
     * Swaps the column with its right neighbor. Each call moves it again, so it is not idempotent; at the rightmost edge there is no neighbor and the call succeeds without changing anything.
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun moveColumnRight(columnId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.moveColumnRight is not faked: override it in your fake")

    /**
     * notificationSettings operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun notificationSettings(requestOptions: RequestOptions = RequestOptions.Default): NotificationSettings =
        throw NotImplementedError("MiscellaneousApi.notificationSettings is not faked: override it in your fake")

    /**
     * updateNotificationSettings operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateNotificationSettings(body: UpdateNotificationSettingsBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.updateNotificationSettings is not faked: override it in your fake")

    /**
     * deleteUserAvatar operation
     * @param userId The user ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun deleteUserAvatar(userId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.deleteUserAvatar is not faked: override it in your fake")

    /**
     * createPushSubscription operation
     * @param userId The user ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun createPushSubscription(userId: String, body: CreatePushSubscriptionBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.createPushSubscription is not faked: override it in your fake")

    /**
     * deletePushSubscription operation
     * @param userId The user ID
     * @param pushSubscriptionId The push subscription ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun deletePushSubscription(userId: String, pushSubscriptionId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.deletePushSubscription is not faked: override it in your fake")

    /**
     * updateUserRole operation
     * @param userId The user ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun updateUserRole(userId: String, body: UpdateUserRoleBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("MiscellaneousApi.updateUserRole is not faked: override it in your fake")
}

/**
 * Service for Miscellaneous operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class MiscellaneousService(client: AccountClient) : BaseService(client), MiscellaneousApi {

    /**
     * listAccessTokens operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listAccessTokens(requestOptions: RequestOptions): List<AccessToken> {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "ListAccessTokens",
            resourceType = "access_token",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGetRoot("/my/access_tokens.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<AccessToken>>(body)
        }
    }

    /**
     * createAccessToken operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun createAccessToken(body: CreateAccessTokenBody, requestOptions: RequestOptions): AccessToken {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "CreateAccessToken",
            resourceType = "access_token",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPostRoot("/my/access_tokens.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("description", kotlinx.serialization.json.JsonPrimitive(body.description))
                put("permission", kotlinx.serialization.json.JsonPrimitive(body.permission))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<AccessToken>(body)
        }
    }

    /**
     * deleteAccessToken operation
     * @param accessTokenId The access token ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun deleteAccessToken(accessTokenId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "DeleteAccessToken",
            resourceType = "access_token",
            isMutation = true,
            boardId = null,
            resourceId = accessTokenId,
        )
        request(info, requestOptions, {
            httpDeleteRoot("/my/access_tokens/${pathParam(accessTokenId)}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * updateAccountEntropy operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun updateAccountEntropy(body: UpdateAccountEntropyBody, requestOptions: RequestOptions): AccountSettings {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "UpdateAccountEntropy",
            resourceType = "account_entropy",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPut("/account/entropy.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("auto_postpone_period_in_days", kotlinx.serialization.json.JsonPrimitive(body.autoPostponePeriodInDays))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<AccountSettings>(body)
        }
    }

    /**
     * createAccountExport operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun createAccountExport(requestOptions: RequestOptions): AccountExport {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "CreateAccountExport",
            resourceType = "account_export",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPost("/account/exports.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<AccountExport>(body)
        }
    }

    /**
     * accountExport operation
     * @param exportId The export ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun accountExport(exportId: String, requestOptions: RequestOptions): AccountExport {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "GetAccountExport",
            resourceType = "account_export",
            isMutation = false,
            boardId = null,
            resourceId = exportId,
        )
        return request(info, requestOptions, {
            httpGet("/account/exports/${pathParam(exportId)}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<AccountExport>(body)
        }
    }

    /**
     * joinCode operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun joinCode(requestOptions: RequestOptions): JoinCode {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "GetJoinCode",
            resourceType = "join_code",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGet("/account/join_code.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<JoinCode>(body)
        }
    }

    /**
     * updateJoinCode operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun updateJoinCode(body: UpdateJoinCodeBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "UpdateJoinCode",
            resourceType = "join_code",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPatch("/account/join_code.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("usage_limit", kotlinx.serialization.json.JsonPrimitive(body.usageLimit))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * Replaces the join code with a newly generated one and resets its usage count. Each call mints a different code and invalidates the previous one, so a retry invalidates the code the first call issued: not idempotent.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun resetJoinCode(requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "ResetJoinCode",
            resourceType = "resource",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpDelete("/account/join_code.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * accountSettings operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun accountSettings(requestOptions: RequestOptions): AccountSettings {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "GetAccountSettings",
            resourceType = "account_setting",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGet("/account/settings.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<AccountSettings>(body)
        }
    }

    /**
     * updateAccountSettings operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun updateAccountSettings(body: UpdateAccountSettingsBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "UpdateAccountSettings",
            resourceType = "account_setting",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPatch("/account/settings.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("name", kotlinx.serialization.json.JsonPrimitive(body.name))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * updateBoardEntropy operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun updateBoardEntropy(boardId: String, body: UpdateBoardEntropyBody, requestOptions: RequestOptions): Board {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "UpdateBoardEntropy",
            resourceType = "board_entropy",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPut("/boards/${pathParam(boardId)}/entropy.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("auto_postpone_period_in_days", kotlinx.serialization.json.JsonPrimitive(body.autoPostponePeriodInDays))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Board>(body)
        }
    }

    /**
     * updateBoardInvolvement operation
     * @param boardId The board ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun updateBoardInvolvement(boardId: String, body: UpdateBoardInvolvementBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "UpdateBoardInvolvement",
            resourceType = "board_involvement",
            isMutation = true,
            boardId = boardId,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPatch("/boards/${pathParam(boardId)}/involvement.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("involvement", kotlinx.serialization.json.JsonPrimitive(body.involvement))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * Marks the caller's notification for the card read. When the caller has no notification for the card, the call succeeds without changing anything.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun markCardRead(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "MarkCardRead",
            resourceType = "resource",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/reading.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Marks the caller's notification for the card unread. When the caller has no notification for the card, the call succeeds without changing anything.
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun markCardUnread(cardNumber: Long, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "MarkCardUnread",
            resourceType = "resource",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/reading.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Swaps the column with its left neighbor. Each call moves it again, so it is not idempotent; at the leftmost edge there is no neighbor and the call succeeds without changing anything.
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun moveColumnLeft(columnId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "MoveColumnLeft",
            resourceType = "column_left",
            isMutation = true,
            boardId = null,
            resourceId = columnId,
        )
        request(info, requestOptions, {
            httpPost("/columns/${pathParam(columnId)}/left_position.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Swaps the column with its right neighbor. Each call moves it again, so it is not idempotent; at the rightmost edge there is no neighbor and the call succeeds without changing anything.
     * @param columnId The column ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun moveColumnRight(columnId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "MoveColumnRight",
            resourceType = "column_right",
            isMutation = true,
            boardId = null,
            resourceId = columnId,
        )
        request(info, requestOptions, {
            httpPost("/columns/${pathParam(columnId)}/right_position.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * notificationSettings operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun notificationSettings(requestOptions: RequestOptions): NotificationSettings {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "GetNotificationSettings",
            resourceType = "notification_setting",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpGet("/notifications/settings.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<NotificationSettings>(body)
        }
    }

    /**
     * updateNotificationSettings operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun updateNotificationSettings(body: UpdateNotificationSettingsBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "UpdateNotificationSettings",
            resourceType = "notification_setting",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPatch("/notifications/settings.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("bundle_email_frequency", kotlinx.serialization.json.JsonPrimitive(body.bundleEmailFrequency))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * deleteUserAvatar operation
     * @param userId The user ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun deleteUserAvatar(userId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "DeleteUserAvatar",
            resourceType = "user_avatar",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        request(info, requestOptions, {
            httpDelete("/users/${pathParam(userId)}/avatar", operationName = info.operation)
        }) { Unit }
    }

    /**
     * createPushSubscription operation
     * @param userId The user ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun createPushSubscription(userId: String, body: CreatePushSubscriptionBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "CreatePushSubscription",
            resourceType = "push_subscription",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        request(info, requestOptions, {
            httpPost("/users/${pathParam(userId)}/push_subscriptions.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("endpoint", kotlinx.serialization.json.JsonPrimitive(body.endpoint))
                put("p256dh_key", kotlinx.serialization.json.JsonPrimitive(body.p256dhKey))
                put("auth_key", kotlinx.serialization.json.JsonPrimitive(body.authKey))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * deletePushSubscription operation
     * @param userId The user ID
     * @param pushSubscriptionId The push subscription ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun deletePushSubscription(userId: String, pushSubscriptionId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "DeletePushSubscription",
            resourceType = "push_subscription",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        request(info, requestOptions, {
            httpDelete("/users/${pathParam(userId)}/push_subscriptions/${pathParam(pushSubscriptionId)}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * updateUserRole operation
     * @param userId The user ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun updateUserRole(userId: String, body: UpdateUserRoleBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Miscellaneous",
            operation = "UpdateUserRole",
            resourceType = "user_role",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        request(info, requestOptions, {
            httpPatch("/users/${pathParam(userId)}/role.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("role", kotlinx.serialization.json.JsonPrimitive(body.role))
            }), operationName = info.operation)
        }) { Unit }
    }
}
