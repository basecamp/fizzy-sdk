package com.basecamp.fizzy

import com.basecamp.fizzy.generated.Metadata
import io.ktor.http.Url
import kotlin.time.Duration

/**
 * Observability hooks for the Fizzy SDK.
 *
 * Two levels of hooks:
 * - **Operation-level**: [onOperationStart]/[onOperationEnd] for semantic SDK operations
 *   (e.g., "Cards.Get").
 * - **Request-level**: [onRequestStart]/[onRequestEnd] for HTTP requests
 *   (retries, cache, timing).
 *
 * All callbacks are optional. Implementations should not throw -- exceptions are caught
 * and silently ignored to prevent hooks from breaking SDK operations.
 */
interface FizzyHooks {
    /** Called when a service operation starts (e.g., Cards.List). */
    fun onOperationStart(info: OperationInfo) {}

    /** Called when a service operation completes (success or failure). Always called. */
    fun onOperationEnd(info: OperationInfo, result: OperationResult) {}

    /** Called when an HTTP request starts. Called for each attempt including retries. */
    fun onRequestStart(info: RequestInfo) {}

    /** Called when an HTTP request completes. Called for each attempt including retries. */
    fun onRequestEnd(info: RequestInfo, result: RequestResult) {}

    /** Called before a retry attempt. */
    fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) {}
}

/** Describes a semantic SDK operation. */
data class OperationInfo(
    /** Logical service (e.g., "Cards", "Boards"). */
    val service: String,
    /** Specific method (e.g., "List", "Create", "Close"). */
    val operation: String,
    /** Fizzy resource type (e.g., "card", "board"). */
    val resourceType: String,
    /** Whether this operation modifies state. */
    val isMutation: Boolean,
    /** Board ID if applicable. */
    val boardId: Any? = null,
    /** Specific resource ID if applicable. */
    val resourceId: Any? = null,
)

/** Result of a service operation. */
data class OperationResult(
    /** Operation duration. */
    val duration: Duration,
    /** Error if the operation failed. */
    val error: Throwable? = null,
)

/** Information about an HTTP request. */
data class RequestInfo(
    /** HTTP method (GET, POST, etc.). */
    val method: String,
    /** Full request URL. */
    val url: String,
    /** Current attempt number (1-based). */
    val attempt: Int,
)

/** Result of an HTTP request. */
data class RequestResult(
    /** HTTP status code (0 if request failed before response). */
    val statusCode: Int,
    /** Request duration. */
    val duration: Duration,
    /** Whether the response was served from cache. */
    val fromCache: Boolean = false,
    /** Error if the request failed. */
    val error: Throwable? = null,
)

/** No-op hooks implementation. Zero overhead when unused. */
object NoopHooks : FizzyHooks

/**
 * Combines multiple hooks. Start events fire in order, end events in reverse order
 * (proper nesting of spans/traces).
 */
class ChainHooks(private val hooks: List<FizzyHooks>) : FizzyHooks {
    override fun onOperationStart(info: OperationInfo) {
        for (h in hooks) runCatching { h.onOperationStart(info) }
    }

    override fun onOperationEnd(info: OperationInfo, result: OperationResult) {
        for (h in hooks.asReversed()) runCatching { h.onOperationEnd(info, result) }
    }

    override fun onRequestStart(info: RequestInfo) {
        for (h in hooks) runCatching { h.onRequestStart(info) }
    }

    override fun onRequestEnd(info: RequestInfo, result: RequestResult) {
        for (h in hooks.asReversed()) runCatching { h.onRequestEnd(info, result) }
    }

    override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) {
        for (h in hooks) runCatching { h.onRetry(info, attempt, error, delayMs) }
    }
}

/** Combines multiple hooks implementations. */
fun chainHooks(vararg hooks: FizzyHooks): FizzyHooks {
    val active = hooks.filter { it !is NoopHooks }
    return when (active.size) {
        0 -> NoopHooks
        1 -> active[0]
        else -> ChainHooks(active)
    }
}

/**
 * Console logging hooks for debugging and development.
 *
 * A path carries values that are not the logger's to print (UnregisterDevice puts a
 * push token in it), so each URL is printed as [logUrl] renders it: the origin, the
 * route's literal segments, and `*` for any other segment; no query or fragment. A URL
 * in an error's message is rendered the same way.
 */
fun consoleHooks(
    logOperations: Boolean = true,
    logRequests: Boolean = false,
    logRetries: Boolean = true,
): FizzyHooks = object : FizzyHooks {
    override fun onOperationStart(info: OperationInfo) {
        if (!logOperations) return
        val mutation = if (info.isMutation) " [mutation]" else ""
        val resource = info.resourceId?.let { " #$it" } ?: ""
        val board = info.boardId?.let { " (board: $it)" } ?: ""
        println("[Fizzy] ${info.service}.${info.operation}$resource$board$mutation")
    }

    override fun onOperationEnd(info: OperationInfo, result: OperationResult) {
        if (!logOperations) return
        if (result.error != null) {
            println("[Fizzy] ${info.service}.${info.operation} failed (${result.duration}): ${logMessage(result.error.message)}")
        } else {
            println("[Fizzy] ${info.service}.${info.operation} completed (${result.duration})")
        }
    }

    override fun onRequestStart(info: RequestInfo) {
        if (!logRequests) return
        val retry = if (info.attempt > 1) " (attempt ${info.attempt})" else ""
        println("[Fizzy] -> ${info.method} ${logUrl(info.url)}$retry")
    }

    override fun onRequestEnd(info: RequestInfo, result: RequestResult) {
        if (!logRequests) return
        val cache = if (result.fromCache) " (cached)" else ""
        println("[Fizzy] <- ${info.method} ${logUrl(info.url)} ${result.statusCode} (${result.duration})$cache")
    }

    override fun onRetry(info: RequestInfo, attempt: Int, error: Throwable, delayMs: Long) {
        if (!logRetries) return
        println("[Fizzy] Retrying ${info.method} ${logUrl(info.url)} (attempt $attempt, waiting ${delayMs}ms): ${logMessage(error.message)}")
    }
}

/**
 * Renders a request URL for a log line: the origin, then each path segment kept when,
 * with a trailing `.json` removed, it is a literal segment of some route
 * ([Metadata.routeLiterals]), and `*` (keeping a `.json`) otherwise: in
 * `/999/devices/abc` only `devices` is printed as itself. No userinfo, query or fragment. A URL
 * with no complete origin prints as `unparsable`, none of its own text; with no route
 * literals to judge by, the origin alone.
 */
internal fun logUrl(url: String, literals: Set<String> = Metadata.routeLiterals): String {
    val parsed = try {
        Url(url)
    } catch (_: Exception) {
        null
    }?.takeIf { it.host.isNotEmpty() } ?: return "unparsable"
    val origin = displayOrigin(url)
    if (literals.isEmpty()) return origin
    val path = parsed.encodedPath.split('/').joinToString("/") { segment ->
        val bare = segment.removeSuffix(".json")
        when {
            segment.isEmpty() || bare in literals -> segment
            segment.endsWith(".json") -> "*.json"
            else -> "*"
        }
    }
    return origin + path
}

private val urlInText = Regex("""[A-Za-z][A-Za-z0-9+.\-]*://\S+""")

/** An error message for a log line, each URL in it rendered by [logUrl]. */
internal fun logMessage(message: String?): String =
    message?.replace(urlInText) { logUrl(it.value) } ?: "null"
