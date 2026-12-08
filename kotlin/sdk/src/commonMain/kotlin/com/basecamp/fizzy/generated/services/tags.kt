package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Tags surface as an interface, for injecting a test double.
 *
 * Depend on [TagsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface TagsApi {
    /**
     * list operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun list(options: PaginationOptions? = null, requestOptions: RequestOptions = RequestOptions.Default): ListResult<Tag> =
        throw NotImplementedError("TagsApi.list is not faked: override it in your fake")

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
    suspend fun listPage(continuation: String? = null, requestOptions: RequestOptions = RequestOptions.Default): Page<Tag> =
        throw NotImplementedError("TagsApi.listPage is not faked: override it in your fake")
}

/**
 * Service for Tags operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class TagsService(client: AccountClient) : BaseService(client), TagsApi {

    /**
     * list operation
     * @param options Optional query parameters and pagination control
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun list(options: PaginationOptions?, requestOptions: RequestOptions): ListResult<Tag> {
        val info = OperationInfo(
            service = "Tags",
            operation = "ListTags",
            resourceType = "tag",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPaginated(info, options, requestOptions, {
            httpGet("/tags.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Tag>>(body)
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
    override suspend fun listPage(continuation: String?, requestOptions: RequestOptions): Page<Tag> {
        val info = OperationInfo(
            service = "Tags",
            operation = "ListTags",
            resourceType = "tag",
            isMutation = false,
            boardId = null,
            resourceId = null,
        )
        return requestPage(info, continuation, accountUrl("/tags.json"), requestOptions, {
            httpGet("/tags.json", operationName = info.operation)
        }) { body ->
            json.decodeFromString<List<Tag>>(body)
        }
    }
}
