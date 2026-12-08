package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * Service for Users operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class UsersService(client: AccountClient) : BaseService(client) {

    /**
     * list operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<User> {
        val info = OperationInfo(
            service = "Users",
            operation = "ListUsers",
            resourceType = "user",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/users.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<User>>(body)
        }
    }

    /**
     * list operation -- one page.
     *
     * Sends exactly one request and returns that page's items with the
     * continuation for the next page; [list] walks every page instead.
     * @param continuation The [Page.next] of a previous page of this operation, or null or
     *   empty for the first page. When given, it is fetched verbatim. Refused with
     *   [FizzyException.Usage] before any request unless it is
     *   an absolute URL on the configured base URL's origin whose path is the one
     *   this call's path parameters build: a continuation saved from another list,
     *   operation or account is refused, not read as this one.
     * @param requestOptions Per-call options carried to the transport on the request this call makes
     */
    suspend fun listPage(continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<User> {
        val info = OperationInfo(
            service = "Users",
            operation = "ListUsers",
            resourceType = "user",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/users.json"), requestOptions, {
            httpGet("/users.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<User>>(body)
        }
    }

    /**
     * get operation
     * @param userId The user ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun get(userId: String, requestOptions: RequestOptions = RequestOptions.Default): User {
        val info = OperationInfo(
            service = "Users",
            operation = "GetUser",
            resourceType = "user",
            isMutation = false,
            boardId = null,
            resourceId = userId,
        )
        return request(info, requestOptions, {
            httpGet("/users/${userId}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<User>(body)
        }
    }

    /**
     * update operation
     * @param userId The user ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun update(userId: String, body: UpdateUserBody, requestOptions: RequestOptions = RequestOptions.Default): User {
        val info = OperationInfo(
            service = "Users",
            operation = "UpdateUser",
            resourceType = "user",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        return request(info, requestOptions, {
            httpPatch("/users/${userId}", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("name", kotlinx.serialization.json.JsonPrimitive(body.name))
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<User>(body)
        }
    }

    /**
     * deactivate operation
     * @param userId The user ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun deactivate(userId: String, requestOptions: RequestOptions = RequestOptions.Default): Unit {
        val info = OperationInfo(
            service = "Users",
            operation = "DeactivateUser",
            resourceType = "user",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        request(info, requestOptions, {
            httpDelete("/users/${userId}", operationName = info.operation)
        }) { Unit }
    }

    /**
     * createUserDataExport operation
     * @param userId The user ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun createUserDataExport(userId: String, requestOptions: RequestOptions = RequestOptions.Default): DataExport {
        val info = OperationInfo(
            service = "Users",
            operation = "CreateUserDataExport",
            resourceType = "user_data_export",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        return request(info, requestOptions, {
            httpPost("/users/${userId}/data_exports.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<DataExport>(body)
        }
    }

    /**
     * userDataExport operation
     * @param userId The user ID
     * @param exportId The export ID
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun userDataExport(userId: String, exportId: String, requestOptions: RequestOptions = RequestOptions.Default): DataExport {
        val info = OperationInfo(
            service = "Users",
            operation = "GetUserDataExport",
            resourceType = "user_data_export",
            isMutation = false,
            boardId = null,
            resourceId = userId,
        )
        return request(info, requestOptions, {
            httpGet("/users/${userId}/data_exports/${exportId}", operationName = info.operation)
        }) { body ->
            json.decodeFromString<DataExport>(body)
        }
    }

    /**
     * requestEmailAddressChange operation
     * @param userId The user ID
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun requestEmailAddressChange(userId: String, body: RequestEmailAddressChangeBody, requestOptions: RequestOptions = RequestOptions.Default): Unit {
        val info = OperationInfo(
            service = "Users",
            operation = "RequestEmailAddressChange",
            resourceType = "resource",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        request(info, requestOptions, {
            httpPost("/users/${userId}/email_addresses.json", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("email_address", kotlinx.serialization.json.JsonPrimitive(body.emailAddress))
            }), operationName = info.operation)
        }) { Unit }
    }

    /**
     * confirmEmailAddressChange operation
     * @param userId The user ID
     * @param emailAddressToken The email address token
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun confirmEmailAddressChange(userId: String, emailAddressToken: String, requestOptions: RequestOptions = RequestOptions.Default): Unit {
        val info = OperationInfo(
            service = "Users",
            operation = "ConfirmEmailAddressChange",
            resourceType = "resource",
            isMutation = true,
            boardId = null,
            resourceId = userId,
        )
        request(info, requestOptions, {
            httpPost("/users/${userId}/email_addresses/${emailAddressToken}/confirmation.json", operationName = info.operation)
        }) { Unit }
    }
}
