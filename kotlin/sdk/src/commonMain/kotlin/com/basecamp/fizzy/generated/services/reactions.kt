package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Reactions surface as an interface, for injecting a test double.
 *
 * Depend on [ReactionsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface ReactionsApi {
    /**
     * listForComment operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listForComment(cardNumber: Long, commentId: String, requestOptions: RequestOptions = RequestOptions.Default): List<Reaction> =
        throw NotImplementedError("ReactionsApi.listForComment is not faked: override it in your fake")

    /**
     * createForComment operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun createForComment(cardNumber: Long, commentId: String, body: CreateCommentReactionBody, requestOptions: RequestOptions = RequestOptions.Default): Reaction =
        throw NotImplementedError("ReactionsApi.createForComment is not faked: override it in your fake")

    /**
     * deleteForComment operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param reactionId The reaction ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun deleteForComment(cardNumber: Long, commentId: String, reactionId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("ReactionsApi.deleteForComment is not faked: override it in your fake")

    /**
     * listForCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun listForCard(cardNumber: Long, requestOptions: RequestOptions = RequestOptions.Default): List<Reaction> =
        throw NotImplementedError("ReactionsApi.listForCard is not faked: override it in your fake")

    /**
     * createForCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun createForCard(cardNumber: Long, body: CreateCardReactionBody, requestOptions: RequestOptions = RequestOptions.Default): Reaction =
        throw NotImplementedError("ReactionsApi.createForCard is not faked: override it in your fake")

    /**
     * deleteForCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param reactionId The reaction ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun deleteForCard(cardNumber: Long, reactionId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit =
        throw NotImplementedError("ReactionsApi.deleteForCard is not faked: override it in your fake")
}

/**
 * Service for Reactions operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class ReactionsService(client: AccountClient) : BaseService(client), ReactionsApi {

    /**
     * listForComment operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listForComment(cardNumber: Long, commentId: String, requestOptions: RequestOptions): List<Reaction> {
        val info = OperationInfo(
            service = "Reactions",
            operation = "ListCommentReactions",
            resourceType = "comment_reaction",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}/comments/${pathParam(commentId)}/reactions.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Reaction>>(body)
        }
    }

    /**
     * createForComment operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun createForComment(cardNumber: Long, commentId: String, body: CreateCommentReactionBody, requestOptions: RequestOptions): Reaction {
        val info = OperationInfo(
            service = "Reactions",
            operation = "CreateCommentReaction",
            resourceType = "comment_reaction",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/comments/${pathParam(commentId)}/reactions.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("content", kotlinx.serialization.json.JsonPrimitive(body.content))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Reaction>(body)
        }
    }

    /**
     * deleteForComment operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param commentId The comment ID
     * @param reactionId The reaction ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun deleteForComment(cardNumber: Long, commentId: String, reactionId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Reactions",
            operation = "DeleteCommentReaction",
            resourceType = "comment_reaction",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/comments/${pathParam(commentId)}/reactions/${pathParam(reactionId)}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * listForCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun listForCard(cardNumber: Long, requestOptions: RequestOptions): List<Reaction> {
        val info = OperationInfo(
            service = "Reactions",
            operation = "ListCardReactions",
            resourceType = "card_reaction",
            isMutation = false,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpGet("/cards/${pathParam(cardNumber)}/reactions.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Reaction>>(body)
        }
    }

    /**
     * createForCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun createForCard(cardNumber: Long, body: CreateCardReactionBody, requestOptions: RequestOptions): Reaction {
        val info = OperationInfo(
            service = "Reactions",
            operation = "CreateCardReaction",
            resourceType = "card_reaction",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        return request(info, requestOptions, {
            httpPost("/cards/${pathParam(cardNumber)}/reactions.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("content", kotlinx.serialization.json.JsonPrimitive(body.content))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<Reaction>(body)
        }
    }

    /**
     * deleteForCard operation
     * @param cardNumber A card's number: the one shown on it, sequential within the account. Fizzy
stores it as a 64-bit integer.
     * @param reactionId The reaction ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun deleteForCard(cardNumber: Long, reactionId: String, requestOptions: RequestOptions): Unit {
        val info = OperationInfo(
            service = "Reactions",
            operation = "DeleteCardReaction",
            resourceType = "card_reaction",
            isMutation = true,
            boardId = null,
            resourceId = cardNumber,
        )
        request(info, requestOptions, {
            httpDelete("/cards/${pathParam(cardNumber)}/reactions/${pathParam(reactionId)}", operationName = info.operation)
        }) { Unit }
    }
}
