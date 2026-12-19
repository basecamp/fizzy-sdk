package com.basecamp.fizzy

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlin.jvm.JvmOverloads

/**
 * Sealed class hierarchy for Fizzy API errors.
 *
 * Enables exhaustive `when` matching for error handling:
 * ```kotlin
 * try {
 *     account.cards.get(cardNumber)
 * } catch (e: FizzyException) {
 *     when (e) {
 *         is FizzyException.Auth -> println("Token expired")
 *         is FizzyException.NotFound -> println("Not found")
 *         is FizzyException.RateLimit -> println("Retry in ${e.retryAfterSeconds}s")
 *         is FizzyException.Forbidden -> println("Access denied")
 *         is FizzyException.Validation -> println("Invalid input: ${e.message}")
 *         is FizzyException.Network -> println("Network error")
 *         is FizzyException.Api -> println("Server error: ${e.httpStatus}")
 *         is FizzyException.Ambiguous -> println("Ambiguous match")
 *         is FizzyException.Usage -> println("Bad arguments: ${e.message}")
 *         is FizzyException.CacheMiss -> println("Nothing cached")
 *     }
 * }
 * ```
 */
sealed class FizzyException(
    message: String,
    /** Error category code matching the Go/TS/Ruby SDKs. */
    val code: String,
    /** User-friendly hint for resolving the error. */
    val hint: String? = null,
    /** HTTP status code that caused the error, if applicable. */
    val httpStatus: Int? = null,
    /** Whether the operation can be retried. */
    val retryable: Boolean = false,
    /** Request ID from the server for debugging. */
    val requestId: String? = null,
    cause: Throwable? = null,
) : Exception(message, cause) {

    /** Exit code for CLI applications (matches Go/TS/Ruby SDKs). */
    val exitCode: Int get() = exitCodeFor(code)

    /**
     * The `Idempotency-Key` the failed request sent, when it was a POST of a
     * create that carries one (README, "Idempotency keys", "The key on other
     * errors"); null on every other request. Within the server's window,
     * resending the create with this value as its `Idempotency-Key` header
     * cannot create it twice on a server that honours keys.
     */
    var idempotencyKey: String? = null
        internal set

    /** Authentication error (401), or a credential refused before it was sent (no status). */
    class Auth : FizzyException {
        /**
         * Kept explicit: the primary constructor this class had, all of whose parameters
         * had defaults, gave JVM callers a no-argument constructor, and a secondary
         * constructor does not.
         */
        constructor() : this("Authentication required")

        constructor(
            message: String = "Authentication required",
            hint: String? = "Check your access token or session cookie",
            requestId: String? = null,
            cause: Throwable? = null,
        ) : super(message, CODE_AUTH, hint, 401, false, requestId, cause)

        /** A credential refused before it was sent, which has no status (null). */
        internal constructor(message: String, hint: String?, httpStatus: Int?) :
            super(message, CODE_AUTH, hint, httpStatus, false, null, null)
    }

    /** Forbidden error (403). */
    class Forbidden(
        message: String = "Access denied",
        hint: String? = "You do not have permission to access this resource",
        requestId: String? = null,
        cause: Throwable? = null,
    ) : FizzyException(message, CODE_FORBIDDEN, hint, 403, false, requestId, cause)

    /** Not found error (404). */
    class NotFound(
        message: String = "Resource not found",
        hint: String? = null,
        requestId: String? = null,
        cause: Throwable? = null,
    ) : FizzyException(message, CODE_NOT_FOUND, hint, 404, false, requestId, cause)

    /** Rate limit error (429). Retryable with optional Retry-After. */
    class RateLimit(
        /** Number of seconds to wait before retrying, from the Retry-After header. */
        val retryAfterSeconds: Int? = null,
        message: String = "Rate limit exceeded",
        hint: String? = retryAfterSeconds?.let { "Retry after $it seconds" } ?: "Please slow down requests",
        requestId: String? = null,
        cause: Throwable? = null,
    ) : FizzyException(message, CODE_RATE_LIMIT, hint, 429, true, requestId, cause)

    /**
     * Network error (connection failures, DNS, timeout). Retryable, except a
     * create's lost answer (README, "Idempotency keys"): resent blind, it can
     * create twice, so it is resent only under its [idempotencyKey].
     */
    class Network internal constructor(
        message: String,
        hint: String?,
        cause: Throwable?,
        retryable: Boolean,
    ) : FizzyException(message, CODE_NETWORK, hint, null, retryable, null, cause) {
        // @JvmOverloads keeps the no-argument constructor Java callers had
        // when this was the primary constructor, every parameter defaulted.
        @JvmOverloads
        constructor(
            message: String = "Network error",
            hint: String? = "Check your network connection",
            cause: Throwable? = null,
        ) : this(message, hint, cause, true)
    }

    /** Generic API error (5xx or unexpected status codes). */
    class Api(
        message: String,
        httpStatus: Int,
        hint: String? = null,
        retryable: Boolean = httpStatus in 500..599,
        requestId: String? = null,
        cause: Throwable? = null,
    ) : FizzyException(message, CODE_API, hint, httpStatus, retryable, requestId, cause)

    /** Validation error (400, 422). */
    class Validation @JvmOverloads constructor(
        message: String,
        hint: String? = null,
        httpStatus: Int = 422,
        requestId: String? = null,
        /**
         * The response body of a 422: Fizzy describes the fields it objected to
         * there, as Rails' `{"field": ["message", ...]}`. Null for a 400 and for a
         * 422 with an empty body.
         */
        val body: String? = null,
    ) : FizzyException(message, CODE_VALIDATION, hint, httpStatus, false, requestId)

    /** Ambiguous match error (multiple resources match a name/identifier). */
    class Ambiguous(
        /** The type of resource that was ambiguous. */
        val resource: String,
        /** The matching resources. */
        val matches: List<String> = emptyList(),
        hint: String? = if (matches.isNotEmpty() && matches.size <= 5)
            "Did you mean: ${matches.joinToString(", ")}" else "Be more specific",
    ) : FizzyException("Ambiguous $resource", CODE_AMBIGUOUS, hint)

    /**
     * A cache-only read nothing answered: an app executor's
     * [ExecutorException.CacheMiss] (no status), or a 504 answering a request
     * that carried `Cache-Control: only-if-cached` (RFC 9111's "nothing
     * stored"; [httpStatus] 504). Never retryable: retrying a cache-only read
     * reads the same store.
     */
    class CacheMiss(
        message: String = "Nothing is cached for this request",
        hint: String? = "Read it without only-if-cached to fetch it",
        httpStatus: Int? = null,
        requestId: String? = null,
        cause: Throwable? = null,
    ) : FizzyException(message, CODE_CACHE_MISS, hint, httpStatus, false, requestId, cause)

    /** Usage error (bad arguments, configuration errors). */
    class Usage(
        message: String,
        hint: String? = null,
    ) : FizzyException(message, CODE_USAGE, hint)

    companion object {
        const val CODE_AUTH = "auth_required"
        const val CODE_FORBIDDEN = "forbidden"
        const val CODE_NOT_FOUND = "not_found"
        const val CODE_RATE_LIMIT = "rate_limit"
        const val CODE_NETWORK = "network"
        const val CODE_API = "api_error"
        const val CODE_VALIDATION = "validation"
        const val CODE_AMBIGUOUS = "ambiguous"
        const val CODE_USAGE = "usage"
        const val CODE_CACHE_MISS = "cache_miss"

        private const val EXIT_OK = 0
        private const val EXIT_USAGE = 1
        private const val EXIT_NOT_FOUND = 2
        private const val EXIT_AUTH = 3
        private const val EXIT_FORBIDDEN = 4
        private const val EXIT_RATE_LIMIT = 5
        private const val EXIT_NETWORK = 6
        private const val EXIT_API = 7
        private const val EXIT_AMBIGUOUS = 8
        private const val EXIT_VALIDATION = 9
        /** basecamp-sdk's exit code for cache_miss, kept the same here. */
        private const val EXIT_CACHE_MISS = 11

        /** Maps an error code to a CLI exit code. */
        fun exitCodeFor(code: String): Int = when (code) {
            CODE_USAGE -> EXIT_USAGE
            CODE_NOT_FOUND -> EXIT_NOT_FOUND
            CODE_AUTH -> EXIT_AUTH
            CODE_FORBIDDEN -> EXIT_FORBIDDEN
            CODE_RATE_LIMIT -> EXIT_RATE_LIMIT
            CODE_NETWORK -> EXIT_NETWORK
            CODE_API -> EXIT_API
            CODE_AMBIGUOUS -> EXIT_AMBIGUOUS
            CODE_VALIDATION -> EXIT_VALIDATION
            CODE_CACHE_MISS -> EXIT_CACHE_MISS
            else -> EXIT_API
        }

        /** Maximum length for error messages to prevent unbounded memory growth. */
        private const val MAX_ERROR_MESSAGE_LENGTH = 500

        /** Truncates error messages to a safe length. */
        internal fun truncateMessage(s: String): String =
            if (s.length <= MAX_ERROR_MESSAGE_LENGTH) s
            else s.take(MAX_ERROR_MESSAGE_LENGTH - 3) + "..."

        /**
         * The message for a 422. Fizzy answers one with `{"error": "..."}`, or with
         * Rails' per-field errors, `{"avatar": ["must be a JPEG, PNG, GIF, or WebP
         * image"]}` (Fizzy's docs/api/README.md, "Error Responses"). The message is
         * the server's own non-empty `error` string, then its `message` string;
         * failing those, the field errors, each `field: message, message`, joined
         * with `; ` in sorted key order (code point order, as every SDK sorts);
         * failing that, "Validation failed". A field's value counts when it is a
         * non-empty string or a list of strings (empty strings and nulls dropped);
         * any other value is skipped. A list-valued `message` or `error` is a
         * field like any other.
         */
        internal fun validationMessage(body: String): String {
            val parsed = try {
                Json.parseToJsonElement(body)
            } catch (_: Exception) {
                null
            }
            if (parsed !is JsonObject) return VALIDATION_FAILED
            serverString(parsed["error"])?.let { return it }
            serverString(parsed["message"])?.let { return it }
            val parts = parsed.keys.sortedWith(CODE_POINT_ORDER).mapNotNull { field ->
                val messages = fieldMessages(parsed.getValue(field))
                if (messages.isEmpty()) null else "$field: ${messages.joinToString(", ")}"
            }
            return if (parts.isEmpty()) VALIDATION_FAILED else parts.joinToString("; ")
        }

        private const val VALIDATION_FAILED = "Validation failed"

        /** A non-empty JSON string's value, or null for anything else. */
        private fun serverString(value: JsonElement?): String? =
            (value as? JsonPrimitive)?.takeIf { it.isString }?.content?.ifEmpty { null }

        /** A field's messages: one non-empty string, or a list of strings and nulls. */
        private fun fieldMessages(value: JsonElement): List<String> = when (value) {
            is JsonPrimitive -> listOfNotNull(serverString(value))
            is JsonArray ->
                if (value.all { it is JsonNull || (it is JsonPrimitive && it.isString) }) {
                    value.mapNotNull { serverString(it) }
                } else {
                    emptyList()
                }
            else -> emptyList()
        }

        /**
         * Code point order, the order Go, Ruby and Rust give a byte-wise UTF-8 sort,
         * where String.compareTo compares UTF-16 code units.
         */
        private val CODE_POINT_ORDER = Comparator<String> { a, b ->
            val x = a.encodeToByteArray()
            val y = b.encodeToByteArray()
            var i = 0
            var result = 0
            while (result == 0 && i < minOf(x.size, y.size)) {
                result = (x[i].toInt() and 0xFF) - (y[i].toInt() and 0xFF)
                i++
            }
            if (result != 0) result else x.size - y.size
        }

        /** Creates a [FizzyException] from an HTTP status code and response body. */
        fun fromHttpStatus(
            httpStatus: Int,
            message: String? = null,
            hint: String? = null,
            requestId: String? = null,
            retryAfterSeconds: Int? = null,
        ): FizzyException {
            val msg = truncateMessage(message ?: if (httpStatus == 422) VALIDATION_FAILED else "Request failed (HTTP $httpStatus)")
            return when (httpStatus) {
                401 -> Auth(msg, hint, requestId)
                403 -> Forbidden(msg, hint, requestId)
                404 -> NotFound(msg, hint, requestId)
                429 -> RateLimit(retryAfterSeconds, msg, hint, requestId)
                400, 422 -> Validation(msg, hint, httpStatus, requestId)
                else -> Api(msg, httpStatus, hint, httpStatus in 500..599, requestId)
            }
        }
    }
}
