package com.basecamp.fizzy.http

import io.ktor.client.HttpClient
import io.ktor.client.HttpClientConfig

/**
 * The message a caller sees when the SDK has to build its own [HttpClient] and
 * no Ktor engine is on the classpath. `fizzy-sdk` depends on the Ktor client
 * API only and bundles no engine, so the engine comes from the application:
 * `com.basecamp:fizzy-sdk-cio` (CIO), any other Ktor engine artifact (an
 * Android app's `ktor-client-okhttp`), or an explicit `engine`/`httpClient`.
 */
internal const val NO_ENGINE_MESSAGE: String =
    "No Ktor HTTP client engine is on the classpath. fizzy-sdk bundles none: " +
        "add com.basecamp:fizzy-sdk-cio, or a Ktor engine such as io.ktor:ktor-client-okhttp, " +
        "or pass one: FizzyClient { engine = ... } or { httpClient = ... } " +
        "(DefaultExecutor takes the same), or MagicLinkFlow(engine = ...)."

/**
 * The usage error for an upload with no Ktor engine on the classpath and none
 * opted in: the storage PUT runs on a client of the SDK's own, never the API's,
 * and has nothing to run on.
 */
internal const val NO_ENGINE_UPLOAD_MESSAGE: String =
    "An upload's storage PUT is sent on a client of the SDK's own, never on the API's engine, HttpClient or " +
        "request executor, and no Ktor HTTP client engine is on the classpath to build it on. Add " +
        "com.basecamp:fizzy-sdk-cio or a Ktor engine such as io.ktor:ktor-client-okhttp, set " +
        "FizzyClient { storageEngine = ... }, or use prepareUpload and send the PUT yourself."

/**
 * Whether the platform can find a Ktor engine without being handed one. On the
 * JVM (Android included) that is Ktor's own lookup: a
 * `META-INF/services/io.ktor.client.HttpClientEngineContainer` entry, which every
 * Ktor engine artifact ships.
 */
internal expect fun defaultEngineAvailable(): Boolean

/**
 * Builds an [HttpClient] on whatever engine the classpath provides, the way
 * `HttpClient { }` does, but fails with [NO_ENGINE_MESSAGE] rather than Ktor's
 * generic one when there is none. Every site where the SDK builds a client
 * without a caller's engine goes through here.
 */
internal fun defaultHttpClient(block: HttpClientConfig<*>.() -> Unit): HttpClient {
    check(defaultEngineAvailable()) { NO_ENGINE_MESSAGE }
    return HttpClient(block)
}
