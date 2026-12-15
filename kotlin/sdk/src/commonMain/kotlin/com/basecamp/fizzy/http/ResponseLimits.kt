package com.basecamp.fizzy.http

import com.basecamp.fizzy.FizzyException
import io.ktor.client.call.replaceResponse
import io.ktor.client.call.save
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.bodyAsChannel
import io.ktor.client.statement.request
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.contentLength
import io.ktor.http.Headers
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.cancel
import io.ktor.utils.io.readRemaining
import kotlinx.io.readByteArray

/**
 * The largest success body the SDK reads (Go's MaxResponseBodyBytes, 50 MB).
 * Past it the call fails rather than hold the body in memory.
 */
internal const val MAX_RESPONSE_BODY_BYTES: Long = 50L * 1024 * 1024

/**
 * How much of an error body the SDK reads (Go's MaxErrorBodyBytes, 1 MB):
 * plenty for any message the server sends. The rest is left unread.
 */
internal const val MAX_ERROR_BODY_BYTES: Long = 1L * 1024 * 1024

/**
 * Reads [response]'s body within the limits and returns a response carrying
 * those bytes, readable any number of times, on the same request. Called in a
 * streamed `execute { }`, before anything else has read the body, at every
 * place the SDK takes an answer off the network.
 *
 * A 2xx whose Content-Length is past [MAX_RESPONSE_BODY_BYTES] is refused
 * before any of it is read; otherwise the body is read until it ends or passes
 * the limit, and refused the moment it does, the rest never read. The refusal
 * is [FizzyException.Api], not retryable: the same request draws the same
 * body. Any other status keeps the first [MAX_ERROR_BODY_BYTES] of its body,
 * which its mapping reads as it reads a whole one, and its status maps as it
 * always does. A HEAD's Content-Length is not a body's, and is left as it
 * is.
 */
internal suspend fun boundedResponse(response: HttpResponse): HttpResponse {
    val success = response.status.value in 200..299
    val limit = if (success) MAX_RESPONSE_BODY_BYTES else MAX_ERROR_BODY_BYTES
    // A HEAD's Content-Length describes the GET's body: none is coming, so the
    // length is neither refused nor rewritten (Ktor's own length check passes
    // a HEAD over too). A 304's is dropped below like a cut error body's, since
    // Ktor would hold its empty body to it.
    val declared = if (response.request.method == HttpMethod.Head) null else response.contentLength()
    if (success && declared != null && declared > limit) throw responseTooLarge(response, limit)
    val channel = response.bodyAsChannel()
    // One byte past the limit is enough to know a success body is too large.
    val bytes = channel.readRemaining(if (success) limit + 1 else limit).readByteArray()
    if (!channel.isClosedForRead) channel.cancel()
    if (success && bytes.size > limit) throw responseTooLarge(response, limit)
    // A cut error body no longer matches the length its headers declared,
    // which Ktor checks when the body is read again.
    val headers = if (declared != null && declared != bytes.size.toLong()) {
        Headers.build {
            response.headers.forEach { name, values ->
                if (!name.equals(HttpHeaders.ContentLength, ignoreCase = true)) appendAll(name, values)
            }
        }
    } else {
        response.headers
    }
    return response.call.replaceResponse(headers) { ByteReadChannel(bytes) }.save().response
}

/** Names the method and path only, as Rust's `response_too_large` does: a query can carry a signature. */
private fun responseTooLarge(response: HttpResponse, limit: Long): FizzyException.Api = FizzyException.Api(
    message = "${response.request.method.value} ${response.request.url.encodedPath}: response body exceeds $limit bytes",
    httpStatus = response.status.value,
    retryable = false,
    requestId = response.headers["X-Request-Id"],
)
