package com.basecamp.fizzy.http

import io.ktor.client.plugins.api.Send
import io.ktor.client.plugins.api.createClientPlugin
import io.ktor.client.statement.HttpResponse
import io.ktor.client.statement.HttpStatement
import io.ktor.http.HttpHeaders
import io.ktor.util.AttributeKey
import kotlin.concurrent.Volatile
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

// ---------------------------------------------------------------------------
// The download's transport pieces (README "Downloads", Downloads.kt): a
// response held open past the call that made it, and hop 1's header rule.
// ---------------------------------------------------------------------------

/**
 * Marks a download's hop 1 on its Ktor request, for [DownloadHopHeaders].
 */
internal val DownloadHopAttribute: AttributeKey<Unit> = AttributeKey("com.basecamp.fizzy.DownloadHop")

/**
 * Takes Accept and Accept-Charset off a download's hop 1 as it goes to the
 * engine: Ktor's default transformers add a wildcard Accept and HttpPlainText an
 * Accept-Charset to every request, after the request is built, and hop 1
 * carries the credential and User-Agent alone. Installed on every API client
 * the SDK sends on (its own, and the wrapper around a caller's); a request
 * without [DownloadHopAttribute] passes untouched.
 */
internal val DownloadHopHeaders = createClientPlugin("FizzyDownloadHopHeaders") {
    on(Send) { request ->
        if (request.attributes.contains(DownloadHopAttribute)) {
            request.headers.remove(HttpHeaders.Accept)
            request.headers.remove(HttpHeaders.AcceptCharset)
        }
        proceed(request)
    }
}

/**
 * A response kept open past the call that made it: Ktor scopes a streamed
 * response to `execute { }`, so a holder coroutine runs the block and waits
 * in it until [close]. The caller reads [response]'s body for as long as it
 * likes; [close] ends the block, and Ktor discards whatever is unread.
 */
internal class HeldResponse private constructor(
    val response: HttpResponse,
    private val released: CompletableDeferred<Unit>?,
) {
    /** Ends the hold. Idempotent; never suspends. */
    fun close() {
        released?.complete(Unit)
    }

    companion object {
        /** A response already read whole (an executor's, materialized): nothing to hold. */
        fun whole(response: HttpResponse): HeldResponse = HeldResponse(response, null)

        internal fun held(response: HttpResponse, released: CompletableDeferred<Unit>) = HeldResponse(response, released)
    }
}

/** Set when a [holdOpen] watch ended the attempt. */
internal class WatchFired {
    @Volatile var fired: Boolean = false
}

/**
 * Sends [statement] on a holder coroutine of its own and returns its response
 * once the headers have come, held open until [HeldResponse.close].
 *
 * [watch], when given, runs beside the request on [Dispatchers.Default] (so a
 * test's virtual time cannot fire it) and ends the attempt when it returns,
 * setting [fired] first: before the headers, the call throws (a
 * CancellationException while the caller is still active); after, the body's
 * reads fail. [onHeaders] runs as the headers arrive, before the call
 * returns; when it answers false the watch stops there.
 *
 * The holder is not a child of the caller's job: the caller reads the body
 * after this returns, from wherever it likes. A caller cancelled while waiting
 * for the headers cancels the holder.
 */
internal suspend fun holdOpen(
    statement: HttpStatement,
    watch: (suspend () -> Unit)? = null,
    fired: WatchFired = WatchFired(),
    onHeaders: suspend (HttpResponse) -> Boolean = { true },
): HeldResponse {
    val ready = CompletableDeferred<HttpResponse>()
    val released = CompletableDeferred<Unit>()
    val holder = CoroutineScope(Dispatchers.Default).launch {
        val self = this
        val guard = watch?.let { w ->
            launch {
                w()
                fired.fired = true
                self.cancel(CancellationException("The download's watch ended the request"))
            }
        }
        try {
            statement.execute { response ->
                if (!onHeaders(response)) guard?.cancel()
                ready.complete(response)
                released.await()
            }
        } catch (e: Throwable) {
            ready.completeExceptionally(e)
        } finally {
            guard?.cancel()
        }
    }
    // A holder cancelled before its body ran never completes ready itself.
    holder.invokeOnCompletion { cause ->
        ready.completeExceptionally(cause ?: IllegalStateException("The download's request ended without an answer"))
    }
    try {
        return HeldResponse.held(ready.await(), released)
    } catch (e: Throwable) {
        if (!currentCoroutineContext().isActive) holder.cancel()
        throw e
    }
}
