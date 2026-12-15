package com.basecamp.fizzy.services

import com.basecamp.fizzy.*
import com.basecamp.fizzy.http.FizzyHttpClient
import com.basecamp.fizzy.http.currentTimeMillis
import com.basecamp.fizzy.http.millisToDuration
import io.ktor.client.statement.*
import io.ktor.http.*
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.withContext
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * Abstract base class for all Fizzy API services.
 *
 * Provides shared functionality for making API requests, handling errors,
 * and integrating with the hooks system. Generated service classes extend this.
 *
 * ```kotlin
 * class CardsService(client: AccountClient) : BaseService(client) {
 *     suspend fun list(boardId: Long): ListResult<Card> =
 *         requestPaginated(
 *             OperationInfo("Cards", "ListCards", "card", false, boardId),
 *         ) {
 *             httpGet("/boards/$boardId/cards.json")
 *         }
 * }
 * ```
 */
/**
 * Operations whose successful response body is itself a credential:
 * CreateDirectUpload answers the storage service's signed upload URL. A body
 * the models cannot read fails without the decoder's error as its cause, since
 * that error quotes the body, and the failure reaches hooks as well as the caller.
 */
internal val CREDENTIAL_RESPONSES: Set<String> = setOf("CreateDirectUpload")

/**
 * Operations whose answer the SDK needs a body from: a 204 fails as
 * `api_error` (and reaches onOperationEnd as one) instead of taking the
 * no-content path, whose Unit the generated call cannot cast to its model.
 */
internal val BODY_REQUIRED_RESPONSES: Set<String> = setOf("CreateDirectUpload")

abstract class BaseService(
    /** The client this service calls through; internal, for the hand-written composites on generated services (Uploads.kt). */
    internal val accountClient: AccountClient,
) {
    private val http: FizzyHttpClient get() = accountClient.httpClient
    private val hooks: FizzyHooks get() = accountClient.parent.hooks
    protected val json: Json get() = http.json

    /** Maximum pages to follow as a safety cap against infinite loops. */
    private val maxPages: Int get() = accountClient.parent.config.maxPages

    /**
     * Builds the full API URL for a path relative to the account.
     * E.g., "/boards.json" -> "https://app.fizzy.do/{accountId}/boards.json"
     */
    protected fun accountUrl(path: String): String {
        val base = accountClient.parent.config.baseUrl.trimEnd('/')
        // The account ID is a path argument too: one escaped segment.
        val accountId = encodePathSegment(accountClient.accountId)
        val normalizedPath = if (path.startsWith("/")) path else "/$path"
        return "$base/$accountId$normalizedPath"
    }

    /**
     * One path argument of a generated operation, escaped as exactly one path
     * segment: a value carrying "/", "?", "#", "%" or a space stays inside its
     * own segment instead of changing the request target.
     *
     * @throws FizzyException.Usage for an empty, "." or ".." value, before anything is sent
     */
    protected fun pathParam(value: Any): String = escapePathParam(value)

    /**
     * Builds the full API URL for account-independent paths.
     * E.g., "/session.json" -> "https://app.fizzy.do/session.json"
     */
    protected fun rootUrl(path: String): String {
        val base = accountClient.parent.config.baseUrl.trimEnd('/')
        val normalizedPath = if (path.startsWith("/")) path else "/$path"
        return "$base$normalizedPath"
    }

    /**
     * Builds a query string from key-value pairs, URL-encoding values.
     * Null values are omitted. Returns "" if no params, or "?k1=v1&k2=v2".
     */
    protected fun buildQueryString(vararg params: Pair<String, Any?>): String {
        val parts = params.flatMap { (key, value) ->
            when (value) {
                null -> emptyList()
                is Iterable<*> -> value.mapNotNull { item -> item?.let { "$key=${it.toString().encodeURLParameter()}" } }
                else -> listOf("$key=${value.toString().encodeURLParameter()}")
            }
        }
        return if (parts.isEmpty()) "" else "?" + parts.joinToString("&")
    }

    /**
     * Executes a GET request for the given account-relative path.
     *
     * Like every `http*` helper, it sends the [RequestOptions] of the operation
     * entry point it runs under (see [callWithRequestOptions]).
     */
    protected suspend fun httpGet(path: String, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Get, accountUrl(path), operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a POST request with a JSON body.
     */
    protected suspend fun httpPost(path: String, body: String? = null, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Post, accountUrl(path), body, operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a PUT request with a JSON body.
     */
    protected suspend fun httpPut(path: String, body: String? = null, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Put, accountUrl(path), body, operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a PATCH request with a JSON body.
     */
    protected suspend fun httpPatch(path: String, body: String? = null, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Patch, accountUrl(path), body, operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a DELETE request.
     */
    protected suspend fun httpDelete(path: String, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Delete, accountUrl(path), operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a POST request with binary body data.
     */
    protected suspend fun httpPostBinary(path: String, data: ByteArray, contentType: String): HttpResponse =
        http.requestBinaryWithRetry(HttpMethod.Post, accountUrl(path), data, contentType, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a GET request for an account-independent path.
     */
    protected suspend fun httpGetRoot(path: String, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Get, rootUrl(path), operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a POST request for an account-independent path.
     */
    protected suspend fun httpPostRoot(path: String, body: String? = null, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Post, rootUrl(path), body, operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a PUT request for an account-independent path.
     */
    protected suspend fun httpPutRoot(path: String, body: String? = null, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Put, rootUrl(path), body, operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a PATCH request for an account-independent path.
     */
    protected suspend fun httpPatchRoot(path: String, body: String? = null, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Patch, rootUrl(path), body, operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Executes a DELETE request for an account-independent path.
     */
    protected suspend fun httpDeleteRoot(path: String, operationName: String? = null): HttpResponse =
        http.requestWithRetry(HttpMethod.Delete, rootUrl(path), operationName = operationName, requestOptions = currentRequestOptions(), operation = currentOperation())

    /**
     * Carries an entry point's [RequestOptions] to the `http*` helper its
     * `fn` lambda calls. A coroutine-context element rather than a parameter
     * so the generated `fn` lambdas stay as they are: an operation threads its
     * options by passing them to its entry point, once. Set around `fn` only,
     * by [callWithRequestOptions], which sets even the default over an
     * enclosing element, so no call can read another call's options.
     */
    private class RequestOptionsElement(val options: RequestOptions, val operation: OperationInfo?) :
        AbstractCoroutineContextElement(RequestOptionsElement) {
        companion object : CoroutineContext.Key<RequestOptionsElement>
    }

    private suspend fun currentRequestOptions(): RequestOptions =
        currentCoroutineContext()[RequestOptionsElement]?.options ?: RequestOptions.Default

    /** The operation the running entry point describes, for an [ExecutorRequest]; null on the SDK's own stack. */
    private suspend fun currentOperation(): OperationInfo? =
        currentCoroutineContext()[RequestOptionsElement]?.operation

    /**
     * Validates [requestOptions] once, up front — a refused header is a usage
     * error before any request is sent — then runs the entry point's first
     * request with them. Follow-up pages pass the same options to the
     * transport directly.
     */
    private suspend fun callWithRequestOptions(
        requestOptions: RequestOptions,
        info: OperationInfo?,
        fn: suspend () -> HttpResponse,
    ): HttpResponse {
        requestOptions.validate()
        // The default call runs exactly as it did before request options
        // existed — no extra coroutine scope, so an exception reaches the
        // caller as the same instance — unless an enclosing element would
        // otherwise be read; then the empty options are set over it.
        // Under an app executor the element is always set: it carries the
        // operation the ExecutorRequest names.
        return if (requestOptions.isEmpty && http.executor == null && currentCoroutineContext()[RequestOptionsElement] == null) {
            fn()
        } else {
            // runCatching inside: an exception crossing withContext's boundary
            // can be replaced by a stack-trace-recovered copy.
            withContext(RequestOptionsElement(requestOptions, info)) { runCatching { fn() } }.getOrThrow()
        }
    }

    /**
     * Executes an API request with error handling and hooks integration.
     *
     * @param info Operation metadata for hooks.
     * @param fn The suspend function that performs the actual HTTP call.
     * @param parse Deserializes the response body string into the result type.
     * @return The parsed response.
     */
    protected suspend fun <T> request(
        info: OperationInfo,
        fn: suspend () -> HttpResponse,
        parse: (String) -> T,
    ): T = request(info, RequestOptions.Default, fn, parse)

    /**
     * [request] carrying the caller's [RequestOptions] to every request
     * `fn` makes, each retry attempt included.
     */
    protected suspend fun <T> request(
        info: OperationInfo,
        requestOptions: RequestOptions,
        fn: suspend () -> HttpResponse,
        parse: (String) -> T,
    ): T = execute(info, requestOptions, fn, {
        @Suppress("UNCHECKED_CAST")
        Unit as T
    }, parse)

    /**
     * [request] for an operation whose spec names a second success,
     * `x-fizzy-no-content-success`: a 204 with no body is a success that
     * carries no value, so it returns null rather than failing to decode the
     * empty body. Every other status is handled exactly as [request] handles it.
     */
    protected suspend fun <T : Any> requestOrNoContent(
        info: OperationInfo,
        requestOptions: RequestOptions,
        fn: suspend () -> HttpResponse,
        parse: (String) -> T,
    ): T? = execute(info, requestOptions, fn, { null }, parse)

    private suspend fun <T> execute(
        info: OperationInfo,
        requestOptions: RequestOptions,
        fn: suspend () -> HttpResponse,
        noContent: () -> T,
        parse: (String) -> T,
    ): T {
        val startTime = currentTimeMillis()

        hooks.safeOnOperationStart(info)

        try {
            val response = callWithRequestOptions(requestOptions, info, fn)
            val duration = (currentTimeMillis() - startTime).millisToDuration()

            if (!response.status.isSuccess()) {
                val error = errorFromResponse(response)
                hooks.safeOnOperationEnd(info, OperationResult(duration, error))
                throw error
            }

            // An operation whose answer must carry a body, answered without one:
            // a fixed-text error rather than Unit cast to its model.
            if (response.status.value == 204 && info.operation in BODY_REQUIRED_RESPONSES) {
                throw FizzyException.Api(
                    message = "${info.operation} answered without a body (HTTP 204)",
                    httpStatus = 204,
                    hint = "The response did not match the SDK's models",
                    retryable = false,
                    requestId = response.headers["X-Request-Id"],
                )
            }

            // 204 No Content
            if (response.status.value == 204) {
                hooks.safeOnOperationEnd(info, OperationResult(duration))
                return noContent()
            }

            val bodyText = response.bodyAsText()
            val result = decoding(response, keepCause = info.operation !in CREDENTIAL_RESPONSES) { parse(bodyText) }
            hooks.safeOnOperationEnd(info, OperationResult(duration))
            return result
        } catch (e: FizzyException) {
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration, e))
            throw e
        } catch (e: Throwable) {
            // Throwable: an Error (an app executor's NotImplementedError) ends
            // the operation hook it started, as an Exception does.
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration, e))
            throw e
        }
    }

    /**
     * Executes a paginated API request, automatically following Link headers.
     *
     * Returns a [ListResult] with all items across pages, plus [ListMeta]
     * with `truncated` information. Fizzy does not return X-Total-Count.
     *
     * @param info Operation metadata for hooks.
     * @param options Pagination control (maxItems).
     * @param fn The suspend function that performs the initial HTTP call.
     * @param parseItems Parses a page's response body into a list of items.
     */
    protected suspend fun <T> requestPaginated(
        info: OperationInfo,
        options: PaginationOptions? = null,
        fn: suspend () -> HttpResponse,
        parseItems: (String) -> List<T>,
    ): ListResult<T> = requestPaginated(info, options, RequestOptions.Default, fn, parseItems)

    /**
     * [requestPaginated] carrying the caller's [RequestOptions] to every
     * request the walk makes: the first page, each page it follows, and every
     * retry attempt of each.
     */
    protected suspend fun <T> requestPaginated(
        info: OperationInfo,
        options: PaginationOptions?,
        requestOptions: RequestOptions,
        fn: suspend () -> HttpResponse,
        parseItems: (String) -> List<T>,
    ): ListResult<T> {
        val startTime = currentTimeMillis()
        val maxItems = options?.maxItems

        hooks.safeOnOperationStart(info)

        try {
            val response = callWithRequestOptions(requestOptions, info, fn)

            if (!response.status.isSuccess()) {
                val error = errorFromResponse(response)
                val duration = (currentTimeMillis() - startTime).millisToDuration()
                hooks.safeOnOperationEnd(info, OperationResult(duration, error))
                throw error
            }

            val bodyText = response.bodyAsText()
            val firstPageItems = decoding(response) { parseItems(bodyText) }

            // Check if maxItems is satisfied by the first page
            if (maxItems != null && maxItems > 0 && firstPageItems.size >= maxItems) {
                val hasMore = firstPageItems.size > maxItems
                    || parseNextLink(linkHeaderValue(response.headers)) != null
                val duration = (currentTimeMillis() - startTime).millisToDuration()
                val result = ListResult(firstPageItems.take(maxItems), ListMeta(hasMore))
                hooks.safeOnOperationEnd(info, OperationResult(duration))
                return result
            }

            // Follow pagination
            val allItems = firstPageItems.toMutableList()
            var currentResponse = response

            for (page in 1 until maxPages) {
                // Resolves the next link and refuses one off the configured base
                // URL's origin (SSRF / token leakage), as requestPage does: a
                // redirect off it must not make that other origin's Link valid.
                val nextUrl = nextPageUrl(currentResponse, accountClient.parent.config.baseUrl) ?: break
                currentResponse = fetchPage(info, nextUrl, requestOptions)

                val pageBody = currentResponse.bodyAsText()
                val pageItems = decoding(currentResponse) { parseItems(pageBody) }
                allItems.addAll(pageItems)

                // Check maxItems cap
                if (maxItems != null && maxItems > 0 && allItems.size >= maxItems) {
                    val duration = (currentTimeMillis() - startTime).millisToDuration()
                    val result = ListResult(allItems.take(maxItems), ListMeta(truncated = true))
                    hooks.safeOnOperationEnd(info, OperationResult(duration))
                    return result
                }
            }

            val hasMore = parseNextLink(linkHeaderValue(currentResponse.headers)) != null
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            val result = ListResult(allItems, ListMeta(hasMore))
            hooks.safeOnOperationEnd(info, OperationResult(duration))
            return result
        } catch (e: FizzyException) {
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration, e))
            throw e
        } catch (e: Throwable) {
            // Throwable: an Error (an app executor's NotImplementedError) ends
            // the operation hook it started, as an Exception does.
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration, e))
            throw e
        }
    }

    /**
     * Reads one page of a link-paginated operation: the primitive behind every
     * generated page sibling (README, "Single-page reads").
     *
     * Exactly one request is sent, plus the retries a GET already gets. With no
     * [continuation] (null or empty) it is [fn], the same first request the
     * walking method sends; otherwise it is a GET to the continuation,
     * verbatim, after [checkedContinuation] has refused anything that is not an
     * absolute URL on the configured base URL's origin whose path is
     * [firstUrl]'s. Either way it runs
     * through the ordinary transport (the same auth, headers, retry policy and
     * error mapping), and [info] names the walking operation for hooks.
     *
     * The items are decoded by [parseItems], exactly as the walk decodes each
     * page, and [Page.next] comes from [nextPageUrl], the same resolution and
     * same-origin check the walk uses to follow `Link`, so the two cannot
     * disagree about what the next page is.
     *
     * [firstUrl] is the URL of the first request without its query, built by
     * [accountUrl] or [rootUrl] from this call's path parameters: the same
     * builder [fn]'s request goes through. A continuation must name its path
     * (README, "Single-page reads", step 2c). [fn] runs only without a
     * continuation, so any check of the first request's own arguments (a
     * required query parameter left out) belongs in it.
     */
    protected suspend fun <T> requestPage(
        info: OperationInfo,
        continuation: String?,
        firstUrl: String,
        fn: suspend () -> HttpResponse,
        parseItems: (String) -> List<T>,
    ): Page<T> = requestPage(info, continuation, firstUrl, RequestOptions.Default, fn, parseItems)

    /**
     * [requestPage] carrying the caller's [RequestOptions] to the one request
     * it sends (and its retries), whether that is the first page or a
     * continuation. They are validated before the continuation is followed,
     * so a refused header sends nothing either way.
     */
    protected suspend fun <T> requestPage(
        info: OperationInfo,
        continuation: String?,
        firstUrl: String,
        requestOptions: RequestOptions,
        fn: suspend () -> HttpResponse,
        parseItems: (String) -> List<T>,
    ): Page<T> {
        val startTime = currentTimeMillis()

        hooks.safeOnOperationStart(info)

        try {
            val response = if (continuation.isNullOrEmpty()) {
                callWithRequestOptions(requestOptions, info, fn)
            } else {
                requestOptions.validate()
                fetchPage(info, checkedContinuation(continuation, firstUrl), requestOptions)
            }

            if (!response.status.isSuccess()) {
                throw errorFromResponse(response)
            }

            val pageText = response.bodyAsText()
            val items = decoding(response) { parseItems(pageText) }
            val page = Page(
                items = items,
                // Resolved against the URL that answered, but checked against
                // the configured base URL's origin: every page-read request is
                // on it, and a redirect off it must not let that origin's Link pass.
                next = nextPageUrl(response, accountClient.parent.config.baseUrl),
                totalCount = parsePageTotalCount(response.headers["X-Total-Count"]),
            )
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration))
            return page
        } catch (e: Throwable) {
            // Throwable: an Error (an app executor's NotImplementedError) ends
            // the operation hook it started, as an Exception does.
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration, e))
            throw e
        }
    }

    /**
     * A caller-held continuation, refused with [FizzyException.Usage] unless it
     * is an absolute URL (scheme and host) on the configured base URL's origin,
     * and its path is [firstUrl]'s. It runs before any request: a persisted
     * continuation is input whoever can write the caller's storage controls,
     * and credentials must never follow it off that origin. The path check
     * (README, "Single-page reads", step 2c) keeps a continuation saved from
     * another list, operation or account from being read as this call's page:
     * both paths come from the same URL parser, percent-encoding kept, and
     * [firstUrl] from the builder the first request uses, so a base URL with a
     * path prefix or trailing slash cannot make a call refuse its own
     * continuation.
     */
    private fun checkedContinuation(continuation: String, firstUrl: String): String {
        // No message echoes the continuation: a stored URL may carry a token
        // into logs. The cross-origin refusal names its origin only, with any
        // userinfo dropped.
        // The absolute-URL check runs first, so a string the URL parser
        // refuses is "not an absolute URL", never a foreign origin; the
        // origin check then parses both sides again with the same parser.
        val parsed = parseAbsoluteUrl(continuation)
            ?: throw FizzyException.Usage("Page continuation is not an absolute URL")
        if (!isSameOrigin(continuation, accountClient.parent.config.baseUrl)) {
            throw FizzyException.Usage(
                "Page continuation points to a different origin than the base URL: " +
                    "${parsed.protocol.name}://${parsed.hostWithPort}"
            )
        }
        val expectedPath = parseAbsoluteUrl(firstUrl)?.encodedPath
        if (parsed.encodedPath != expectedPath) {
            throw FizzyException.Usage(
                "Page continuation is for another list: its path is not the one this call's path parameters build"
            )
        }
        return continuation
    }

    /**
     * GETs a page URL already validated by [nextPageUrl] or
     * [checkedContinuation], with the operation's GET retry policy, and maps a
     * non-2xx response to its error. Shared by the walks' follow-up pages and
     * the page read.
     */
    private suspend fun fetchPage(info: OperationInfo, url: String, requestOptions: RequestOptions): HttpResponse {
        val response = http.requestWithRetry(HttpMethod.Get, url, operationName = info.operation, requestOptions = requestOptions, operation = info)
        if (!response.status.isSuccess()) {
            throw errorFromResponse(response)
        }
        return response
    }

    /**
     * The absolute URL of [response]'s `Link: rel="next"` target, resolved
     * against the URL the response answered, or null when there is none.
     * Throws [FizzyException.Validation] when it is not on [originOf]'s origin.
     * The walks and the page read all go through this, so they agree on the
     * next page.
     */
    private fun nextPageUrl(response: HttpResponse, originOf: String): String? {
        val raw = parseNextLink(linkHeaderValue(response.headers)) ?: return null
        val nextUrl = resolveUrl(response.request.url.toString(), raw)
        if (!isSameOrigin(nextUrl, originOf)) {
            // No message echoes the link: a next URL may carry a signed query
            // into logs. The refusal names its origin only, userinfo dropped.
            val origin = parseAbsoluteUrl(nextUrl)?.let { "${it.protocol.name}://${it.hostWithPort}" } ?: "an unparsable URL"
            throw FizzyException.Validation("Cross-origin pagination link rejected: $origin")
        }
        return nextUrl
    }

    /**
     * Streaming paginated request that emits items as each page arrives.
     *
     * Unlike [requestPaginated] which eagerly loads all pages, this returns
     * a cold [Flow] that fetches pages lazily as the collector consumes items.
     * Useful for processing large datasets without loading everything into memory.
     *
     * ```kotlin
     * account.cards.listAsFlow(boardId)
     *     .collect { card -> println(card.title) }
     * ```
     *
     * @param info Operation metadata for hooks.
     * @param fn The suspend function that performs the initial HTTP call.
     * @param parseItems Parses a page's response body into a list of items.
     */
    protected fun <T> requestPaginatedAsFlow(
        info: OperationInfo,
        fn: suspend () -> HttpResponse,
        parseItems: (String) -> List<T>,
    ): Flow<T> = requestPaginatedAsFlow(info, RequestOptions.Default, fn, parseItems)

    /**
     * [requestPaginatedAsFlow] carrying the caller's [RequestOptions] to every
     * request the flow makes, each page it follows included.
     */
    protected fun <T> requestPaginatedAsFlow(
        info: OperationInfo,
        requestOptions: RequestOptions,
        fn: suspend () -> HttpResponse,
        parseItems: (String) -> List<T>,
    ): Flow<T> = flow {
        val startTime = currentTimeMillis()
        hooks.safeOnOperationStart(info)

        try {
            var currentResponse = callWithRequestOptions(requestOptions, info, fn)

            if (!currentResponse.status.isSuccess()) {
                throw errorFromResponse(currentResponse)
            }

            val bodyText = currentResponse.bodyAsText()
            val firstPageItems = decoding(currentResponse) { parseItems(bodyText) }
            for (item in firstPageItems) emit(item)

            for (page in 1 until maxPages) {
                // Resolves the next link and refuses one off the configured base
                // URL's origin (SSRF / token leakage), as requestPage does.
                val nextUrl = nextPageUrl(currentResponse, accountClient.parent.config.baseUrl) ?: break
                currentResponse = fetchPage(info, nextUrl, requestOptions)

                val pageBody = currentResponse.bodyAsText()
                val pageItems = decoding(currentResponse) { parseItems(pageBody) }
                for (item in pageItems) emit(item)
            }

            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration))
        } catch (e: Throwable) {
            // Throwable: an Error (an app executor's NotImplementedError) ends
            // the operation hook it started, as an Exception does.
            val duration = (currentTimeMillis() - startTime).millisToDuration()
            hooks.safeOnOperationEnd(info, OperationResult(duration, e))
            throw e
        }
    }

    /**
     * Decodes a successful response's body, so that a body the models cannot
     * read (malformed JSON, a missing required member, a malformed
     * `format: date-time` value) fails as [FizzyException.Api] rather than a
     * raw [SerializationException]. Only [SerializationException] is mapped:
     * every generated decoder, WireInstantSerializer included, fails that way,
     * and mapping its supertype IllegalArgumentException would swallow every
     * `require()` in reach. The message is fixed, so no body text lands in it;
     * the decoder's own failure is the cause, unless [keepCause] is false: the
     * decoder's message quotes the body it read, and some bodies are a
     * credential ([CREDENTIAL_RESPONSES]).
     */
    private inline fun <R> decoding(response: HttpResponse, keepCause: Boolean = true, decode: () -> R): R =
        try {
            decode()
        } catch (e: SerializationException) {
            throw FizzyException.Api(
                message = "Malformed response body (HTTP ${response.status.value})",
                httpStatus = response.status.value,
                hint = "The response did not match the SDK's models",
                retryable = false,
                requestId = response.headers["X-Request-Id"],
                cause = if (keepCause) e else null,
            )
        }

    /** Converts an HTTP error response to a [FizzyException]. */
    private suspend fun errorFromResponse(response: HttpResponse): FizzyException {
        val status = response.status.value
        val requestId = response.headers["X-Request-Id"]
        val retryAfter = parseRetryAfter(response.headers["Retry-After"])

        var message: String = response.status.description.ifEmpty { "Request failed" }
        var hint: String? = null

        val bodyText = try {
            response.bodyAsText()
        } catch (_: Exception) {
            ""
        }
        try {
            if (bodyText.isNotBlank()) {
                val jsonBody = json.parseToJsonElement(bodyText)
                if (jsonBody is JsonObject) {
                    jsonBody["error"]?.jsonPrimitive?.content?.let {
                        message = FizzyException.truncateMessage(it)
                    }
                    jsonBody["message"]?.jsonPrimitive?.content?.let {
                        message = FizzyException.truncateMessage(it)
                    }
                    jsonBody["error_description"]?.jsonPrimitive?.content?.let {
                        hint = FizzyException.truncateMessage(it)
                    }
                }
            }
        } catch (_: Exception) {
            // Body is not JSON or empty -- use status text
        }

        if (status == 422) {
            return FizzyException.Validation(
                FizzyException.truncateMessage(FizzyException.validationMessage(bodyText)),
                hint,
                422,
                requestId,
                bodyText.ifEmpty { null },
            )
        }

        // A 504 answering a request that carried only-if-cached is RFC 9111's
        // "nothing stored", not a gateway failure: cache_miss, never retryable.
        if (status == 504 && carriesOnlyIfCached(response.request.headers)) {
            return FizzyException.CacheMiss(
                "The request asked only-if-cached and nothing was cached",
                "Read it without only-if-cached to fetch it",
                504,
                requestId,
            )
        }
        // A 503 that comes back with a Retry-After (one past the ceiling, or
        // the last attempt's) carries it in the hint, as a 429 carries it in
        // retryAfterSeconds, after the server's own error_description if any.
        if (status == 503 && retryAfter != null) {
            hint = hint?.let { "$it (retry after $retryAfter seconds)" } ?: "Retry after $retryAfter seconds"
        }
        return FizzyException.fromHttpStatus(status, message, hint, requestId, retryAfter)
    }

    companion object {
        /**
         * Resolves a URI reference against the URL a response answered, as
         * RFC 3986 section 5.2 does: an absolute reference stands as is, `//host`
         * takes the base's scheme, `/path` replaces the path, `?query` replaces
         * the query, and a relative path replaces the base path's last segment
         * (`boards.json?page=2` against `.../999/boards.json` is
         * `.../999/boards.json?page=2`). Dot segments are removed. Every
         * pagination `Link` the SDK follows or hands out as a continuation is
         * resolved here.
         */
        internal fun resolveUrl(base: String, relative: String): String {
            if (ABSOLUTE_REFERENCE.containsMatchIn(relative)) return relative
            val schemeEnd = base.indexOf("://")
            if (schemeEnd < 0) return relative
            if (relative.startsWith("//")) return base.substring(0, schemeEnd + 1) + relative

            val pathStart = base.indexOfAny(charArrayOf('/', '?', '#'), schemeEnd + 3)
                .let { if (it < 0) base.length else it }
            val origin = base.substring(0, pathStart)
            val baseNoFragment = base.substring(pathStart).substringBefore('#')
            val basePath = baseNoFragment.substringBefore('?')

            return when {
                relative.isEmpty() -> origin + baseNoFragment
                relative.startsWith("#") -> origin + baseNoFragment + relative
                relative.startsWith("?") -> origin + basePath + relative
                else -> {
                    val splitAt = relative.indexOfAny(charArrayOf('?', '#')).let { if (it < 0) relative.length else it }
                    val refPath = relative.substring(0, splitAt)
                    val suffix = relative.substring(splitAt)
                    val merged = when {
                        refPath.startsWith("/") -> refPath
                        basePath.isEmpty() -> "/$refPath"
                        else -> basePath.substring(0, basePath.lastIndexOf('/') + 1) + refPath
                    }
                    origin + removeDotSegments(merged) + suffix
                }
            }
        }

        /** A reference that starts with a scheme (RFC 3986 section 3.1). */
        private val ABSOLUTE_REFERENCE = Regex("^[A-Za-z][A-Za-z0-9+.-]*:")

        /** RFC 3986 section 5.2.4, for an absolute path. */
        private fun removeDotSegments(path: String): String {
            val output = ArrayList<String>()
            val segments = path.split('/')
            for ((i, segment) in segments.withIndex()) {
                val last = i == segments.lastIndex
                when (segment) {
                    "." -> if (last) output.add("")
                    ".." -> {
                        if (output.size > 1) output.removeAt(output.lastIndex)
                        if (last) output.add("")
                    }
                    else -> output.add(segment)
                }
            }
            return output.joinToString("/").let { if (it.startsWith("/")) it else "/$it" }
        }
    }
}

/** Safely invoke onOperationStart, catching hook exceptions. */
private fun FizzyHooks.safeOnOperationStart(info: OperationInfo) {
    runCatching { onOperationStart(info) }
}

/** Safely invoke onOperationEnd, catching hook exceptions. */
private fun FizzyHooks.safeOnOperationEnd(info: OperationInfo, result: OperationResult) {
    runCatching { onOperationEnd(info, result) }
}

/** Convert Ktor headers to a simple map for pagination utilities. */
private fun io.ktor.http.Headers.toMap(): Map<String, List<String>> {
    val result = mutableMapOf<String, List<String>>()
    forEach { key, values -> result[key] = values }
    return result
}
