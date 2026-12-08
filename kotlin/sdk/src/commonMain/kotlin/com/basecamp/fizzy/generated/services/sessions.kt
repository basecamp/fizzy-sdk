package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Sessions surface as an interface, for injecting a test double.
 *
 * Depend on [SessionsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface SessionsApi {
    /**
     * Starts a magic-link sign-in and answers the pending authentication token.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun create(body: CreateSessionBody, requestOptions: RequestOptions = RequestOptions.Default): PendingAuthentication =
        throw NotImplementedError("SessionsApi.create is not faked: override it in your fake")

    /**
     * destroy operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun destroy(requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("SessionsApi.destroy is not faked: override it in your fake")

    /**
     * Redeems the code from a magic-link email for a session token.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun redeemMagicLink(body: RedeemMagicLinkBody, requestOptions: RequestOptions = RequestOptions.Default): SessionAuthorization =
        throw NotImplementedError("SessionsApi.redeemMagicLink is not faked: override it in your fake")

    /**
     * completeSignup operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun completeSignup(body: CompleteSignupBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("SessionsApi.completeSignup is not faked: override it in your fake")

    /**
     * completeJoin operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun completeJoin(body: CompleteJoinBody, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("SessionsApi.completeJoin is not faked: override it in your fake")
}

/**
 * Service for Sessions operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class SessionsService(client: AccountClient) : BaseService(client), SessionsApi {

    /**
     * Starts a magic-link sign-in and answers the pending authentication token.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun create(body: CreateSessionBody, requestOptions: RequestOptions): PendingAuthentication {
        val info = OperationInfo(
            service = "Sessions",
            operation = "CreateSession",
            resourceType = "session",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPostRoot("/session.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("email_address", kotlinx.serialization.json.JsonPrimitive(body.emailAddress))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<PendingAuthentication>(body)
        }
    }

    /**
     * destroy operation
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun destroy(requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Sessions",
            operation = "DestroySession",
            resourceType = "session",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpDeleteRoot("/session.json", operationName = info.operation)
        }) { Unit }
    }

    /**
     * Redeems the code from a magic-link email for a session token.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun redeemMagicLink(body: RedeemMagicLinkBody, requestOptions: RequestOptions): SessionAuthorization {
        val info = OperationInfo(
            service = "Sessions",
            operation = "RedeemMagicLink",
            resourceType = "magic_link",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPostRoot("/session/magic_link.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("code", kotlinx.serialization.json.JsonPrimitive(body.code))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<SessionAuthorization>(body)
        }
    }

    /**
     * completeSignup operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun completeSignup(body: CompleteSignupBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Sessions",
            operation = "CompleteSignup",
            resourceType = "signup",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPostRoot("/signup/completion.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("full_name", kotlinx.serialization.json.JsonPrimitive(body.fullName))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * completeJoin operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun completeJoin(body: CompleteJoinBody, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Sessions",
            operation = "CompleteJoin",
            resourceType = "join",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        request(info, requestOptions, {
            httpPostRoot("/users/joins.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("name", kotlinx.serialization.json.JsonPrimitive(body.name))
            }), operationName = info.operation)
        }) { Unit }
    }
}
