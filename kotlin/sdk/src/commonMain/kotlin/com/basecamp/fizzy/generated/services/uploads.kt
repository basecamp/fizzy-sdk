package com.basecamp.fizzy.generated.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.generated.models.*
import com.basecamp.fizzy.services.BaseService
import kotlinx.serialization.json.JsonElement

/**
 * The Uploads surface as an interface, for injecting a test double.
 *
 * Depend on [UploadsApi] where code should be testable without HTTP; the
 * service on [AccountClient] implements it. Every member throws
 * [NotImplementedError] until a fake overrides it, so a fake overrides only
 * what its test calls.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
interface UploadsApi {
    /**
     * createDirect operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    suspend fun createDirect(body: CreateDirectUploadBody, requestOptions: RequestOptions = RequestOptions.Default): DirectUpload =
        throw NotImplementedError("UploadsApi.createDirect is not faked: override it in your fake")
}

/**
 * Service for Uploads operations.
 *
 * @generated from OpenAPI spec -- do not edit directly
 */
class UploadsService(client: AccountClient) : BaseService(client), UploadsApi {

    /**
     * createDirect operation
     * @param body Request body
     * @param requestOptions Per-call options carried to the transport on every request this call makes
     */
    override suspend fun createDirect(body: CreateDirectUploadBody, requestOptions: RequestOptions): DirectUpload {
        val info = OperationInfo(
            service = "Uploads",
            operation = "CreateDirectUpload",
            resourceType = "direct_upload",
            isMutation = true,
            boardId = null,
            resourceId = null,
        )
        return request(info, requestOptions, {
            httpPost("/rails/active_storage/direct_uploads", json.encodeToString(kotlinx.serialization.json.buildJsonObject {
                put("blob", kotlinx.serialization.json.buildJsonObject {
                    put("filename", kotlinx.serialization.json.JsonPrimitive(body.blob.filename))
                    put("content_type", kotlinx.serialization.json.JsonPrimitive(body.blob.contentType))
                    put("byte_size", kotlinx.serialization.json.JsonPrimitive(body.blob.byteSize))
                    put("checksum", kotlinx.serialization.json.JsonPrimitive(body.blob.checksum))
                })
            }), operationName = info.operation)
        }) { body ->
            json.decodeFromString<DirectUpload>(body)
        }
    }
}
