package com.basecamp.fizzy

/**
 * The SDK's own stack behind the [RequestExecutor] interface (basecamp-sdk
 * SPEC.md §13 "Request Executor"): authentication, retry (honouring
 * [ExecutorRequest.idempotent] and [ExecutorRequest.retryPolicy]), redirects
 * followed on the API origin only, the caller's values and `configure`, and
 * the Ktor client beneath, exactly as a client built with no executor sends.
 * The final response is returned whole, whatever its status.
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
