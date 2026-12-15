package com.basecamp.fizzy

/**
 * The SDK's own stack behind the [RequestExecutor] interface (basecamp-sdk
 * SPEC.md §13 "Request Executor"): authentication, retry (honouring
 * [ExecutorRequest.idempotent] and [ExecutorRequest.retryPolicy]), redirects
 * followed on the API origin only, the caller's values and `configure`, and
 * the Ktor client beneath, exactly as a client built with no executor sends.
 * The final response is returned whatever its status, its body read within
 * the SDK's limits: a 2xx body past 50 MB is refused with
 * [FizzyException.Api] and any other status's body is cut to its first 1 MB,
 * as on a client with no executor. (An app's own HttpClient built with
 * `expectSuccess = true` reads a failing body in its validator, before the
 * SDK sees it, so that body comes back as the validator read it.) That
 * includes a
 * write's redirect (any method but GET or HEAD, on any origin), which the
 * stack never follows (basecamp-sdk SPEC §13 "Redirect Handling"): the 3xx
 * comes back as the response, with nothing sent to its `Location`, and a
 * client on this executor maps it to [FizzyException.Api] carrying its status
 * and request id. A redirect it refuses outright (off the API origin, or to a
 * `Location` carrying userinfo or one that does not parse) throws
 * [FizzyException.Usage] instead, on every method.
 *
 * It exists to be wrapped: an app that wants to log every request, or route
 * some operations to its own runtime and the rest to the SDK's, builds one and
 * calls it from its own executor.
 *
 * ```kotlin
 * val sdkStack = DefaultExecutor { accessToken(token) }
 * val client = FizzyClient {
 *     executor = RequestExecutor { request ->
 *         log(request)
 *         sdkStack.execute(request)
 *     }
 * }
 * ```
 *
 * Configured with the same builder as [FizzyClient] (auth, engine or
 * httpClient, retry, baseUrl, hooks — its hooks fire per attempt, beneath the
 * client's own, which fire once per execute). [close] releases the HTTP client
 * it built, as [FizzyClient.close] does.
 */
class DefaultExecutor internal constructor(private val client: FizzyClient) : RequestExecutor, AutoCloseable {
    override suspend fun execute(request: ExecutorRequest): ExecutorResponse =
        client.httpClient.executeOnStack(request)

    /** Ktor reports a body's upload progress, which the stack forwards to [RequestBody.onProgress]. */
    override val supportsUploadProgress: Boolean get() = true

    override fun close() = client.close()
}

/** Builds a [DefaultExecutor] with the [FizzyClient] builder; setting `executor` there is refused. */
fun DefaultExecutor(block: FizzyClientBuilder.() -> Unit): DefaultExecutor {
    val builder = FizzyClientBuilder().apply(block)
    if (builder.executor != null) {
        throw FizzyException.Usage("DefaultExecutor is the SDK's own stack; it cannot take an executor")
    }
    return DefaultExecutor(builder.build())
}
